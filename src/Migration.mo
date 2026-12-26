import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Order "mo:core/Order";
import Principal "mo:core/Principal";
import Set "mo:core/Set";
import List "mo:core/pure/List";

import { Data } "internal/Data";
import Types "internal/types";

/// Migration of older stable data to the current `TokenHandler` record.
///
/// - `migrateStableDataV1`: the data that token-handler <= 0.0.4 produces with `share()`
/// - `migrateStableDataV2`: the record of development versions before 0.1.0
module {
  /// Red-black tree of the package `base`, as version 0.0.4 stored it.
  type Tree<K, V> = {
    /// Color, left subtree, key with value, right subtree. The value is null if the key was
    /// deleted.
    #node : ({
      #R;
      #B;
    }, Tree<K, V>, (K, ?V), Tree<K, V>);
    /// Empty tree.
    #leaf;
  };

  /// Content of one user. It is the same as in the current version, see `Data`.
  type Value = {
    /// See `Data`.
    var lock : Bool;
    /// See `Data`.
    var credit : Nat;
    /// See `Data`.
    var deposit : Nat;
  };

  /// Equals `TokenHandler.StableData` in version 0.0.4.
  /// The fields have the same meaning as the fields with these names in `Types.TokenHandler`.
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
      unusable_deposit : {
        correct : Bool;
        sum : Nat;
      };
    };
    depositManager : {
      totalConsolidated : Nat;
      paused : Bool;
      totalCredited : Nat;
      underwayFunds : Nat;
    };
    creditManager : { pool : Nat };
    feeManager : {
      surcharge : Nat;
      outstandingFees : Nat;
    };
    ledger : { fee : Nat };
    withdrawalManager : {
      totalWithdrawn : Nat;
      lockedFunds : Nat;
    };
    allowanceManager : { totalCredited : Nat };
  };

  /// The `TokenHandler` record of the development versions before 0.1.0 (commits 04fedae to
  /// 864b4c6). It does not store transfers with an unknown outcome. The fields have the same
  /// meaning as in `Types.TokenHandler`.
  public type StableDataV2 = {
    ownPrincipal : Principal;
    data : Data.Data<Principal>;
    depositManager : {
      var paused : Bool;
      var totalConsolidated : Nat;
      var totalCredited : Nat;
      var underwayFunds : Nat;
    };
    creditManager : { var pool : Nat };
    feeManager : {
      var surcharge : Nat;
      var outstandingFees : Nat;
    };
    ledger : {
      var fee : Nat;
      var feeLock : Bool;
    };
    withdrawalManager : {
      var totalWithdrawn : Nat;
      var lockedFunds : Nat;
    };
    allowanceManager : { var totalCredited : Nat };
    var triggerOnNotifications : Bool;
    var isFrozen_ : Bool;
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
          switch v {
            case (?x) map.add(compare, k, x);
            case null {};
          };
          stack := ?(left, ?(right, stack));
        };
      };
    };
    map;
  };

  /// The users that are locked in the old data. No call can be in flight during an upgrade, hence
  /// nothing else would unlock them. Either the outcome of a consolidation is unknown, or a
  /// notification trapped.
  func unresolvedConsolidations(tree : Map.Map<Principal, Value>) : Set.Set<Principal> {
    let res = Set.empty<Principal>();
    for ((p, v) in tree.entries()) if (v.lock) res.add(p);
    res;
  };

  /// The old data contains only the sum of the locked withdrawals. It becomes one withdrawal from
  /// the pool with id 0. If it is settled as not executed then the administrator can give the
  /// credit to its owner with `creditUser`.
  func unresolvedWithdrawals(
    locked : Nat,
    ownPrincipal : Principal,
  ) : Map.Map<Nat, Types.Withdrawal> {
    let res = Map.empty<Nat, Types.Withdrawal>();
    if (locked > 0) res.add(0, {
      p = null;
      to = {
        owner = ownPrincipal;
        subaccount = null;
      };
      creditAmount = locked;
      withdrawn = locked;
    });
    res;
  };

  /// Converts the stable data of version 0.0.4 into a handler. Does not change `old`, but shares
  /// its values: do not use `old` afterwards. The values are shared between the two trees of the
  /// old data (mutable records). This sharing is preserved. `isFrozen` was never part of the old
  /// stable data: like an upgrade with <= 0.0.4, the migration unfreezes the handler.
  public func migrateStableDataV1(
    old : StableDataV1,
    options : {
      ownPrincipal : Principal;
      triggerOnNotifications : Bool;
    },
  ) : Types.TokenHandler = migrateStableDataV2({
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
    };
    creditManager = { var pool = old.creditManager.pool };
    feeManager = {
      var surcharge = old.feeManager.surcharge;
      var outstandingFees = old.feeManager.outstandingFees;
    };
    ledger = {
      var fee = old.ledger.fee;
      var feeLock = false;
    };
    withdrawalManager = {
      var totalWithdrawn = old.withdrawalManager.totalWithdrawn;
      var lockedFunds = old.withdrawalManager.lockedFunds;
    };
    allowanceManager = {
      var totalCredited = old.allowanceManager.totalCredited;
    };
    var triggerOnNotifications = options.triggerOnNotifications;
    var isFrozen_ = false;
  });

  /// Converts the record of a development version before 0.1.0 into the current one. It can be
  /// called in a `with migration` expression. The registry of users is taken over without a copy:
  /// do not use `old` afterwards. A frozen handler stays frozen.
  public func migrateStableDataV2(old : StableDataV2) : Types.TokenHandler = {
    ownPrincipal = old.ownPrincipal;
    data = old.data;
    depositManager = {
      var paused = old.depositManager.paused;
      var totalConsolidated = old.depositManager.totalConsolidated;
      var totalCredited = old.depositManager.totalCredited;
      var underwayFunds = old.depositManager.underwayFunds;
      unresolved = unresolvedConsolidations(old.data.tree);
    };
    creditManager = old.creditManager;
    feeManager = old.feeManager;
    ledger = {
      var fee = old.ledger.fee;
      var feeLock = false;
    };
    withdrawalManager = {
      var totalWithdrawn = old.withdrawalManager.totalWithdrawn;
      var lockedFunds = old.withdrawalManager.lockedFunds;
      var nextId = 1;
      unresolved = unresolvedWithdrawals(old.withdrawalManager.lockedFunds, old.ownPrincipal);
    };
    allowanceManager = {
      var totalCredited = old.allowanceManager.totalCredited;
      var nextId = 0;
      unresolved = Map.empty<Nat, Types.AllowanceDeposit>();
    };
    var triggerOnNotifications = old.triggerOnNotifications;
    var isFrozen_ = old.isFrozen_;
  };
};
