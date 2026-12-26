import Int "mo:core/Int";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";

import { Data } "Data";
import ICRC84Helper "icrc84-helper";
import Types "types";

/// The surcharge, and the ledger fees that are reserved for future consolidations.
module {
  /// Events of this module.
  public type LogEvent = Types.FeeManagerLogEvent;

  /// Fees returned by `state`.
  public type State = {
    /// The tracked fee of the ledger.
    ledger : Nat;
    /// The fee for users: `ledger` + `surcharge`.
    deposit : Nat;
    /// The part of the fee that the service keeps.
    surcharge : Nat;
    /// Ledger fees that are reserved for tracked deposits.
    outstandingFees : Nat;
  };

  /// The state of this module.
  public type FeeManager = Types.FeeManager;

  /// Creates the state of the manager. There is no surcharge.
  public func new() : FeeManager {
    let self : FeeManager = {
      var surcharge = 0;
      var outstandingFees = 0;
    };
    self;
  };

  /// The fee for users: ledger fee plus surcharge.
  public func fee(self : FeeManager, ledger : ICRC84Helper.Ledger) : Nat = ledgerFee(self, ledger) + self.surcharge;

  /// Returns the tracked fee of the ledger.
  public func ledgerFee(self : FeeManager, ledger : ICRC84Helper.Ledger) : Nat {
    ignore self;
    ledger.fee();
  };

  /// Sets the surcharge. It applies to later operations, deposits that are already credited keep the old one.
  public func setSurcharge(self : FeeManager, s : Nat, ctx : Types.TokenHandlerContext) {
    ctx.log(Principal.fromBlob(""), #surchargeUpdated({ old = self.surcharge; new = s }));
    self.surcharge := s;
  };

  /// Reserves the ledger fee for the consolidation of a new deposit.
  public func addFee(self : FeeManager, ledger : ICRC84Helper.Ledger) {
    self.outstandingFees += ledgerFee(self, ledger);
  };

  /// Releases the fee reserved for a deposit.
  /// Must not trap, it runs after a successful consolidation.
  /// If less than `fee` was reserved then the handler pool pays the difference.
  public func subtractFee(self : FeeManager, data : Data.Data<Principal>, fee : Nat) {
    let paid = Nat.min(fee, self.outstandingFees);
    self.outstandingFees -= paid;
    data.changeHandlerPool(paid : Int - fee);
  };

  /// Returns the current fees. `deposit` is the fee for users, `ledger` + `surcharge`.
  /// `outstandingFees` are the ledger fees that are reserved for tracked deposits.
  public func state(self : FeeManager, ledger : ICRC84Helper.Ledger) : State = {
    ledger = ledgerFee(self, ledger);
    surcharge = self.surcharge;
    deposit = fee(self, ledger);
    outstandingFees = self.outstandingFees;
  };

  /// Adjusts the fees reserved for all queued deposits to the new ledger fee.
  /// The handler pool pays or receives the difference, credits of users do not change.
  public func onFeeChanged(self : FeeManager, data : Data.Data<Principal>, old : Nat, new : Nat, ctx : Types.TokenHandlerContext) {
    // One fee is reserved for each deposit, i.e. outstandingFees = ledger fee * number of deposits.
    let delta = (new : Int - old) * data.depositsCount();
    data.changeHandlerPool(-delta);
    let sum = (self.outstandingFees : Int) + delta;
    assert sum >= 0;
    self.outstandingFees := Int.abs(sum);
    ctx.log(Principal.fromBlob(""), #feeUpdated({ old; new; delta }));
  };
};
