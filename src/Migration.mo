import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Order "mo:core/Order";
import Principal "mo:core/Principal";
import List "mo:core/pure/List";

import Transfer "internal/Transfer";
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

  /// Registry of users in the development versions before 0.1.0. The fields have the same meaning
  /// as in `Data`. `lookupCount_` was not used, `size_` and `deposits_count` are the sizes of the
  /// maps.
  type DataV2 = {
    var tree : Map.Map<Principal, Value>;
    var depositsTree : Map.Map<(deposit : Nat, key : Principal), Value>;
    var handlerPool : Int;
    var lookupCount_ : Nat;
    var size_ : Nat;
    var locks_ : Nat;
    var credit_sum : Nat;
    var deposits_count : Nat;
    var deposit_sum : Nat;
    unusable_deposit : {
      var correct : Bool;
      var sum : Nat;
    };
  };

  /// The `TokenHandler` record of the development versions before 0.1.0 (commits 04fedae to
  /// 864b4c6). It does not store transfers with an unknown outcome. The fields have the same
  /// meaning as in `Types.TokenHandler`.
  public type StableDataV2 = {
    ownPrincipal : Principal;
    data : DataV2;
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

  /// The events of the development versions before 0.1.0. An application needs this type if it
  /// stores events in something mutable, for example in a `[var LogEvent]`: Motoko refuses the
  /// upgrade then, because the current `LogEvent` has more cases. Each old event is also a current
  /// one, so the application only has to copy them.
  public type LogEventV2 = {
    #newDeposit : {
      depositInc : Nat;
      creditInc : Nat;
      ledgerFee : Nat;
      surcharge : Nat;
    };
    #depositInc : Nat;
    #consolidated : {
      deducted : Nat;
      credited : Nat;
      fee : Nat;
    };
    #allowanceDrawn : {
      amount : Nat;
      credited : Nat;
      surcharge : Nat;
    };
    #withdraw : {
      to : {
        owner : Principal;
        subaccount : ?Blob;
      };
      amount : Nat;
      withdrawn : Nat;
      surcharge : Nat;
    };
    #locked : Int;
    #credited : Nat;
    #debited : Nat;
    #feeUpdated : {
      old : Nat;
      new : Nat;
      delta : Int;
    };
    #surchargeUpdated : {
      old : Nat;
      new : Nat;
    };
    #error : Text;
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

  /// The transfers of the old data whose outcome is not known. No call can be in flight during an
  /// upgrade, hence nothing else would settle them. They cannot be sent to the ledger again.
  ///
  /// - The old data contains only the sum of the locked withdrawals. It becomes one withdrawal from
  ///   the pool. If it is settled as not executed then the administrator can give the credit to its
  ///   owner with `creditUser`.
  /// - Each locked user becomes a consolidation. Either its outcome is unknown, or a notification
  ///   trapped. The old data does not contain the fee of the request. We take the ledger fee at the
  ///   time of the migration. If the fee has changed in between then the handler credit is wrong by
  ///   the difference.
  func unresolvedTransfers(old : StableDataV2) : Transfer.Transfers {
    let res = Transfer.new();
    let fee = old.ledger.fee;
    func add(kind : Types.TransferKind) {
      let (id, transfer) = res.create(kind, fee);
      res.unresolved.add(id, { transfer with createdAt = null });
    };
    let locked = old.withdrawalManager.lockedFunds;
    if (locked > 0) add(#withdrawal {
      p = null;
      to = {
        owner = old.ownPrincipal;
        subaccount = null;
      };
      creditAmount = locked;
      withdrawn = locked;
    });
    for ((p, v) in old.data.tree.entries()) if (v.lock) add(#consolidation {
      p;
      deposit = v.deposit;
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
    data = {
      var tree = old.data.tree;
      var depositsTree = old.data.depositsTree;
      var handlerPool = old.data.handlerPool;
      var locks_ = old.data.locks_;
      var credit_sum = old.data.credit_sum;
      var deposit_sum = old.data.deposit_sum;
      unusable_deposit = old.data.unusable_deposit;
    };
    depositManager = {
      var paused = old.depositManager.paused;
      var totalConsolidated = old.depositManager.totalConsolidated;
      var totalCredited = old.depositManager.totalCredited;
      var underwayFunds = old.depositManager.underwayFunds;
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
    };
    allowanceManager = {
      var totalCredited = old.allowanceManager.totalCredited;
    };
    transfers = unresolvedTransfers(old);
    var triggerOnNotifications = old.triggerOnNotifications;
    var isFrozen_ = old.isFrozen_;
  };
};
