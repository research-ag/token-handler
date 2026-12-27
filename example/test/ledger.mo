import Blob "mo:core/Blob";
import Map "mo:core/Map";
import Nat64 "mo:core/Nat64";
import Order "mo:core/Order";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

/// The part of an ICRC-1 and ICRC-2 ledger that the examples need. For tests only.
actor class Ledger(initialFee : Nat) {
  /// An account on the ledger. A missing subaccount is the same as 32 zero bytes.
  public type Account = {
    owner : Principal;
    subaccount : ?Blob;
  };

  /// Balance of each account.
  let balances = Map.empty<Account, Nat>();
  /// Allowances by owner of the tokens and spender.
  let allowances = Map.empty<(Account, Account), Nat>();
  /// The fee of each transfer.
  var fee = initialFee;
  /// Block index of each request that has a `created_at_time`. It is executed only once.
  let requests = Map.empty<Text, Nat>();
  /// Index of the latest block.
  var block = 0;
  /// See `failAfterNextTransfer`.
  var failAfterTransfer = false;

  /// Order of accounts. A missing subaccount equals 32 zero bytes, like on a real ledger.
  func compare(a : Account, b : Account) : Order.Order = switch (
    Principal.compare(a.owner, b.owner)
  ) {
    case (#equal) Blob.compare(bytes(a), bytes(b));
    case c c;
  };
  /// Order of the keys of `allowances`: (owner of the tokens, spender).
  func compare2(
    a : (Account, Account),
    b : (Account, Account),
  ) : Order.Order = switch (compare(a.0, b.0)) {
    case (#equal) compare(a.1, b.1);
    case c c;
  };
  /// Subaccount of an account, 32 zero bytes if it is missing.
  func bytes(a : Account) : Blob = switch (a.subaccount) {
    case (?s) s;
    case null "\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00\00";
  };
  /// Balance of an account, 0 if it is unknown.
  func balance(a : Account) : Nat = switch (balances.get(compare, a)) {
    case (?n) n;
    case null 0;
  };

  // ---------------------------------------------------------------- Control by the test

  /// Creates tokens.
  public func mint(to : Account, amount : Nat) : async () {
    balances.add(compare, to, balance(to) + amount);
  };
  /// Changes the fee of the ledger.
  public func setFee(n : Nat) : async () { fee := n };
  /// The next transfer is executed, but the caller gets an error.
  public func failAfterNextTransfer() : async () { failAfterTransfer := true };

  // ---------------------------------------------------------------- ICRC-1 and ICRC-2

  /// The errors that this ledger returns.
  type TransferError = {
    /// The caller expected another fee.
    #BadFee : { expected_fee : Nat };
    /// The account has less than the amount plus the fee.
    #InsufficientFunds : { balance : Nat };
    /// The same request was already executed.
    #Duplicate : { duplicate_of : Nat };
  };

  /// Duplicates are detected only if the request has a `created_at_time`, see ICRC-1.
  func requestId(created_at_time : ?Nat64, request : Text) : ?Text = switch created_at_time {
    case (?_) ?request;
    case null null;
  };

  /// Executes a transfer. `from` pays `amount` plus the fee. Returns the block index. `request`
  /// identifies the request, null if duplicates shall not be detected.
  func move(
    from : Account,
    to : Account,
    amount : Nat,
    expectedFee : ?Nat,
    request : ?Text,
  ) : {
    #Ok : Nat;
    #Err : TransferError;
  } {
    switch expectedFee {
      case (?f) if (f != fee) return #Err(#BadFee { expected_fee = fee });
      case null {};
    };
    switch request {
      case (?r) switch (requests.get(r)) {
        case (?duplicate_of) return #Err(#Duplicate { duplicate_of });
        case null {};
      };
      case null {};
    };
    let old = balance(from);
    if (old < amount + fee) return #Err(#InsufficientFunds { balance = old });
    balances.add(compare, from, old - amount - fee : Nat);
    balances.add(compare, to, balance(to) + amount);
    block += 1;
    switch request {
      case (?r) requests.add(r, block);
      case null {};
    };
    #Ok block;
  };

  /// See ICRC-1.
  public query func icrc1_fee() : async Nat { fee };

  /// See ICRC-1.
  public query func icrc1_balance_of(a : Account) : async Nat { balance(a) };

  /// Always traps. An `await` of this function commits the state before the trap.
  func fail() : async () { Runtime.trap("failure after the transfer") };

  /// See ICRC-1. There is no time window for duplicates.
  public shared ({ caller }) func icrc1_transfer(args : {
    from_subaccount : ?Blob;
    to : Account;
    amount : Nat;
    fee : ?Nat;
    memo : ?Blob;
    created_at_time : ?Nat64;
  }) : async {
    #Ok : Nat;
    #Err : TransferError;
  } {
    let result = move(
      {
        owner = caller;
        subaccount = args.from_subaccount;
      },
      args.to,
      args.amount,
      args.fee,
      requestId(args.created_at_time, debug_show (caller, args)),
    );
    if (failAfterTransfer) {
      failAfterTransfer := false;
      await fail(); // commits the transfer, then traps
    };
    result;
  };

  /// See ICRC-2. Charges no fee.
  public shared ({ caller }) func icrc2_approve(args : {
    from_subaccount : ?Blob;
    spender : Account;
    amount : Nat;
  }) : async {
    #Ok : Nat;
  } {
    allowances.add(compare2, ({
      owner = caller;
      subaccount = args.from_subaccount;
    }, args.spender), args.amount);
    #Ok 0;
  };

  /// See ICRC-2. The allowance must cover `amount` plus the fee.
  public shared ({ caller }) func icrc2_transfer_from(args : {
    spender_subaccount : ?Blob;
    from : Account;
    to : Account;
    amount : Nat;
    fee : ?Nat;
    memo : ?Blob;
    created_at_time : ?Nat64;
  }) : async {
    #Ok : Nat;
    #Err : TransferError or { #InsufficientAllowance : { allowance : Nat } };
  } {
    let key = (args.from, {
      owner = caller;
      subaccount = args.spender_subaccount;
    });
    let allowance = switch (allowances.get(compare2, key)) {
      case (?n) n;
      case null 0;
    };
    let request = requestId(args.created_at_time, debug_show (caller, args));
    let isDuplicate = switch request {
      case (?r) requests.containsKey(r);
      case null false;
    };
    if (
      not isDuplicate and allowance < args.amount + fee
    ) return #Err(#InsufficientAllowance { allowance });
    let result = move(
      args.from,
      args.to,
      args.amount,
      args.fee,
      request,
    );
    switch result {
      case (#Ok _) allowances.add(compare2, key, allowance - args.amount - fee : Nat);
      case (#Err _) {};
    };
    if (failAfterTransfer) {
      failAfterTransfer := false;
      await fail(); // commits the transfer, then traps
    };
    result;
  };
};
