import Map "mo:core/Map";
import Set "mo:core/Set";

import { Data } "Data";
import ICRC1 "icrc1-api";

module {

  /// The complete state of a handler for one ledger. It is stable.
  public type TokenHandler = {
    ownPrincipal : Principal;
    data : Data.Data<Principal>;
    depositManager : DepositManager;
    creditManager : CreditManager;
    feeManager : FeeManager;
    ledger : Ledger;
    withdrawalManager : WithdrawalManager;
    allowanceManager : AllowanceManager;
    var triggerOnNotifications : Bool;
    var isFrozen_ : Bool;
  };

  /// Ledger functions and callbacks for a `TokenHandler`. It is not stable.
  /// Create it with `TokenHandlerContext.new`, the fee accounting depends on `onFeeChanged`.
  public type TokenHandlerContext = {
    api : ICRC1.API;
    ownPrincipal : Principal;
    assertInvariant : () -> Bool;
    onFeeChanged : (oldFee : Nat, newFee : Nat) -> ();
    log : (Principal, LogEvent) -> ();
  };

  public type Ledger = {
    var fee : Nat;
    var feeLock : Bool;
  };

  public type AllowanceManager = {
    var totalCredited : Nat;
    /// Id of the next allowance deposit.
    var nextId : Nat;
    /// Allowance deposits whose outcome is unknown, by id. They are not part of the books yet.
    unresolved : Map.Map<Nat, AllowanceDeposit>;
  };

  public type AllowanceDeposit = {
    /// The user who gets the credit.
    p : Principal;
    /// The account that the tokens are drawn from.
    source : ICRC1.Account;
    /// The credit for the user.
    creditAmount : Nat;
    /// The surcharge that applied when the deposit was made. `creditAmount + surcharge` arrives in the main account.
    surcharge : Nat;
  };

  public type AllowanceManagerLogEvent = {
    /// `amount` = credited + surcharge. It does not include the ledger fee.
    #allowanceDrawn : {
      amount : Nat;
      credited : Nat;
      surcharge : Nat;
    };
  };

  public type DepositManager = {
    var paused : Bool;
    var totalConsolidated : Nat;
    var totalCredited : Nat;
    var underwayFunds : Nat;
    /// Users with a consolidation whose outcome is unknown.
    unresolved : Set.Set<Principal>;
  };

  public type DepositManagerLogEvent = {
    /// A deposit was detected for a user without tracked deposit. The fees are charged now.
    #newDeposit : {
      depositInc : Nat;
      creditInc : Nat;
      ledgerFee : Nat;
      surcharge : Nat;
    };
    /// The tracked deposit increased. No fees are charged for the increase.
    #depositInc : Nat;
    /// `credited` arrived in the main account, `deducted` = credited + fee.
    #consolidated : {
      deducted : Nat;
      credited : Nat;
      fee : Nat;
    };
  };

  public type FeeManager = {
    var surcharge : Nat;
    var outstandingFees : Nat;
  };

  public type FeeManagerLogEvent = {
    /// `delta` is the change of the fees that are reserved for the queued deposits.
    #feeUpdated : { old : Nat; new : Nat; delta : Int };
    #surchargeUpdated : { old : Nat; new : Nat };
  };

  public type WithdrawalManager = {
    var totalWithdrawn : Nat;
    var lockedFunds : Nat;
    /// Id of the next withdrawal.
    var nextId : Nat;
    /// Withdrawals whose outcome is unknown, by id. Their amounts are part of `lockedFunds`.
    unresolved : Map.Map<Nat, Withdrawal>;
  };

  public type Withdrawal = {
    /// The user whose credit was used, null for a withdrawal from the pool.
    p : ?Principal;
    to : ICRC1.Account;
    /// The deducted credit.
    creditAmount : Nat;
    /// The amount that leaves the main account, including the ledger fee.
    withdrawn : Nat;
  };

  public type WithdrawalManagerLogEvent = {
    /// `amount` = deducted credit, `withdrawn` includes the ledger fee.
    #withdraw : {
      to : ICRC1.Account;
      amount : Nat;
      withdrawn : Nat;
      surcharge : Nat;
    };
    /// Credit was locked for a withdrawal (positive), or returned because nothing was transferred (negative).
    #locked : Int;
  };

  public type CreditManager = {
    var pool : Nat;
  };

  public type CreditManagerLogEvent = {
    #credited : Nat;
    #debited : Nat;
  };

  public type LogEvent = DepositManagerLogEvent or AllowanceManagerLogEvent or WithdrawalManagerLogEvent or CreditManagerLogEvent or FeeManagerLogEvent or {
    /// The handler was frozen, or the outcome of a transfer is unknown.
    #error : Text;
  };
};
