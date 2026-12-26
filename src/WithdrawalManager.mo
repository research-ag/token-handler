import Error "mo:core/Error";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import { type Result } "mo:core/Types";

import CreditManager "CreditManager";
import { Data; Entry } "Data";
import FeeManager "FeeManager";
import ICRC1 "icrc1-api";
import ICRC1Agent "icrc1-agent";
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
  public type WithdrawResponse = Result<(transactionIndex : Nat, withdrawnAmount : Nat), WithdrawError>;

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

  /// Returns the total that left the main account (including ledger fees), and the amount reserved for withdrawals that are
  /// underway or have an unknown outcome.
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
  /// #err means that nothing was transferred and the credit was returned.
  /// Throws if the outcome of the transfer is unknown. In that case the credit is NOT returned, `creditAmount` stays
  /// in `lockedFunds`, the withdrawal is added to `unresolved` and an #error event is logged. The caller must not refund
  /// the user. See `resolve`.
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
    let noPrincipal = Principal.fromBlob("");
    let realFee = switch (p) {
      case null feeManager.ledgerFee(icrc84); // withdrawal from pool
      case _ feeManager.fee(icrc84); // withdrawal from credit
    };
    switch (userExpectedFee) {
      case null {};
      case (?f) if (f != realFee) return #err(#BadFee { expected_fee = realFee });
    };
    if (creditAmount <= realFee) return #err(#TooLowQuantity);
    if (not ICRC84Helper.isValidAccount(to)) return #err(#GenericError { error_code = 0; message = "invalid subaccount" });

    // Take the credit before the call: a second withdrawal during the call must not be able to use it again.
    let (ok, principal) = switch (p) {
      case null (creditManager.burnPool(creditAmount), noPrincipal);
      case (?pp) (creditManager.burn(data, pp, creditAmount), pp);
    };
    if (ok) {
      self.lockedFunds += creditAmount;
      ctx.log(principal, #locked(creditAmount));
    } else {
      return #err(#InsufficientCredit);
    };

    // Read before the `await`, the surcharge and the ledger fee can change during the call.
    // creditAmount = surcharge + ledger fee + received amount, amountToSend = ledger fee + received amount
    let surcharge = feeManager.surcharge;

    let amountToSend = switch (p) {
      case (?_) creditAmount - surcharge : Nat;
      case null creditAmount;
    };

    let ledgerFee = feeManager.ledgerFee(icrc84);
    ignore ctx.assertInvariant();

    let id = self.nextId;
    self.nextId += 1;
    let withdrawal : Types.Withdrawal = {
      p;
      to;
      creditAmount;
      withdrawn = amountToSend;
    };
    // true until the withdrawal is settled or refunded
    var open = true;

    // `finally` also runs if the code after the self-call traps. So an administrator can find each withdrawal that is
    // still open at the end, even if its #error event was lost.
    try {
      // The self-call makes the ledger call and does the bookkeeping for its response, nothing else.
      // Its effects are committed when it returns, traps in the code below or in the caller cannot undo them.
      let res : ICRC1Agent.TransferResult = try {
        await async {
          let res = await* icrc84.send(to, amountToSend, ledgerFee, ctx);
          switch (res) {
            case (#ok _) { settle(self, data, withdrawal); open := false };
            case (#err(#CallOutcomeUnknown _)) {};
            case (#err _) {
              refund(self, data, creditManager, withdrawal);
              open := false;
            };
          };
          res;
        };
      } catch (e) {
        let failure = ICRC1Agent.classify(e);
        // the self-call did not run
        if (failure == #CallIcrc1LedgerError) {
          refund(self, data, creditManager, withdrawal);
          open := false;
        };
        #err(failure);
      };

      // The bookkeeping is done. What follows can trap without consequences for the funds.
      switch (res) {
        case (#ok txid) {
          ctx.log(principal, #withdraw { to; amount = creditAmount; withdrawn = amountToSend; surcharge = creditAmount - amountToSend : Nat });
          #ok(txid, creditAmount - realFee : Nat);
        };
        case (#err(#CallOutcomeUnknown message)) {
          let text = "Withdrawal outcome unknown: " # debug_show {
            id;
            p;
            to;
            creditAmount;
            withdrawn = amountToSend;
            message;
          };
          ctx.log(principal, #error text);
          throw Error.reject(text);
        };
        case (#err(error)) {
          ctx.log(principal, #locked(-creditAmount));
          switch (error) {
            case (#BadFee { expected_fee }) {
              if (await* icrc84.refreshFee(res, ledgerFee, ctx)) {
                return #err(#GenericError { error_code = 0; message = "the ledger requires fee " # debug_show expected_fee # " for this destination" });
              };
              #err(#BadFee { expected_fee = switch (p) { case null feeManager.ledgerFee(icrc84); case _ feeManager.fee(icrc84) } });
            };
            case (#CallOutcomeUnknown _) #err(#CallIcrc1LedgerError); // unreachable
            case (#BadBurn x) #err(#BadBurn x);
            case (#InsufficientFunds x) #err(#InsufficientFunds x);
            case (#TooOld) #err(#TooOld);
            case (#CreatedInFuture x) #err(#CreatedInFuture x);
            case (#Duplicate x) #err(#Duplicate x);
            case (#TemporarilyUnavailable) #err(#TemporarilyUnavailable);
            case (#GenericError x) #err(#GenericError x);
            case (#CallIcrc1LedgerError) #err(#CallIcrc1LedgerError);
          };
        };
      };
    } finally if (open) self.unresolved.add(id, withdrawal);
  };

  /// Bookkeeping for an executed withdrawal. Must not trap.
  func settle(self : WithdrawalManager, data : Data.Data<Principal>, w : Types.Withdrawal) {
    self.lockedFunds -= w.creditAmount;
    self.totalWithdrawn += w.withdrawn;
    data.changeHandlerPool(w.creditAmount : Int - w.withdrawn);
  };

  /// Undoes the reservation for a withdrawal that was not executed. Must not trap.
  func refund(self : WithdrawalManager, data : Data.Data<Principal>, creditManager : CreditManager.CreditManager, w : Types.Withdrawal) {
    self.lockedFunds -= w.creditAmount;
    switch (w.p) {
      case (?p) ignore data.entry(p).changeCredit(w.creditAmount);
      case null creditManager.changePool(w.creditAmount);
    };
  };

  /// Settles a withdrawal whose outcome was unknown, after an operator looked it up on the ledger.
  /// Returns false if `id` is not in `unresolved`, i.e. if the withdrawal is still in flight or was already settled.
  public func resolve(
    self : WithdrawalManager,
    data : Data.Data<Principal>,
    creditManager : CreditManager.CreditManager,
    id : Nat,
    executed : Bool,
    ctx : Types.TokenHandlerContext,
  ) : Bool {
    let ?w = self.unresolved.take(id) else return false;
    let { p; to; creditAmount; withdrawn } = w;
    if (executed) settle(self, data, w) else refund(self, data, creditManager, w);
    let principal = switch (p) {
      case (?pp) pp;
      case null Principal.fromBlob("");
    };
    ctx.log(principal, if (executed) #withdraw { to; amount = creditAmount; withdrawn; surcharge = creditAmount - withdrawn : Nat } else #locked(-creditAmount));
    true;
  };
};
