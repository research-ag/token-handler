import Map "mo:core/Map";
import Principal "mo:core/Principal";

import { Data } "Data";
import ICRC1 "icrc1-api";

/// Types that several modules share. The managers define the functions for the types with their
/// names.
module {
  /// The complete state of a handler for one ledger. It is stable.
  public type TokenHandler = {
    /// The canister that owns the main account and the deposit accounts.
    ownPrincipal : Principal;
    /// Lock, credit and deposit of each user.
    data : Data.Data<Principal>;
    /// State of the deposits by transfer.
    depositManager : DepositManager;
    /// State of the pool.
    creditManager : CreditManager;
    /// Surcharge and reserved fees.
    feeManager : FeeManager;
    /// The tracked fee of the ledger.
    ledger : Ledger;
    /// State of the withdrawals.
    withdrawalManager : WithdrawalManager;
    /// State of the deposits via allowance.
    allowanceManager : AllowanceManager;
    /// Transfers whose outcome is unknown.
    transfers : Transfers;
    /// True if each new deposit schedules a consolidation.
    var triggerOnNotifications : Bool;
    /// True after an error in the books was found. Most functions then trap, see `isFrozen`.
    var isFrozen_ : Bool;
  };

  /// Ledger functions and callbacks for a `TokenHandler`. It is not stable.
  /// Create it with `TokenHandlerContext.new`, the fee accounting depends on `onFeeChanged`.
  public type TokenHandlerContext = {
    /// The functions of the ledger.
    api : ICRC1.API;
    /// The same as in the handler.
    ownPrincipal : Principal;
    /// Checks the books, and freezes the handler if they are wrong. Returns false if the handler is
    /// frozen, for this or for another reason.
    assertInvariant : () -> Bool;
    /// Corrects the reserved fees after a change of the ledger fee.
    onFeeChanged : (oldFee : Nat, newFee : Nat) -> ();
    /// Receives each event with the user it belongs to. The principal is empty if there is no user.
    log : (Principal, LogEvent) -> ();
  };

  /// The tracked fee of a ledger, see `ICRC84Helper`.
  public type Ledger = {
    /// The last known fee.
    var fee : Nat;
    /// True while `loadFee` is underway.
    var feeLock : Bool;
  };

  /// Transfers of all kinds whose outcome is unknown.
  public type Transfers = {
    /// Id of the next transfer. All kinds share the ids.
    var nextId : Nat;
    /// Transfers whose outcome is unknown, by id. A transfer that is in flight is not in the map.
    unresolved : Map.Map<Nat, Transfer>;
    /// True if the ledger detects duplicates, see `allowRetries`.
    var retriesAllowed : Bool;
    /// Number of new transfers in a row whose outcome is unknown. Transfers that were certainly not
    /// executed do not count and do not end the row. New transfers are paused if it is too large,
    /// see `Transfer`.
    var unknownInRow : Nat;
    /// While transfers are paused: the time from which one test transfer is allowed.
    var nextTest : Int;
  };

  /// A transfer. It contains everything that the request to the ledger is made of, so that exactly
  /// the same request can be sent again. It is only stored if its outcome is unknown.
  public type Transfer = {
    /// The purpose of the transfer.
    kind : TransferKind;
    /// The ledger fee in the request.
    fee : Nat;
    /// `created_at_time` in the request. It is null for transfers from migrated data. They cannot
    /// be sent again.
    createdAt : ?Nat64;
  };

  /// The purpose of a transfer, with the data that its bookkeeping needs.
  public type TransferKind = {
    /// From the main account to a user.
    #withdrawal : Withdrawal;
    /// From a deposit account to the main account.
    #consolidation : Consolidation;
    /// From an external account to the main account.
    #allowanceDeposit : AllowanceDeposit;
  };

  /// State of the deposits via allowance.
  public type AllowanceManager = {
    /// Sum of all amounts that arrived in the main account: credits plus surcharges.
    var totalCredited : Nat;
  };

  /// A deposit via allowance. As long as its outcome is unknown it is not part of the books.
  public type AllowanceDeposit = {
    /// The user who gets the credit.
    p : Principal;
    /// The account that the tokens are drawn from.
    source : ICRC1.Account;
    /// The credit for the user.
    creditAmount : Nat;
    /// The surcharge that applied when the deposit was made. `creditAmount + surcharge` arrives in
    /// the main account.
    surcharge : Nat;
  };

  /// Events of deposits via allowance.
  public type AllowanceManagerLogEvent = {
    /// `amount` = credited + surcharge. It does not include the ledger fee.
    #allowanceDrawn : {
      /// The amount that arrived in the main account.
      amount : Nat;
      /// The credit for the user.
      credited : Nat;
      /// The part that the service keeps.
      surcharge : Nat;
    };
  };

  /// State of the deposits by transfer.
  public type DepositManager = {
    /// True if notifications are paused.
    var paused : Bool;
    /// Sum of all amounts that consolidations have moved to the main account, without ledger fees.
    var totalConsolidated : Nat;
    /// Sum of all credits given for deposits. Only for statistics.
    var totalCredited : Nat;
    /// Sum of the deposits with a consolidation that is in flight or has an unknown outcome.
    var underwayFunds : Nat;
  };

  /// A transfer of a deposit to the main account. The user is locked until it is settled.
  public type Consolidation = {
    /// The user of the deposit account.
    p : Principal;
    /// The amount that leaves the deposit account, including the ledger fee.
    deposit : Nat;
  };

  /// Events of deposits by transfer.
  public type DepositManagerLogEvent = {
    /// A deposit was detected for a user without tracked deposit. The fees are charged now.
    #newDeposit : {
      /// The detected deposit.
      depositInc : Nat;
      /// The credit for the user: deposit minus both fees.
      creditInc : Nat;
      /// The fee that is reserved for the consolidation.
      ledgerFee : Nat;
      /// The part that the service keeps.
      surcharge : Nat;
    };
    /// The tracked deposit increased. No fees are charged for the increase.
    #depositInc : Nat;
    /// `credited` arrived in the main account, `deducted` = credited + fee.
    #consolidated : {
      /// The amount that left the deposit account.
      deducted : Nat;
      /// The amount that arrived in the main account.
      credited : Nat;
      /// The ledger fee.
      fee : Nat;
    };
  };

  /// Surcharge and reserved fees.
  public type FeeManager = {
    /// The part of the fee that the service keeps.
    var surcharge : Nat;
    /// Ledger fees that are reserved for tracked deposits.
    var outstandingFees : Nat;
  };

  /// Events of fee changes.
  public type FeeManagerLogEvent = {
    /// `delta` is the change of the fees that are reserved for the queued deposits.
    #feeUpdated : {
      old : Nat;
      new : Nat;
      delta : Int;
    };
    /// The service has changed the surcharge.
    #surchargeUpdated : {
      old : Nat;
      new : Nat;
    };
  };

  /// State of the withdrawals.
  public type WithdrawalManager = {
    /// Sum of all amounts that left the main account, including ledger fees.
    var totalWithdrawn : Nat;
    /// Credit that is reserved for withdrawals that are in flight or have an unknown outcome.
    var lockedFunds : Nat;
  };

  /// A withdrawal. As long as its outcome is unknown `creditAmount` is part of `lockedFunds`.
  public type Withdrawal = {
    /// The user whose credit was used, null for a withdrawal from the pool.
    p : ?Principal;
    /// The account that receives the tokens.
    to : ICRC1.Account;
    /// The deducted credit.
    creditAmount : Nat;
    /// The amount that leaves the main account, including the ledger fee.
    withdrawn : Nat;
  };

  /// Events of withdrawals.
  public type WithdrawalManagerLogEvent = {
    /// `amount` = deducted credit, `withdrawn` includes the ledger fee.
    #withdraw : {
      /// The account that received the tokens.
      to : ICRC1.Account;
      /// The deducted credit.
      amount : Nat;
      /// The amount that left the main account.
      withdrawn : Nat;
      /// The part that the service keeps.
      surcharge : Nat;
    };
    /// Credit was locked for a withdrawal (positive), or returned because nothing was transferred
    /// (negative).
    #locked : Int;
  };

  /// State of the pool.
  public type CreditManager = {
    /// Credit that belongs to the service, for example payments of users.
    var pool : Nat;
  };

  /// Events of credit changes without a ledger call.
  public type CreditManagerLogEvent = {
    /// Moved from the pool to the user.
    #credited : Nat;
    /// Moved from the user to the pool.
    #debited : Nat;
  };

  /// The principal of events that do not belong to a user.
  public func noUser() : Principal = Principal.fromBlob("");

  /// Events of transfers whose outcome was unknown.
  public type UnresolvedLogEvent = {
    /// The transfer was settled. The change of the books has its own event, which is logged before.
    /// It has none if a consolidation or an allowance deposit was not executed.
    #transferSettled : {
      /// The id of the transfer.
      id : Nat;
      /// The purpose of the transfer.
      kind : TransferKind;
      /// True if the ledger has executed the transfer.
      executed : Bool;
      /// Who found out: an administrator with `resolveTransfer`, or the ledger with
      /// `retryTransfer`.
      by : {
        #administrator;
        #retry;
      };
    };
  };

  /// All events that are passed to the log function of the context.
  public type LogEvent = DepositManagerLogEvent
  or AllowanceManagerLogEvent
  or WithdrawalManagerLogEvent
  or CreditManagerLogEvent
  or FeeManagerLogEvent
  or UnresolvedLogEvent
  or {
    /// The handler was frozen, the outcome of a transfer is unknown, or new transfers are paused.
    #error : Text;
  };
};
