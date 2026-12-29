import Error "mo:core/Error";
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
  /// #err means that nothing was transferred and the credit was returned. #TemporarilyUnavailable
  /// can come from the ledger, or it means that transfers are paused, see `Transfer.isPaused`.
  /// Throws if the outcome of the transfer is unknown. In that case the credit is NOT returned,
  /// `creditAmount` stays in `lockedFunds`, the withdrawal is stored in `transfers` and an #error
  /// event is logged. The caller must not refund the user. See the module `Unresolved`.
  public func withdraw(
    self : WithdrawalManager,
    transfers : Transfer.Transfers,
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

    if (not transfers.mayStart()) return #err(#TemporarilyUnavailable);

    // Take the credit before the call: a second withdrawal during the call must not be able to use
    // it again.
    if (not creditManager.take(data, p, creditAmount)) return #err(#InsufficientCredit);
    self.lockedFunds += creditAmount;
    ctx.log(logPrincipal(p), #locked(creditAmount));
    ignore ctx.assertInvariant();

    // creditAmount = surcharge + ledger fee + received amount, withdrawn = ledger fee + received
    // amount
    let withdrawn = creditAmount - surcharge : Nat;
    let withdrawal : Types.Withdrawal = {
      p;
      to;
      creditAmount;
      withdrawn;
    };
    let (id, transfer) = transfers.create(#withdrawal withdrawal, ledgerFee);

    await* transfers.run<ICRC1.TransferError, WithdrawResponse>(
      id,
      transfer,
      false,
      func(tag) : async* ICRC1Agent.TransferResult {
        await* send(
          withdrawal,
          ledgerFee,
          tag,
          ctx,
        );
      },
      func(outcome) = book(
        self,
        data,
        creditManager,
        withdrawal,
        outcome == #executed,
      ),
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
      ctx,
    );
  };

  /// The principal for events of a withdrawal. See `Types.noUser` for the pool.
  func logPrincipal(p : ?Principal) : Principal = switch p {
    case (?user) user;
    case null Types.noUser();
  };

  /// Makes the ledger call of a withdrawal.
  public func send(
    w : Types.Withdrawal,
    fee : Nat,
    tag : Transfer.Tag,
    ctx : Types.TokenHandlerContext,
  ) : async* ICRC1Agent.TransferResult {
    await* ICRC84Helper.send(
      w.to,
      w.withdrawn,
      fee,
      tag,
      ctx,
    );
  };

  /// Logs the end of a withdrawal.
  public func log({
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

  /// Bookkeeping for a withdrawal with a known outcome. If it was not executed then the credit is
  /// returned. Must not trap.
  public func book(
    self : WithdrawalManager,
    data : Data.Data<Principal>,
    creditManager : CreditManager.CreditManager,
    w : Types.Withdrawal,
    executed : Bool,
  ) {
    self.lockedFunds -= w.creditAmount;
    if (executed) {
      self.totalWithdrawn += w.withdrawn;
      data.changeHandlerPool(w.creditAmount : Int - w.withdrawn);
    } else creditManager.giveBack(data, w.p, w.creditAmount);
  };
};
