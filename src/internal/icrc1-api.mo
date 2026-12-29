import Principal "mo:core/Principal";

/// This module first provides all types required to interact with an ICRC1 ledger.
/// In particular, all argument types and response types.
///
/// It furthermore defines the actor type of an ICRC1 ledger (`Service`).
/// With it a ledger actor can be created as follows:
///
/// ```
/// actor ("ryjl3-tyaaa-aaaaa-aaaba-cai") : ICRC1.Service;
/// ```
///
/// Finally it defines a type `API` that abstracts the ledger's API from the actor. It is a record
/// of shared functions. This type is useful to pass the ledger's API around without having to pass
/// around the actor. It is also useful for testing purposes because one can easily mock the
/// ledger's API without having to create an actor.
///
/// This module is general-purpose. It is not specific to the TokenHandler.
module ICRC1 {
  /// 32 bytes that select one of the accounts of an owner.
  public type Subaccount = Blob;

  /// An account on the ledger. A missing subaccount is the same as 32 zero bytes.
  public type Account = {
    owner : Principal;
    subaccount : ?Subaccount;
  };

  /// Arguments of `icrc1_transfer`.
  public type TransferArgs = {
    /// Subaccount of the caller that pays.
    from_subaccount : ?Subaccount;
    /// The account that receives the tokens.
    to : Account;
    /// The amount that `to` receives.
    amount : Nat;
    /// The expected fee, null to accept any fee. It is charged on top of `amount`.
    fee : ?Nat;
    /// Data that the ledger stores with the transfer.
    memo : ?Blob;
    /// Time of creation in nanoseconds. It lets the ledger detect duplicates.
    created_at_time : ?Nat64;
  };

  /// Reasons why `icrc1_transfer` did not transfer anything.
  public type TransferError = {
    /// The caller expected another fee.
    #BadFee : { expected_fee : Nat };
    /// The amount is too small to be burned.
    #BadBurn : { min_burn_amount : Nat };
    /// The account has less than the amount plus the fee.
    #InsufficientFunds : { balance : Nat };
    /// `created_at_time` is too long ago.
    #TooOld;
    /// `created_at_time` is later than the time of the ledger.
    #CreatedInFuture : { ledger_time : Nat64 };
    /// The ledger has already executed the same transfer.
    #Duplicate : { duplicate_of : Nat };
    /// The ledger cannot execute transfers at the moment.
    #TemporarilyUnavailable;
    /// Any other error.
    #GenericError : {
      error_code : Nat;
      message : Text;
    };
  };

  /// Response of `icrc1_transfer`.
  public type TransferResult = {
    /// Executed. The value is the transaction index.
    #Ok : Nat;
    /// Not executed.
    #Err : TransferError;
  };

  /// Reasons why `icrc2_transfer_from` did not transfer anything.
  public type TransferFromError = {
    /// The caller expected another fee.
    #BadFee : { expected_fee : Nat };
    /// The amount is too small to be burned.
    #BadBurn : { min_burn_amount : Nat };
    /// The account has less than the amount plus the fee.
    #InsufficientFunds : { balance : Nat };
    /// The allowance is smaller than the amount plus the fee.
    #InsufficientAllowance : { allowance : Nat };
    /// `created_at_time` is too long ago.
    #TooOld;
    /// `created_at_time` is later than the time of the ledger.
    #CreatedInFuture : { ledger_time : Nat64 };
    /// The ledger has already executed the same transfer.
    #Duplicate : { duplicate_of : Nat };
    /// The ledger cannot execute transfers at the moment.
    #TemporarilyUnavailable;
    /// Any other error.
    #GenericError : {
      error_code : Nat;
      message : Text;
    };
  };

  /// Arguments of `icrc2_transfer_from`.
  public type TransferFromArgs = {
    /// Subaccount of the caller that the allowance was given to.
    spender_subaccount : ?Blob;
    /// The account that pays.
    from : Account;
    /// The account that receives the tokens.
    to : Account;
    /// The amount that `to` receives.
    amount : Nat;
    /// The expected fee, null to accept any fee. It is charged on top of `amount`.
    fee : ?Nat;
    /// Data that the ledger stores with the transfer.
    memo : ?Blob;
    /// Time of creation in nanoseconds. It lets the ledger detect duplicates.
    created_at_time : ?Nat64;
  };

  /// Response of `icrc2_transfer_from`.
  public type TransferFromResult = {
    /// Executed. The value is the transaction index.
    #Ok : Nat;
    /// Not executed.
    #Err : TransferFromError;
  };

  // Note: The functions icrc1_fee and icrc1_balance_of in the type below are actually query
  // functions. However, for an inter-canister call it makes no difference if we declare them as
  // query or not. If we don't declare them as query then this gives us more flexibility for
  // testing.
  /// The functions of an ICRC-1 and ICRC-2 ledger that this package uses.
  public type Service = actor {
    /// Returns the fee of the ledger.
    icrc1_fee : () -> async Nat;
    /// Returns the balance of an account.
    icrc1_balance_of : Account -> async Nat;
    /// Transfers tokens of the caller.
    icrc1_transfer : TransferArgs -> async TransferResult;
    /// Transfers tokens of another account that has given an allowance to the caller.
    icrc2_transfer_from : TransferFromArgs -> async TransferFromResult;
  };

  /// The same functions as a record. Tests can replace them.
  public type API = {
    /// See `icrc1_fee`.
    fee : shared () -> async Nat;
    /// See `icrc1_balance_of`.
    balance_of : shared Account -> async Nat;
    /// See `icrc1_transfer`.
    transfer : shared TransferArgs -> async TransferResult;
    /// See `icrc2_transfer_from`.
    transfer_from : shared TransferFromArgs -> async TransferFromResult;
  };

  /// Returns the functions of a ledger actor as a record.
  public func apiFromService(x : Service) : API = {
    fee = x.icrc1_fee;
    balance_of = x.icrc1_balance_of;
    transfer = x.icrc1_transfer;
    transfer_from = x.icrc2_transfer_from;
  };
};
