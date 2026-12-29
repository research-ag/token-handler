/// Manages deposits and withdrawals of users on an ICRC-1 ledger.
///
/// Create one `TokenHandler` with `new` for each ledger and store it in a stable variable.
/// Most functions also need a `TokenHandlerContext`, see the module `TokenHandlerContext`.
///
/// Copyright: 2023 - 2026 MR Research AG
///
/// Main author: Timo Hanke (timohanke)
///
/// Contributors: Andrii Stepanov (AStepanov25), Denys Kushnarov (reginleif888), Andy Gura
/// (AndyGura)

import Error "mo:core/Error";
import Int "mo:core/Int";
import Iter "mo:core/Iter";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";
import ICRC84 "mo:icrc-84";
import Prim "mo:prim";

import AllowanceManager "internal/AllowanceManager";
import CreditManager "internal/CreditManager";
import {
  Data;
  Entry;
} "internal/Data";
import DepositManager "internal/DepositManager";
import FeeManager "internal/FeeManager";
import Transfer "internal/Transfer";
import Unresolved "internal/Unresolved";
import WithdrawalManager "internal/WithdrawalManager";
import ICRC1 "internal/icrc1-api";
import ICRC84Helper "internal/icrc84-helper";
import Types "internal/types";

module {
  /// The complete state of a handler for one ledger. It is stable.
  public type TokenHandler = Types.TokenHandler;
  /// Ledger functions and callbacks for a `TokenHandler`. It is not stable.
  public type TokenHandlerContext = Types.TokenHandlerContext;
  /// Events that are passed to the log function of the context.
  public type LogEvent = Types.LogEvent;

  /// A transfer whose outcome is unknown.
  public type Transfer = Types.Transfer;
  /// The purpose of such a transfer.
  public type TransferKind = Types.TransferKind;
  /// A withdrawal whose outcome is unknown.
  public type Withdrawal = Types.Withdrawal;
  /// A consolidation whose outcome is unknown.
  public type Consolidation = Types.Consolidation;
  /// An allowance deposit whose outcome is unknown.
  public type AllowanceDeposit = Types.AllowanceDeposit;

  /// How a retry settled a transfer. The values are transaction indices.
  public type RetrySuccess = Unresolved.RetrySuccess;
  /// Response of `retryTransfer`.
  public type RetryResponse = Unresolved.RetryResponse;
  /// Reasons why a retry did not settle the transfer.
  public type RetryError = Unresolved.RetryError;

  /// Response of `withdrawFromPool` and `withdrawFromCredit`. `withdrawnAmount` is the amount that
  /// the recipient got.
  public type WithdrawResponse = WithdrawalManager.WithdrawResponse;
  /// Reasons why a withdrawal did not transfer anything.
  public type WithdrawError = WithdrawalManager.WithdrawError;

  /// Response of `depositFromAllowance`.
  public type DepositFromAllowanceResponse = AllowanceManager.DepositFromAllowanceResponse;
  /// Reasons why an allowance deposit did not transfer anything.
  public type DepositFromAllowanceError = AllowanceManager.DepositFromAllowanceError;

  /// Statistics returned by `state`.
  public type State = {
    /// Tokens that the service owns on the ledger.
    balance : {
      /// Tracked deposits in the deposit accounts: `underway` + `queued`.
      deposited : Nat;
      /// Deposits with a consolidation that is in flight or has an unknown outcome.
      underway : Nat;
      /// Deposits that wait for their consolidation.
      queued : Nat;
      /// Tokens in the main account, as far as the handler knows.
      consolidated : Nat;
      /// Deposits that are large enough to consolidate. `correct` is false if the value can be
      /// outdated.
      usableDeposit : (deposit : Int, correct : Bool);
    };
    /// Totals since the handler was created.
    flow : {
      /// Amounts that consolidations have moved to the main account, without ledger fees.
      consolidated : Nat;
      /// Amounts that left the main account, including ledger fees.
      withdrawn : Nat;
    };
    /// What the service owes.
    credit : {
      /// Credit of all users plus the handler credit.
      total : Int;
      /// The handler credit. This is not the pool, see `handlerCredit` and `poolCredit`.
      pool : Int;
    };
    /// Number of users.
    users : {
      /// Users with a deposit that is not consolidated yet.
      queued : Nat;
      /// Users that are locked.
      locked : Nat;
      /// Users with a lock, credit or deposit.
      total : Nat;
    };
    /// Details about deposits.
    depositManager : DepositManager.State;
    /// Details about withdrawals.
    withdrawalManager : WithdrawalManager.State;
    /// The fees.
    feeManager : FeeManager.State;
  };

  /// Converts `Principal` to `ICRC1.Subaccount`.
  public func toSubaccount(p : Principal) : ICRC1.Subaccount = ICRC84.toSubaccount(p);

  /// Converts `ICRC1.Subaccount` to `Principal`. Returns null if it does not encode a principal.
  /// Traps if `subaccount` is not 32 bytes long. With icrc-84 up to 0.2.0 it also traps for a
  /// length byte of 30 or 31.
  public func toPrincipal(
    subaccount : ICRC1.Subaccount
  ) : ?Principal = ICRC84.toPrincipal(subaccount);

  /// The functions of the ledger that the package uses.
  public type LedgerAPI = ICRC1.API;

  /// Build a `LedgerAPI` object based on the ledger principal.
  public func buildLedgerApi(ledgerPrincipal : Principal) : LedgerAPI {
    Prim.actorOfPrincipal<ICRC1.Service>(ledgerPrincipal)
    |> ICRC1.apiFromService(_);
  };

  /// Tells whether a failed update call can have had an effect. `e` must be the error that was
  /// caught directly at the call, not one that was thrown by other code in between.
  ///
  /// - #notCalled: the callee did not execute the call. It is safe to undo what was done for it,
  ///   for example to refund a user.
  /// - #unknown: the callee may have executed the call. The value is the error message. A refund
  ///   can pay twice.
  ///
  /// The handler uses it for its own transfers. It is meant for other calls of the application that
  /// move funds.
  public func classifyCallError(e : Error.Error) : {
    #notCalled;
    #unknown : Text;
  } = Transfer.classify(e);

  /// Creates a new handler.
  /// If `triggerOnNotifications` is set then each new deposit schedules a consolidation.
  /// Call `fetchFee` before you accept deposits, unless `initialFee` is the fee of the ledger.
  public func new(
    options : {
      ownPrincipal : Principal;
      initialFee : Nat;
      triggerOnNotifications : Bool;
    }
  ) : TokenHandler = {
    ledger = ICRC84Helper.Ledger(options.initialFee);
    data = Data.empty<Principal>();
    feeManager = FeeManager.new();
    creditManager = CreditManager.new();
    depositManager = DepositManager.new();
    allowanceManager = AllowanceManager.new();
    withdrawalManager = WithdrawalManager.new();
    transfers = Transfer.new();
    var triggerOnNotifications = options.triggerOnNotifications;
    ownPrincipal = options.ownPrincipal;
    var isFrozen_ = false;
  };

  /// Returns `true` if notifications are paused.
  public func notificationsOnPause(
    self : TokenHandler
  ) : Bool = self.depositManager.state(self.data).paused;

  /// Pauses notifications: `notify` returns null. Traps if the handler is frozen.
  public func pauseNotifications(self : TokenHandler) {
    requireNotFrozen(self);
    self.depositManager.pause(true);
  };

  /// Unpauses notifications. Traps if the handler is frozen.
  public func unpauseNotifications(self : TokenHandler) {
    requireNotFrozen(self);
    self.depositManager.pause(false);
  };

  /// Returns `true` if the handler is frozen after an unexpected error. Then `notify` returns null,
  /// `trigger` does nothing, and all functions that change credit, transfer tokens or fetch the fee
  /// trap. The exception is `resolveTransfer`. See `unfreeze`.
  public func isFrozen(self : TokenHandler) : Bool = self.isFrozen_;

  /// Unfreezes the handler after the reason was investigated. A frozen handler stays frozen across
  /// upgrades. Freezes it again and returns false if the books do not match. The application must
  /// restrict this function to its administrators.
  public func unfreeze(self : TokenHandler, ctx : Types.TokenHandlerContext) : Bool {
    self.isFrozen_ := false;
    // freezes the handler again if the books do not match
    assertInvariant(self, ctx);
  };

  /// Freezes the handler in case of unexpected errors and logs the error message to the journal.
  func freezeTokenHandler(
    self : TokenHandler,
    errorText : Text,
    ctx : Types.TokenHandlerContext,
  ) : () {
    self.isFrozen_ := true;
    ctx.log(self.ownPrincipal, #error(errorText));
  };

  /// Traps if the handler is frozen.
  func requireNotFrozen(self : TokenHandler) {
    if (self.isFrozen_) Runtime.trap("The token handler is frozen");
  };

  /// Returns the ledger fee.
  public func ledgerFee(self : TokenHandler) : Nat = self.ledger.fee();

  /// Returns the current surcharge amount.
  public func surcharge(self : TokenHandler) : Nat = self.feeManager.surcharge;

  /// Sets new surcharge amount. It applies to later operations. The application must restrict this
  /// function to its administrators.
  public func setSurcharge(
    self : TokenHandler,
    s : Nat,
    ctx : Types.TokenHandlerContext,
  ) = self.feeManager.setSurcharge(s, ctx);

  /// Returns the fee for users: ledger fee plus surcharge. It is currently the same for all types.
  /// A withdrawal from the pool only pays `ledgerFee`.
  public func fee(self : TokenHandler, _ : {
    #deposit;
    #allowance;
    #withdrawal;
  }) : Nat = self.feeManager.fee(self.ledger);

  /// Fetches and updates the fee from the ICRC1 ledger.
  /// Returns the new fee, or `null` if fetching is already in progress or the ledger call failed.
  /// Traps if the handler is frozen.
  public func fetchFee(self : TokenHandler, ctx : Types.TokenHandlerContext) : async* ?Nat {
    requireNotFrozen(self);
    let ret = await* self.ledger.loadFee(ctx);
    ignore ctx.assertInvariant();
    ret;
  };

  /// Returns a user's last known (= tracked) deposit.
  /// Null means the principal is locked (a notification or consolidation is underway),
  /// hence no value is available.
  public func trackedDeposit(self : TokenHandler, p : Principal) : ?Nat {
    let entry = self.data.entry(p);
    if (entry.locked()) null else ?entry.deposit();
  };

  /// Returns the current `TokenHandler` state.
  public func state(self : TokenHandler) : State {
    let d = self.depositManager.state(self.data);
    let w = self.withdrawalManager.state();
    let a = self.allowanceManager.state();
    {
      balance = {
        deposited = d.funds.deposited;
        underway = d.funds.underway;
        queued = d.funds.queued;
        // funds in the main account: consolidated deposits plus funds drawn from allowances, minus
        // withdrawals it can be negative if someone sent tokens to the main account directly and
        // they were withdrawn as credit
        consolidated = Int.abs(
          Int.max(0, (d.totalConsolidated + a.totalCredited : Int) - w.totalWithdrawn)
        );
        usableDeposit = self.data.usableDeposit();
      };
      flow = {
        consolidated = d.totalConsolidated;
        withdrawn = w.totalWithdrawn;
      };
      credit = {
        total = self.data.creditSum() + self.data.handlerPoolBalance();
        pool = self.data.handlerPoolBalance();
      };
      users = {
        queued = self.data.depositsCount();
        locked = self.data.locks();
        total = self.data.size();
      };
      depositManager = d;
      withdrawalManager = w;
      feeManager = self.feeManager.state(self.ledger);
    };
  };

  /// Gets the current credit amount associated with a specific principal.
  public func userCredit(self : TokenHandler, p : Principal) : Nat = self.data.entry(p).credit();

  /// Gets the current credit amount in the handler pool (collected surcharges minus fee
  /// corrections).
  public func handlerCredit(self : TokenHandler) : Int = self.data.handlerPoolBalance();

  /// Gets the current credit amount in the pool (credit debited from users, withdrawable with
  /// `withdrawFromPool`).
  public func poolCredit(self : TokenHandler) : Nat = self.creditManager.poolBalance();

  /// Moves amount from the pool to P’s credit.
  /// Returns `false` if the pool balance is insufficient.
  public func creditUser(
    self : TokenHandler,
    p : Principal,
    amount : Nat,
    ctx : Types.TokenHandlerContext,
  ) : Bool {
    requireNotFrozen(self);
    let ret = self.creditManager.creditUser(
      self.data,
      p,
      amount,
      ctx,
    );
    ignore ctx.assertInvariant();
    ret;
  };

  /// Moves amount from P’s credit to the pool.
  /// Returns `false` if P’s credit is insufficient.
  public func debitUser(
    self : TokenHandler,
    p : Principal,
    amount : Nat,
    ctx : Types.TokenHandlerContext,
  ) : Bool {
    requireNotFrozen(self);
    let ret = self.creditManager.debitUser(
      self.data,
      p,
      amount,
      ctx,
    );
    ignore ctx.assertInvariant();
    ret;
  };

  /// Checks the deposit account of `p` on the ledger and credits a new deposit. Returns the
  /// increases of the deposit and of the credit. They are 0 if there is no new deposit or if it is
  /// not larger than the fee. Returns `null` if `p` is locked, the ledger call failed,
  /// notifications are paused or the handler is frozen.
  public func notify(
    self : TokenHandler,
    p : Principal,
    ctx : Types.TokenHandlerContext,
  ) : async* ?(Nat, Nat) {
    if (self.isFrozen_) return null;
    let ?result = await* self.depositManager.notify(
      self.transfers,
      self.ledger,
      self.data,
      self.feeManager,
      func(err) { freezeTokenHandler(self, err, ctx) },
      self.triggerOnNotifications,
      p,
      ctx,
    ) else return null;
    ignore ctx.assertInvariant();
    ?result;
  };

  /// Transfers tokens from an allowance to the service and credits `p` with `amount`. `source` pays
  /// `amount` plus the fee. The spender of the allowance is the account with the principal of the
  /// service and the subaccount `toSubaccount(p)`. Returns the credit and the transaction index.
  /// #err means that no tokens were moved, see also `transfersPaused`. Throws if the outcome is
  /// unknown, then the user must not be refunded.
  public func depositFromAllowance(
    self : TokenHandler,
    p : Principal,
    source : ICRC1.Account,
    amount : Nat,
    expectedFee : ?Nat,
    ctx : Types.TokenHandlerContext,
  ) : async* DepositFromAllowanceResponse {
    requireNotFrozen(self);
    let ret = await* self.allowanceManager.depositFromAllowance(
      self.transfers,
      self.ledger,
      self.data,
      self.feeManager,
      p,
      source,
      amount,
      expectedFee,
      ctx,
    );
    ignore ctx.assertInvariant();
    ret;
  };

  /// Makes up to `n` attempts to transfer a deposit to the main account, the largest deposits
  /// first. Stops at the first failed ledger call. Does nothing if the handler is frozen or if
  /// transfers are paused. Freezes the handler if tokens are missing in a deposit account. Does not
  /// return the results, see the `#consolidated` and `#error` events.
  public func trigger(self : TokenHandler, n : Nat, ctx : Types.TokenHandlerContext) : async* () {
    if (self.isFrozen_) return;
    await* self.depositManager.trigger(
      self.transfers,
      self.ledger,
      self.data,
      self.feeManager,
      func(err) { freezeTokenHandler(self, err, ctx) },
      n,
      ctx,
    );
    ignore ctx.assertInvariant();
  };

  /// Initiates a withdrawal by transferring tokens to another account.
  /// Returns the transaction index and the amount that `to` received.
  /// The pool is reduced by `amount`. `to` receives `amount` minus the ledger fee.
  /// #err means that no tokens were moved, see also `transfersPaused`. Throws if the outcome is
  /// unknown, then the user must not be refunded.
  public func withdrawFromPool(
    self : TokenHandler,
    to : ICRC1.Account,
    amount : Nat,
    expectedFee : ?Nat,
    ctx : Types.TokenHandlerContext,
  ) : async* WithdrawResponse {
    await* withdraw(
      self,
      null,
      to,
      amount,
      expectedFee,
      ctx,
    );
  };

  /// Initiates a withdrawal by transferring tokens to another account.
  /// Returns the transaction index and the amount that `to` received.
  /// The credit of `p` is reduced by `creditAmount`. `to` receives `creditAmount` minus the fee.
  /// #err means that no tokens were moved, see also `transfersPaused`. Throws if the outcome is
  /// unknown, then the user must not be refunded.
  public func withdrawFromCredit(
    self : TokenHandler,
    p : Principal,
    to : ICRC1.Account,
    creditAmount : Nat,
    expectedFee : ?Nat,
    ctx : Types.TokenHandlerContext,
  ) : async* WithdrawResponse {
    await* withdraw(
      self,
      ?p,
      to,
      creditAmount,
      expectedFee,
      ctx,
    );
  };

  /// Withdraws from the credit of `p`, or from the pool if `p` is null.
  func withdraw(
    self : TokenHandler,
    p : ?Principal,
    to : ICRC1.Account,
    creditAmount : Nat,
    expectedFee : ?Nat,
    ctx : Types.TokenHandlerContext,
  ) : async* WithdrawResponse {
    requireNotFrozen(self);
    let ret = await* self.withdrawalManager.withdraw(
      self.transfers,
      self.ledger,
      self.data,
      self.creditManager,
      self.feeManager,
      p,
      to,
      creditAmount,
      expectedFee,
      ctx,
    );
    ignore ctx.assertInvariant();
    ret;
  };

  /// Returns the transfers whose outcome is unknown, with their ids. Transfers that are in flight
  /// are not included. An #error event with the id was logged for each of them.
  ///
  /// Until it is settled, the amount of a withdrawal stays in `lockedFunds`, the user of a
  /// consolidation stays locked, and an allowance deposit is not credited.
  public func unresolvedTransfers(
    self : TokenHandler
  ) : [(id : Nat, Transfer)] = self.transfers.unresolved.entries().toArray();

  /// Settles a transfer whose outcome was unknown, after an administrator looked it up on the
  /// ledger. The ledger stores the memo "token-handler:" with the id for each transfer. `executed`
  /// tells whether the ledger has executed it. The credit of a withdrawal that was not executed is
  /// returned, an allowance deposit that was executed is credited.
  ///
  /// Returns `false` and changes nothing if `id` is not in `unresolvedTransfers`, or if a
  /// consolidation from migrated data cannot have been executed. Each transfer can be settled only
  /// once, and not while it is in flight. The application must restrict this function to its
  /// administrators.
  public func resolveTransfer(
    self : TokenHandler,
    id : Nat,
    executed : Bool,
    ctx : Types.TokenHandlerContext,
  ) : Bool {
    let ret = self.resolve(
      id,
      executed,
      ctx,
    );
    ignore ctx.assertInvariant();
    ret;
  };

  /// Returns `true` if new transfers are paused. This happens when three transfers have an unknown
  /// outcome and none was executed in between, because then the ledger probably fails for each
  /// transfer. An #error event is logged when the pause begins.
  ///
  /// During the pause withdrawals and allowance deposits return #TemporarilyUnavailable, and
  /// `trigger` does nothing. Nothing is sent and credits do not change. After 5 minutes one
  /// transfer is let through as a test. If its outcome is unknown too then the time until the next
  /// test doubles, up to 5 hours and 20 minutes. The pause ends when the ledger has executed a
  /// transfer.
  ///
  /// Transfers that are already in flight when the pause begins are not stopped. `notify`,
  /// `resolveTransfer` and `retryTransfer` work as usual.
  public func transfersPaused(self : TokenHandler) : Bool = self.transfers.isPaused();

  /// Ends the pause at once, for example after the ledger was repaired. If transfers still fail
  /// then a new pause begins after the third one. The application must restrict this function to
  /// its administrators.
  public func resumeTransfers(self : TokenHandler) = self.transfers.resume();

  /// Allows or forbids `retryTransfer`. It is forbidden in a new handler.
  ///
  /// Allow it only if the ledger detects duplicates as ICRC-1 describes it: within a time window it
  /// answers #Duplicate to a request with the same arguments, `memo` and `created_at_time`, and
  /// after the window it answers #TooOld. The DFINITY ledgers do this. With a ledger that does not,
  /// a retry can **pay a second time**. The handler cannot find out what the ledger does.
  ///
  /// The application must restrict this function to its administrators.
  public func allowRetries(self : TokenHandler, allowed : Bool) {
    self.transfers.retriesAllowed := allowed;
  };

  /// Returns `true` if `retryTransfer` is allowed.
  public func retriesAllowed(self : TokenHandler) : Bool = self.transfers.retriesAllowed;

  /// Sends a transfer whose outcome is unknown to the ledger again, with exactly the same request.
  /// If the ledger has executed the first request then it reports a duplicate and the result is
  /// #executedBefore. Otherwise it executes the transfer now and the result is #executedNow. In
  /// both cases the transfer is settled as executed, and the transaction index is returned. Any
  /// other answer proves nothing: then the transfer stays in `unresolvedTransfers` and the result
  /// is
  /// #StillUnknown.
  ///
  /// It works only within the time window of the ledger, which is 24 hours for most ledgers. Use
  /// `resolveTransfer` afterwards, or if the transfer must not be executed any more.
  ///
  /// Traps if the handler is frozen. See `allowRetries` for the condition. The application must
  /// restrict this function to its administrators.
  public func retryTransfer(
    self : TokenHandler,
    id : Nat,
    ctx : Types.TokenHandlerContext,
  ) : async* RetryResponse {
    requireNotFrozen(self);
    let ret = await* self.retry(id, ctx);
    ignore ctx.assertInvariant();
    ret;
  };

  /// Checks that the tracked assets equal the liabilities. If not then it freezes the handler and
  /// returns `false`. It only compares the books with each other and makes no ledger call.
  public func assertInvariant(self : TokenHandler, ctx : Types.TokenHandlerContext) : Bool {
    let {
      totalConsolidated;
      funds = { deposited };
    } = self.depositManager.state(self.data);
    let {
      totalWithdrawn;
      lockedFunds;
    } = self.withdrawalManager.state();
    let { totalCredited } = self.allowanceManager.state();
    // What the service should own on the ledger: tokens in the deposit accounts and in the main
    // account, without the amounts that are reserved for withdrawals.
    let assets = (
      deposited + totalConsolidated + totalCredited
    ) : Int - lockedFunds - totalWithdrawn;

    // What it owes: credits of users, handler credit, pool, and the ledger fees of future
    // consolidations.
    let creditSum = self.data.creditSum();
    let handlerPool = self.data.handlerPoolBalance();
    let pool = self.creditManager.poolBalance();
    let { outstandingFees } = self.feeManager.state(self.ledger);
    let liabilities = creditSum + handlerPool + pool + outstandingFees : Int;

    let ok = assets == liabilities;
    if (not ok) freezeTokenHandler(self, "Invariant violation: assets != liabilities", ctx);
    ok;
  };

  /// Internal, called by the context when the ledger fee has changed.
  public func onFeeChanged(
    self : TokenHandler,
    oldFee : Nat,
    newFee : Nat,
    ctx : Types.TokenHandlerContext,
  ) : () {
    self.data.thresholdChanged(newFee); // deposits up to the fee cannot be consolidated
    self.feeManager.onFeeChanged(
      self.data,
      oldFee,
      newFee,
      ctx,
    );
  };
};
