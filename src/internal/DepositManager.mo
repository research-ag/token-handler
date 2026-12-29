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
    transfers : Transfer.Transfers,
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
        transfers,
        icrc84,
        data,
        feeManager,
        freeze,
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
    transfers : Transfer.Transfers,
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
        transfers,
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

  /// Makes the ledger call of a consolidation.
  public func send(
    c : Types.Consolidation,
    fee : Nat,
    tag : Transfer.Tag,
    ctx : Types.TokenHandlerContext,
  ) : async* ICRC1Agent.TransferResult {
    await* ICRC84Helper.consolidate(
      c.p,
      c.deposit,
      fee,
      tag,
      ctx,
    );
  };

  /// Bookkeeping for a consolidation with a known outcome: takes the deposit out of `underwayFunds`
  /// and unlocks the user. `fee` is the ledger fee in the request. Must not trap.
  public func book(
    self : DepositManager,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    {
      p;
      deposit;
    } : Types.Consolidation,
    fee : Nat,
    executed : Bool,
  ) {
    // the user is locked, hence the deposit did not change since the request
    let entry = data.entry(p);
    if (executed) {
      // If the ledger fee changed while the transfer was underway then the fee reserved
      // for this deposit has already been changed to the new value.
      // The transfer itself paid the old fee. The difference goes to the handler pool.
      let reserved = icrc84.fee();
      self.totalConsolidated += (if (deposit > fee) deposit - fee else 0);
      entry.setDeposit(0);
      feeManager.subtractFee(data, reserved);
      data.changeHandlerPool(reserved : Int - fee);
    };
    self.underwayFunds -= Nat.min(deposit, self.underwayFunds);
    ignore entry.unlock();
  };

  /// Logs the end of a consolidation. There is no event if it was not executed. `credited` is the
  /// amount that arrived in the main account.
  public func log(
    {
      p;
      deposit;
    } : Types.Consolidation,
    fee : Nat,
    executed : Bool,
    ctx : Types.TokenHandlerContext,
  ) {
    if (executed) ctx.log(p, #consolidated({
      deducted = deposit;
      credited = deposit - fee;
      fee;
    }));
  };

  /// Attempts to consolidate the funds for a particular principal. If the outcome of the transfer
  /// is unknown then the entry stays locked, its deposit stays in `underwayFunds`, and the transfer
  /// is stored in `transfers`. Unlocking it would be wrong: if the transfer was executed then the
  /// tracked deposit is too high, a retry fails forever and the next notification freezes the
  /// handler. See the module `Unresolved`.
  func consolidate(
    self : DepositManager,
    transfers : Transfer.Transfers,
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

    let consolidation : Types.Consolidation = {
      p;
      deposit;
    };
    let (id, transfer) = transfers.create(#consolidation consolidation, fee);

    await* transfers.run<ICRC1.TransferError, ICRC1Agent.TransferResult>(
      id,
      transfer,
      false,
      func(tag) : async* ICRC1Agent.TransferResult {
        await* send(
          consolidation,
          fee,
          tag,
          ctx,
        );
      },
      func(outcome) = book(
        self,
        icrc84,
        data,
        feeManager,
        consolidation,
        fee,
        outcome == #executed,
      ),
      func(outcome) : async* ICRC1Agent.TransferResult {
        switch outcome {
          case (#executed _) log(
            consolidation,
            fee,
            true,
            ctx,
          );
          // both accounts belong to the service, so this is the fee of the ledger
          case (#refused(#BadFee { expected_fee })) icrc84.setFee(expected_fee, ctx);
          case (#unknown message) ctx.log(p, #error("Consolidation outcome unknown: " # debug_show {
            id;
            p;
            deposit;
            fee;
            message;
          }));
          case _ {};
        };
        outcome;
      },
      ctx,
    );
  };

  /// Makes up to `n` consolidation attempts, the largest deposits first. They run one after the
  /// other. Stops if a ledger call fails, if transfers are paused or if the handler is frozen. A
  /// deposit that the ledger refuses to transfer is not tried again in the same run, it must not
  /// block the others.
  ///
  /// Freezes the handler if the ledger reports that a deposit account has less tokens than the
  /// tracked deposit. Only a consolidation takes tokens out of a deposit account, and the user is
  /// locked during it, so the tokens are missing for another reason. `freeze` freezes the handler.
  public func trigger(
    self : DepositManager,
    transfers : Transfer.Transfers,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    freeze : (text : Text) -> (),
    n : Nat,
    ctx : Types.TokenHandlerContext,
  ) : async* () {
    let refused = Set.empty<Principal>();
    for (_ in Nat.range(0, n)) {
      // checked in each round: the previous transfer has changed the books, and the handler can
      // have been frozen or paused in the meantime
      if (not ctx.assertInvariant() or not transfers.mayStart()) return;
      let ?entry = data.getMaxEligibleDepositExcept(
        icrc84.fee(),
        func(p) = refused.contains(p),
      ) else return;
      let deposit = entry.deposit();

      let result = await* consolidate(
        self,
        transfers,
        icrc84,
        data,
        feeManager,
        entry,
        ctx,
      );

      switch (result) {
        case (#executed _ or #refused(#BadFee _)) {};
        case (#notCalled or #unknown _) return;
        case (#refused error) {
          switch error {
            // The balance is compared because a ledger can return this error also if its fee has
            // risen and the balance is only too small for the new fee.
            case (#InsufficientFunds { balance }) if (balance < deposit) {
              freeze("Tokens are missing in a deposit account: " # debug_show {
                p = entry.key();
                deposit;
                balance;
              });
              return;
            };
            case _ {};
          };
          refused.add(entry.key());
        };
      };
    };
  };
};
