import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Set "mo:core/Set";
import { type Result } "mo:core/Types";

import {
  Data;
  Entry;
} "Data";
import FeeManager "FeeManager";
import Transfer "Transfer";
import ICRC1Agent "icrc1-agent";
import ICRC1 "icrc1-api";
import ICRC84Helper "icrc84-helper";
import Types "types";

/// Deposits by a transfer to the deposit account of a user: detection (`notify`) and transfer to
/// the main account (consolidation, `trigger`).
module {
  /// Totals returned by `state`.
  public type State = {
    /// True if notifications are paused.
    paused : Bool;
    /// Sum of all amounts that consolidations have moved to the main account, without ledger fees.
    totalConsolidated : Nat;
    /// Sum of all credits given for deposits. Only for statistics.
    totalCredited : Nat;
    /// The tokens in the deposit accounts, as far as they are tracked.
    funds : {
      /// All tracked deposits: `underway` + `queued`.
      deposited : Nat;
      /// Deposits with a consolidation that is in flight or has an unknown outcome.
      underway : Nat;
      /// Deposits that wait for their consolidation.
      queued : Nat;
    };
  };

  /// Events of this module.
  public type LogEvent = Types.DepositManagerLogEvent;

  /// The state of this module.
  public type DepositManager = Types.DepositManager;

  /// Creates the state of the manager. Notifications are not paused.
  public func new() : DepositManager {
    {
      var paused = false;
      var totalConsolidated = 0;
      var totalCredited = 0;
      var underwayFunds = 0;
      unresolved = Set.empty<Principal>();
    };
  };

  /// Returns the totals of the manager and the tracked deposits. `deposited` = `queued` +
  /// `underway`, where `underway` are deposits with a consolidation that is not settled yet.
  public func state(self : DepositManager, data : Data.Data<Principal>) : State = {
    paused = self.paused;
    totalCredited = self.totalCredited;
    totalConsolidated = self.totalConsolidated;
    funds = {
      deposited = data.depositSum();
      underway = self.underwayFunds;
      queued = data.depositSum() - self.underwayFunds;
    };
  };

  /// Pause or unpause notifications.
  public func pause(self : DepositManager, b : Bool) {
    self.paused := b;
  };

  /// The part of `notify` that runs while the entry is locked. See `notify` for the result.
  /// `freeze` freezes the handler.
  func do_notify(
    self : DepositManager,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    freeze : (text : Text) -> (),
    triggerOnNotifications : Bool,
    p : Principal,
    entry : Entry.Entry<Principal>,
    ctx : Types.TokenHandlerContext,
  ) : async* ?(Nat, Nat) {
    // Everything after this call runs in one message without another `await`: it is booked
    // completely or not at all.
    let #ok latestDeposit = await* ICRC84Helper.loadDeposit(p, ctx) else return null;

    let prevDeposit = entry.deposit();
    // Only a consolidation takes tokens out of a deposit account, and it needs the lock that this
    // function holds. Hence a lower balance means that something is seriously wrong.
    if (latestDeposit < prevDeposit) {
      freeze("latestDeposit < prevDeposit on notify");
      return null;
    };
    if (latestDeposit == prevDeposit or latestDeposit <= feeManager.fee(icrc84)) return ?(0, 0);
    entry.setDeposit(latestDeposit);

    // The fees are charged once for each consolidation, i.e. only if there was no deposit yet. The
    // ledger fee stays reserved in `outstandingFees` until the consolidation pays it, the surcharge
    // goes to the handler credit.
    let depositInc = latestDeposit - prevDeposit : Nat;
    let creditInc = depositInc - (if (prevDeposit == 0) feeManager.fee(icrc84) else 0) : Nat;

    assert entry.changeCredit(creditInc);
    self.totalCredited += creditInc;

    if (prevDeposit == 0) {
      let surcharge = feeManager.surcharge;
      let ledgerFee = icrc84.fee();
      feeManager.addFee(icrc84);
      data.changeHandlerPool(surcharge);
      ctx.log(
        p,
        #newDeposit {
          depositInc;
          creditInc;
          ledgerFee;
          surcharge;
        },
      );
    } else {
      ctx.log(p, #depositInc(depositInc));
    };

    if (triggerOnNotifications) {
      // schedule a canister self-call to initiate the consolidation
      // we need try-catch so that we don't trap if scheduling fails synchronously
      try ignore async await* trigger(
        self,
        icrc84,
        data,
        feeManager,
        1,
        ctx,
      ) catch (_) {};
    };
    return ?(depositInc, creditInc);
  };

  /// Checks the deposit account of `p` on the ledger and credits a new deposit. Schedules a
  /// consolidation if `triggerOnNotifications` is set. Returns the increases of the deposit and of
  /// the credit. They are 0 if there is no new deposit or if it is not larger than the fee. Returns
  /// null if:
  /// - the lock cannot be obtained
  /// - the ledger could not be called
  /// - notifications are paused entirely
  /// - the deposit balance decreased (the handler is frozen in this case)
  /// Errors of the ledger call are not thrown.
  public func notify(
    self : DepositManager,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    freeze : (text : Text) -> (),
    triggerOnNotifications : Bool,
    p : Principal,
    ctx : Types.TokenHandlerContext,
  ) : async* ?(Nat, Nat) {
    if (self.paused) return null;
    let entry = data.entry(p);
    if (not entry.lock()) return null;

    // The balance query has no side effects, hence it is always right to release the lock.
    // `finally` also runs if code after the await traps, including code of the caller that runs in
    // the same message.
    try {
      await* do_notify(
        self,
        icrc84,
        data,
        feeManager,
        freeze,
        triggerOnNotifications,
        p,
        entry,
        ctx,
      );
    } finally ignore entry.unlock();
  };

  /// Bookkeeping for an executed consolidation that paid `fee`. Releases the lock. Must not trap.
  func settle(
    self : DepositManager,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    entry : Entry.Entry<Principal>,
    deposit : Nat,
    fee : Nat,
  ) {
    // If the ledger fee changed while the transfer was underway then the fee reserved
    // for this deposit has already been changed to the new value.
    // The transfer itself paid the old fee. The difference goes to the handler pool.
    let reserved = icrc84.fee();
    self.totalConsolidated += (if (deposit > fee) deposit - fee else 0);
    entry.setDeposit(0);
    feeManager.subtractFee(data, reserved);
    data.changeHandlerPool(reserved : Int - fee);
    release(self, entry, deposit);
  };

  /// Logs an executed consolidation. `credited` is the amount that arrived in the main account.
  func logConsolidated(
    p : Principal,
    deposit : Nat,
    fee : Nat,
    ctx : Types.TokenHandlerContext,
  ) {
    ctx.log(p, #consolidated({
      deducted = deposit;
      credited = deposit - fee;
      fee;
    }));
  };

  /// Ends a consolidation: takes the deposit out of `underwayFunds` and unlocks the entry. Must not
  /// trap.
  func release(self : DepositManager, entry : Entry.Entry<Principal>, deposit : Nat) {
    self.underwayFunds -= Nat.min(deposit, self.underwayFunds);
    ignore entry.unlock();
  };

  /// Attempts to consolidate the funds for a particular principal. If the outcome of the transfer
  /// is unknown then the entry stays locked, its deposit stays in `underwayFunds`, and the user is
  /// added to `unresolved`. Unlocking it would be wrong: if the transfer was executed then the
  /// tracked deposit is too high, a retry fails forever and the next notification freezes the
  /// handler. See `resolve`.
  func consolidate(
    self : DepositManager,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    entry : Entry.Entry<Principal>,
    ctx : Types.TokenHandlerContext,
  ) : async* ICRC1Agent.TransferResult {
    assert entry.lock(); // cannot fail, `trigger` selects an unlocked entry in the same message
    let deposit = entry.deposit();
    let fee = icrc84.fee();
    self.underwayFunds += deposit;
    let p = entry.key();

    await* Transfer.run<ICRC1.TransferError, ICRC1Agent.TransferResult>(
      func() : async* ICRC1Agent.TransferResult {
        await* ICRC84Helper.consolidate(
          p,
          deposit,
          fee,
          ctx,
        );
      },
      func(outcome) = switch outcome {
        case (#executed) settle(
          self,
          icrc84,
          data,
          feeManager,
          entry,
          deposit,
          fee,
        );
        case (#failed) release(self, entry, deposit);
      },
      func() = self.unresolved.add(p),
      func(outcome) : async* ICRC1Agent.TransferResult {
        switch outcome {
          case (#executed _) logConsolidated(
            p,
            deposit,
            fee,
            ctx,
          );
          // both accounts belong to the service, so this is the fee of the ledger
          case (#refused(#BadFee { expected_fee })) icrc84.setFee(expected_fee, ctx);
          case (#unknown message) ctx.log(p, #error("Consolidation outcome unknown: " # debug_show {
            p;
            deposit;
            fee;
            message;
          }));
          case _ {};
        };
        outcome;
      },
    );
  };

  /// Settles a consolidation whose outcome was unknown, after an operator looked it up on the
  /// ledger. `executed` is null if the transfer did not happen, otherwise the fee it paid (see the
  /// #error event). Returns false if `p` is not in `unresolved`, i.e. if the consolidation is still
  /// in flight or was already settled.
  public func resolve(
    self : DepositManager,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    p : Principal,
    executed : ?Nat,
    ctx : Types.TokenHandlerContext,
  ) : Bool {
    if (not self.unresolved.contains(p)) return false;
    let entry = data.entry(p); // locked, hence the deposit did not change since the transfer
    let deposit = entry.deposit();
    switch (executed) {
      case (?fee) {
        if (fee > deposit) return false;
        settle(
          self,
          icrc84,
          data,
          feeManager,
          entry,
          deposit,
          fee,
        );
        logConsolidated(
          p,
          deposit,
          fee,
          ctx,
        );
      };
      case null release(self, entry, deposit);
    };
    self.unresolved.remove(p);
    true;
  };

  /// Makes up to `n` consolidation attempts, the largest deposits first. They run one after the
  /// other. Stops if a ledger call fails or if the books do not match any more. A deposit that the
  /// ledger refuses to transfer is not tried again in the same run, it must not block the others.
  public func trigger(
    self : DepositManager,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    n : Nat,
    ctx : Types.TokenHandlerContext,
  ) : async* () {
    let refused = Set.empty<Principal>();
    for (_ in Nat.range(0, n)) {
      if (
        not ctx.assertInvariant()
      ) return; // checked in each round, the previous transfer has changed the books
      let ?entry = data.getMaxEligibleDepositExcept(
        icrc84.fee(),
        func(p) = refused.contains(p),
      ) else return;

      let result = await* consolidate(
        self,
        icrc84,
        data,
        feeManager,
        entry,
        ctx,
      );

      switch (result) {
        case (#executed _ or #refused(#BadFee _)) {};
        case (#notCalled or #unknown _) return;
        case (#refused _) refused.add(entry.key());
      };
    };
  };
};
