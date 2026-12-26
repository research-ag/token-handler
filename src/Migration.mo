import List "mo:core/pure/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Order "mo:core/Order";
import Principal "mo:core/Principal";
import Set "mo:core/Set";

import Types "types";

/// Migration of the state that token-handler <= 0.0.4 produces with `share()` to the current `TokenHandler` record.
module {

  type Tree<K, V> = {
    #node : ({ #R; #B }, Tree<K, V>, (K, ?V), Tree<K, V>);
    #leaf;
  };

  type Value = {
    var lock : Bool;
    var credit : Nat;
    var deposit : Nat;
  };

  /// Equals `TokenHandler.StableData` in version 0.0.4.
  public type StableDataV1 = {
    data : {
      tree : Tree<Principal, Value>;
      depositsTree : Tree<(deposit : Nat, key : Principal), Value>;
      handlerPool : Int;
      lookupCount : Nat;
      size : Nat;
      locks : Nat;
      credit_sum : Nat;
      deposits_count : Nat;
      deposit_sum : Nat;
      unusable_deposit : { correct : Bool; sum : Nat };
    };
    depositManager : {
      totalConsolidated : Nat;
      paused : Bool;
      totalCredited : Nat;
      underwayFunds : Nat;
    };
    creditManager : { pool : Nat };
    feeManager : { surcharge : Nat; outstandingFees : Nat };
    ledger : { fee : Nat };
    withdrawalManager : { totalWithdrawn : Nat; lockedFunds : Nat };
    allowanceManager : { totalCredited : Nat };
  };

  /// Copies an old red-black tree into a `Map`. Uses its own stack instead of recursion.
  func toMap<K, V>(tree : Tree<K, V>, compare : (K, K) -> Order.Order) : Map.Map<K, V> {
    let map = Map.empty<K, V>();
    var stack : List.List<Tree<K, V>> = ?(tree, null);
    label l loop {
      let ?(t, rest) = stack else break l;
      stack := rest;
      switch t {
        case (#leaf) {};
        case (#node(_, left, (k, v), right)) {
          // deleted entries stay in the tree with value `null`
          switch v { case (?x) map.add(compare, k, x); case null {} };
          stack := ?(left, ?(right, stack));
        };
      };
    };
    map;
  };

  /// The users that are locked in the old data. No call can be in flight during an upgrade, hence nothing else would
  /// unlock them. Either the outcome of a consolidation is unknown, or a notification trapped.
  func unresolvedConsolidations(old : StableDataV1) : Set.Set<Principal> {
    let res = Set.empty<Principal>();
    for ((p, v) in toMap<Principal, Value>(old.data.tree, Principal.compare).entries()) {
      if (v.lock) res.add(p);
    };
    res;
  };

  /// The old data contains only the sum of the locked withdrawals. It becomes one withdrawal from the pool with id 0.
  /// If it is settled as not executed then the administrator can give the credit to its owner with `creditUser`.
  func unresolvedWithdrawals(old : StableDataV1, ownPrincipal : Principal) : Map.Map<Nat, Types.Withdrawal> {
    let res = Map.empty<Nat, Types.Withdrawal>();
    let locked = old.withdrawalManager.lockedFunds;
    if (locked > 0) res.add(0, { p = null; to = { owner = ownPrincipal; subaccount = null }; creditAmount = locked; withdrawn = locked });
    res;
  };

  /// Converts the stable data of version 0.0.4 into a handler. Does not change `old`, but shares its values:
  /// do not use `old` afterwards.
  /// The values are shared between the two trees of the old data (mutable records). This sharing is preserved.
  /// `isFrozen` was never part of the old stable data: like an upgrade with <= 0.0.4, the migration unfreezes the handler.
  public func migrateStableDataV1(
    old : StableDataV1,
    options : { ownPrincipal : Principal; triggerOnNotifications : Bool },
  ) : Types.TokenHandler = {
    ownPrincipal = options.ownPrincipal;
    data = {
      var tree = toMap<Principal, Value>(old.data.tree, Principal.compare);
      var depositsTree = toMap<(deposit : Nat, key : Principal), Value>(
        old.data.depositsTree,
        func((d1, k1), (d2, k2)) = switch (Nat.compare(d1, d2)) {
          case (#equal) Principal.compare(k1, k2);
          case c c;
        },
      );
      var handlerPool = old.data.handlerPool;
      var lookupCount_ = old.data.lookupCount;
      var size_ = old.data.size;
      var locks_ = old.data.locks;
      var credit_sum = old.data.credit_sum;
      var deposits_count = old.data.deposits_count;
      var deposit_sum = old.data.deposit_sum;
      unusable_deposit = {
        var correct = old.data.unusable_deposit.correct;
        var sum = old.data.unusable_deposit.sum;
      };
    };
    depositManager = {
      var paused = old.depositManager.paused;
      var totalConsolidated = old.depositManager.totalConsolidated;
      var totalCredited = old.depositManager.totalCredited;
      var underwayFunds = old.depositManager.underwayFunds;
      unresolved = unresolvedConsolidations(old);
    };
    creditManager = { var pool = old.creditManager.pool };
    feeManager = {
      var surcharge = old.feeManager.surcharge;
      var outstandingFees = old.feeManager.outstandingFees;
    };
    ledger = { var fee = old.ledger.fee; var feeLock = false };
    withdrawalManager = {
      var totalWithdrawn = old.withdrawalManager.totalWithdrawn;
      var lockedFunds = old.withdrawalManager.lockedFunds;
      var nextId = 1;
      unresolved = unresolvedWithdrawals(old, options.ownPrincipal);
    };
    allowanceManager = {
      var totalCredited = old.allowanceManager.totalCredited;
    };
    var triggerOnNotifications = options.triggerOnNotifications;
    var isFrozen_ = false;
  };
};
