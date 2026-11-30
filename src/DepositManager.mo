import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import { type Result } "mo:core/Types";

import { Data; Entry } "Data";
import FeeManager "FeeManager";
import ICRC1 "icrc1-api"; // only needed for error types
import ICRC84Helper "icrc84-helper";
import Types "types";

module {

  public type State = {
    paused : Bool;
    totalConsolidated : Nat;
    totalCredited : Nat;
    funds : {
      deposited : Nat;
      underway : Nat;
      queued : Nat;
    };
  };

  public type ConsolidationError = ICRC1.TransferError or {
    #CallIcrc1LedgerError;
  };

  public type LogEvent = Types.DepositManagerLogEvent;

  public type TransferResponse = Result<Nat, ConsolidationError>;

  public type DepositManager = Types.DepositManager;

  public func new() : DepositManager {
    {
      var paused = false;
      var totalConsolidated = 0;
      var totalCredited = 0;
      var underwayFunds = 0;
    };
  };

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

  func do_notify(
    self : DepositManager,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    trap : (text : Text) -> (),
    triggerOnNotifications : Bool,
    p : Principal,
    entry : Entry.Entry<Principal>,
    ctx : Types.TokenHandlerContext,
  ) : async* ?(Nat, Nat) {
    let #ok latestDeposit = await* ICRC84Helper.loadDeposit(icrc84, p, ctx) else return null;

    if (latestDeposit <= feeManager.fee(icrc84)) {
      return ?(0, 0);
    };

    let prevDeposit = entry.deposit();
    if (latestDeposit < prevDeposit) {
      // `trap` freezes the handler but does not abort execution
      trap("latestDeposit < prevDeposit on notify");
      return null;
    };
    if (latestDeposit == prevDeposit) return ?(0, 0);
    entry.setDeposit(latestDeposit);

    let depositInc = latestDeposit - prevDeposit : Nat;
    let creditInc = depositInc - (if (prevDeposit == 0) feeManager.fee(icrc84) else 0) : Nat;

    assert entry.changeCredit(creditInc);
    self.totalCredited += creditInc;

    if (prevDeposit == 0) {
      let surcharge = feeManager.surcharge;
      let ledgerFee = feeManager.ledgerFee(icrc84);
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
      try ignore async await* trigger(self, icrc84, data, feeManager, 1, ctx) catch (_) {};
    };
    return ?(depositInc, creditInc);
  };

  /// Notifies of a deposit and schedules consolidation process.
  /// Returns the newly detected deposit if successful.
  /// Returns null if:
  /// - the lock cannot be obtained
  /// - the ledger could not be called
  /// - notifications are paused entirely
  /// - the deposit balance decreased (the handler is frozen in this case)
  /// This function never throws.
  public func notify(
    self : DepositManager,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    trap : (text : Text) -> (),
    triggerOnNotifications : Bool,
    p : Principal,
    ctx : Types.TokenHandlerContext,
  ) : async* ?(Nat, Nat) {
    if (self.paused) return null;
    let entry = data.entry(p);
    if (not entry.lock()) return null;

    let ret = await* do_notify(self, icrc84, data, feeManager, trap, triggerOnNotifications, p, entry, ctx);

    assert entry.unlock();

    return ret;
  };

  /// Attempts to consolidate the funds for a particular principal.
  func consolidate(
    self : DepositManager,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    entry : Entry.Entry<Principal>,
    ctx : Types.TokenHandlerContext,
  ) : async* TransferResponse {
    // read deposit amount from registry and erase it
    // we will add it again if the consolidation fails
    assert entry.lock();
    let deposit = entry.deposit();
    self.underwayFunds += deposit;

    let fee = feeManager.ledgerFee(icrc84);
    let consolidated : Nat = deposit - fee;

    // transfer funds to the main account
    let res = await* icrc84.consolidate(entry.key(), deposit, ctx);

    // process result
    switch (res) {
      case (#ok _) {
        self.totalConsolidated += consolidated;
        entry.setDeposit(0);
        // If the ledger fee changed while the transfer was underway then the fee reserved
        // for this deposit has already been changed to the new value.
        // The transfer itself paid the old fee. The difference goes to the handler pool.
        let reserved = feeManager.ledgerFee(icrc84);
        feeManager.subtractFee(reserved);
        if (reserved != fee) {
          data.changeHandlerPool(reserved : Int - fee);
          ctx.log(entry.key(), #consolidationFeeAdjusted({ reserved; paid = fee }));
        };
        ctx.log(entry.key(), #consolidated({ deducted = deposit; credited = consolidated; fee }));
      };
      case (#err _) {};
    };

    self.underwayFunds -= deposit;

    assert entry.unlock();

    res;
  };

  /// Triggers the processing deposits.
  /// n - desired number of potential consolidations.
  public func trigger(
    self : DepositManager,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    n : Nat,
    ctx : Types.TokenHandlerContext,
  ) : async* () {
    for (_ in Nat.range(0, n)) {
      let ?entry = data.getMaxEligibleDeposit(feeManager.ledgerFee(icrc84)) else return;

      let result = await* consolidate(self, icrc84, data, feeManager, entry, ctx);

      switch (result) {
        case (#err(#CallIcrc1LedgerError)) return;
        case _ {};
      };
    };
  };
};
