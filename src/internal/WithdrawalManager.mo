import Error "mo:core/Error";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import { type Result } "mo:core/Types";

import CreditManager "CreditManager";
import { Data } "Data";
import FeeManager "FeeManager";
import Transfer "Transfer";
import ICRC1Agent "icrc1-agent";
import ICRC1 "icrc1-api";
import ICRC84Helper "icrc84-helper";
import Types "types";

/// Withdrawals from the credit of users and from the pool.
module {
  /// Totals returned by `state`.
  public type State = {
    /// Sum of all amounts that left the main account, including ledger fees.
    totalWithdrawn : Nat;
    /// Credit that is reserved for withdrawals that are in flight or have an unknown outcome.
    lockedFunds : Nat;
  };

  /// Reasons why nothing was transferred.
  public type WithdrawError = ICRC1.TransferError or {
    /// The ledger could not be called.
    #CallIcrc1LedgerError;
    /// The amount is not larger than the fee.
    #TooLowQuantity;
    /// The user or the pool has less credit than the amount.
    #InsufficientCredit;
  };

  /// Response of `withdraw`. `withdrawnAmount` is the amount that the recipient got.
  public type WithdrawResponse = Result<(
    transactionIndex : Nat,
    withdrawnAmount : Nat,
  ), WithdrawError>;

  /// The state of this module.
  public type WithdrawalManager = Types.WithdrawalManager;

  /// Events of this module.
  public type LogEvent = Types.WithdrawalManagerLogEvent;

  /// Creates the state of the manager. Nothing was withdrawn yet.
  public func new() : WithdrawalManager {
    {
      var totalWithdrawn = 0;
      var lockedFunds = 0;
      var nextId = 0;
      unresolved = Map.empty<Nat, Types.Withdrawal>();
    };
  };

  /// Returns the total that left the main account (including ledger fees), and the amount reserved
  /// for withdrawals that are underway or have an unknown outcome.
  public func state(self : WithdrawalManager) : State = {
    totalWithdrawn = self.totalWithdrawn;
    lockedFunds = self.lockedFunds;
  };

  /// Initiates a withdrawal by transferring tokens to another account.
  /// Returns the transaction index and the amount that `to` received.
  /// p = the user whose credit is used, or null for a withdrawal from the pool
  /// creditAmount = the amount of credit that is deducted. `to` receives this amount minus the fee.
  /// userExpectedFee = if not null then the withdrawal is only made if the fee has this value
  ///
  /// #err means that nothing was transferred and the credit was returned. Throws if the outcome of
  /// the transfer is unknown. In that case the credit is NOT returned, `creditAmount` stays in
  /// `lockedFunds`, the withdrawal is added to `unresolved` and an #error event is logged. The
  /// caller must not refund the user. See `resolve`.
  public func withdraw(
    self : WithdrawalManager,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    creditManager : CreditManager.CreditManager,
    feeManager : FeeManager.FeeManager,
    p : ?Principal,
    to : ICRC1.Account,
    creditAmount : Nat,
    userExpectedFee : ?Nat,
    ctx : Types.TokenHandlerContext,
  ) : async* WithdrawResponse {
    // a withdrawal from the pool pays no surcharge. Read before the call, the fees can change
    // during it.
    let surcharge = if (p == null) 0 else feeManager.surcharge;
    let ledgerFee = icrc84.fee();
    let fee = ledgerFee + surcharge;
    switch (userExpectedFee) {
      case null {};
      case (?f) if (f != fee) return #err(#BadFee { expected_fee = fee });
    };
    if (creditAmount <= fee) return #err(#TooLowQuantity);
    if (not ICRC84Helper.isValidAccount(to)) return #err(#GenericError {
      error_code = 0;
      message = "invalid subaccount";
    });

    // Take the credit before the call: a second withdrawal during the call must not be able to use
    // it again.
    if (not creditManager.take(data, p, creditAmount)) return #err(#InsufficientCredit);
    self.lockedFunds += creditAmount;
    ctx.log(logPrincipal(p), #locked(creditAmount));
    ignore ctx.assertInvariant();

    let id = self.nextId;
    self.nextId += 1;
    // creditAmount = surcharge + ledger fee + received amount, withdrawn = ledger fee + received
    // amount
    let withdrawn = creditAmount - surcharge : Nat;
    let withdrawal : Types.Withdrawal = {
      p;
      to;
      creditAmount;
      withdrawn;
    };

    await* Transfer.run<ICRC1.TransferError, WithdrawResponse>(
      func() : async* ICRC1Agent.TransferResult {
        await* ICRC84Helper.send(
          to,
          withdrawn,
          ledgerFee,
          ctx,
        );
      },
      func(outcome) = switch outcome {
        case (#executed) settle(self, data, withdrawal);
        case (#failed) refund(
          self,
          data,
          creditManager,
          withdrawal,
        );
      },
      func() = self.unresolved.add(id, withdrawal),
      func(outcome) : async* WithdrawResponse {
        switch outcome {
          case (#unknown message) {
            let text = "Withdrawal outcome unknown: " # debug_show {
              id;
              p;
              to;
              creditAmount;
              withdrawn;
              message;
            };
            ctx.log(logPrincipal(p), #error text);
            throw Error.reject(text);
          };
          case (#executed txid) {
            log(withdrawal, true, ctx);
            #ok(txid, creditAmount - fee : Nat);
          };
          case (#notCalled) {
            log(withdrawal, false, ctx);
            #err(#CallIcrc1LedgerError);
          };
          case (#refused(#BadFee { expected_fee })) {
            log(withdrawal, false, ctx);
            if (await* icrc84.refreshFee(ledgerFee, ctx)) {
              return #err(#GenericError {
                error_code = 0;
                message = "the ledger requires fee "
                # debug_show expected_fee
                # " for this destination";
              });
            };
            #err(
              #BadFee { expected_fee = icrc84.fee() + (if (p == null) 0 else feeManager.surcharge) }
            );
          };
          case (#refused error) {
            log(withdrawal, false, ctx);
            #err(error);
          };
        };
      },
    );
  };

  /// The principal for events of a withdrawal. See `Types.noUser` for the pool.
  func logPrincipal(p : ?Principal) : Principal = switch p {
    case (?user) user;
    case null Types.noUser();
  };

  /// Logs the end of a withdrawal.
  func log({
    p;
    to;
    creditAmount;
    withdrawn;
  } : Types.Withdrawal, executed : Bool, ctx : Types.TokenHandlerContext) {
    ctx.log(logPrincipal(p), if executed #withdraw {
      to;
      amount = creditAmount;
      withdrawn;
      surcharge = creditAmount - withdrawn : Nat;
    } else #locked(-creditAmount));
  };

  /// Bookkeeping for an executed withdrawal. Must not trap.
  func settle(self : WithdrawalManager, data : Data.Data<Principal>, w : Types.Withdrawal) {
    self.lockedFunds -= w.creditAmount;
    self.totalWithdrawn += w.withdrawn;
    data.changeHandlerPool(w.creditAmount : Int - w.withdrawn);
  };

  /// Undoes the reservation for a withdrawal that was not executed. Must not trap.
  func refund(
    self : WithdrawalManager,
    data : Data.Data<Principal>,
    creditManager : CreditManager.CreditManager,
    w : Types.Withdrawal,
  ) {
    self.lockedFunds -= w.creditAmount;
    creditManager.giveBack(data, w.p, w.creditAmount);
  };

  /// Settles a withdrawal whose outcome was unknown, after an operator looked it up on the ledger.
  /// Returns false if `id` is not in `unresolved`, i.e. if the withdrawal is still in flight or was
  /// already settled.
  public func resolve(
    self : WithdrawalManager,
    data : Data.Data<Principal>,
    creditManager : CreditManager.CreditManager,
    id : Nat,
    executed : Bool,
    ctx : Types.TokenHandlerContext,
  ) : Bool {
    let ?w = self.unresolved.take(id) else return false;
    if executed settle(self, data, w) else refund(
      self,
      data,
      creditManager,
      w,
    );
    log(w, executed, ctx);
    true;
  };
};
