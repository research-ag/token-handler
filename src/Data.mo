import Int "mo:core/Int";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Order "mo:core/Order";

/// The registry of users: the lock, credit and deposit of each key, and their sums.
/// It is generic in the type of the key. TokenHandler uses `Principal`.
module {
  /// The content of one key. `tree` and `depositsTree` share the same value.
  type Value = {
    /// True while a notification or consolidation is underway, or while the outcome of a consolidation is unknown.
    var lock : Bool;
    /// The credit, i.e. what the service owes to the user.
    var credit : Nat;
    /// The tracked deposit, 0 if there is none.
    var deposit : Nat;
  };

  /// Order of `depositsTree`: by amount, keys with the same amount by key.
  func depositsCompare<K>(compare : (K, K) -> Order.Order) : ((Nat, K), (Nat, K)) -> Order.Order = func((d1, k1), (d2, k2)) {
    let c = Nat.compare(d1, d2);
    if (c != #equal) return c;
    compare(k1, k2);
  };

  /// Access to the lock, credit and deposit of one key.
  ///
  /// Do not keep an `Entry` across an `await` unless it is locked. A key without content is removed from the
  /// registry. An `Entry` from before the removal then points to a value that is not in the registry any more, and
  /// changes to its credit are missing there although the sums change. A lock is content, hence a locked entry stays valid.
  public module Entry {
    /// Handle for one key. It is only valid for a short time, see the module `Entry`.
    public type Entry<K> = {
      /// True if the registry contains `value`.
      var inside : Bool;
      /// The key.
      key_ : K;
      /// The content of the key.
      value : Value;
      /// The registry that the entry belongs to.
      state : Data.Data<K>;
    };

    /// Adds the entry to the registry when it gets its first content, and removes it when it has none left.
    /// Must be called after each change of an entry.
    func cleanOrAdd<K>(self : Entry<K>, compare : (K, K) -> Order.Order) {
      // `inside` tells whether the registry contains `value`. An entry for an unknown key starts outside.
      let empty = self.value.lock == false and self.value.credit == 0 and self.value.deposit == 0;
      if (self.inside and empty) {
        self.state.lookupCount_ += 1;
        self.state.size_ -= 1;
        self.inside := false;
        self.state.tree.remove(compare, self.key_);
      } else if (not self.inside and not empty) {
        self.state.lookupCount_ += 1;
        self.state.size_ += 1;
        self.inside := true;
        self.state.tree.add(compare, self.key_, self.value);
      };
    };

    /// Returns the key of the entry.
    public func key<K>(self : Entry<K>) : K = self.key_;

    /// Returns true if the entry is locked, i.e. a notification or consolidation is underway for the key.
    public func locked<K>(self : Entry<K>) : Bool = self.value.lock;

    /// Returns false if the entry is already locked.
    public func lock<K>(self : Entry<K>, compare : (implicit : (K, K) -> Order.Order)) : Bool {
      if (self.value.lock) return false;
      self.value.lock := true;
      self.state.locks_ += 1;
      cleanOrAdd(self, compare);
      true;
    };

    /// Returns false if the entry is not locked.
    public func unlock<K>(self : Entry<K>, compare : (implicit : (K, K) -> Order.Order)) : Bool {
      if (not self.value.lock) return false;
      self.value.lock := false;
      self.state.locks_ -= 1;
      cleanOrAdd(self, compare);
      true;
    };

    /// Returns the credit of the key.
    public func credit<K>(self : Entry<K>) : Nat = self.value.credit;

    /// Returns false and changes nothing if the credit would become negative.
    public func changeCredit<K>(self : Entry<K>, compare : (implicit : (K, K) -> Order.Order), add : Int) : Bool {
      let sum = self.value.credit + add;
      if (sum < 0) return false;
      self.value.credit := Int.abs(sum); // `sum` is not negative, `abs` only converts it to `Nat`
      self.state.credit_sum := Int.abs(self.state.credit_sum + add);
      cleanOrAdd(self, compare);
      true;
    };

    /// Returns the tracked deposit: the last known balance of the deposit account that is not consolidated yet.
    public func deposit<K>(self : Entry<K>) : Nat = self.value.deposit;

    /// Sets the tracked deposit. Keeps the sums and the sorted tree in line with it.
    public func setDeposit<K>(self : Entry<K>, compare : (implicit : (K, K) -> Order.Order), deposit : Nat) {
      // The amount is part of the key in `depositsTree`, hence the old node must be removed before the value changes.
      if (self.value.deposit != 0) {
        self.state.depositsTree.remove(depositsCompare(compare), (self.value.deposit, self.key_));
        self.state.deposits_count -= 1;
      };
      self.state.deposit_sum -= self.value.deposit;

      self.value.deposit := deposit;

      self.state.deposit_sum += self.value.deposit;
      if (self.value.deposit != 0) {
        self.state.deposits_count += 1;
        self.state.depositsTree.add(depositsCompare(compare), (self.value.deposit, self.key_), self.value);
      };

      self.state.unusable_deposit.correct := false;

      cleanOrAdd(self, compare);
    };
  };

  /// Registry of all keys with a credit, a deposit or a lock.
  /// `depositsTree` contains the keys with a deposit, sorted by amount.
  public module Data {
    /// The stable state of a registry. Change it only with the functions of `Entry` and `Data`, they keep the sums correct.
    public type Data<K> = {
      /// The content of each key.
      var tree : Map.Map<K, Value>;
      /// The keys with a deposit, sorted by amount. The values are the same objects as in `tree`.
      var depositsTree : Map.Map<(deposit : Nat, key : K), Value>;
      /// The handler credit: surcharges minus corrections of fees. It can be negative.
      var handlerPool : Int;
      /// Number of tree accesses, see `lookupCount`.
      var lookupCount_ : Nat;
      /// Number of keys in `tree`.
      var size_ : Nat;
      /// Number of locked keys.
      var locks_ : Nat;
      /// Sum of all credits.
      var credit_sum : Nat;
      /// Number of keys in `depositsTree`.
      var deposits_count : Nat;
      /// Sum of all deposits.
      var deposit_sum : Nat;
      /// Deposits that are too small to consolidate, see `updateUnusableDeposit`.
      unusable_deposit : {
        /// False if `sum` can be outdated.
        var correct : Bool;
        /// Sum of these deposits when it was last known.
        var sum : Nat;
      };
    };

    /// Creates an empty registry.
    public func empty<K>() : Data<K> = {
      var tree = Map.empty<K, Value>();
      var depositsTree = Map.empty<(deposit : Nat, key : K), Value>();
      var handlerPool = 0;
      var lookupCount_ = 0;
      var size_ = 0;
      var locks_ = 0;
      var credit_sum = 0;
      var deposits_count = 0;
      var deposit_sum = 0;
      unusable_deposit = {
        var correct = true;
        var sum = 0;
      };
    };

    /// Returns the handler credit. It can be negative.
    public func handlerPoolBalance<K>(self : Data<K>) : Int = self.handlerPool;

    /// Adds `amount` to the handler credit. `amount` can be negative.
    public func changeHandlerPool<K>(self : Data<K>, amount : Int) {
      self.handlerPool += amount;
    };

    /// Returns the entry for `key` when it is present in the registry, `null` otherwise.
    public func get<K>(self : Data<K>, compare : (implicit : (K, K) -> Order.Order), key : K) : ?Entry.Entry<K> {
      self.lookupCount_ += 1;
      let value = self.tree.get(compare, key);
      switch (value) {
        case (?v) ?{ var inside = true; key_ = key; value = v; state = self };
        case null null;
      };
    };

    /// Returns the entry for `key`. If it is not present then the entry is detached,
    /// it is added to the registry once it is locked or has a credit or deposit.
    public func entry<K>(self : Data<K>, compare : (implicit : (K, K) -> Order.Order), key : K) : Entry.Entry<K> {
      self.lookupCount_ += 1;
      let value = self.tree.get(compare, key);
      switch (value) {
        case (?v) ({ var inside = true; key_ = key; value = v; state = self });
        case null ({
          var inside = false;
          key_ = key;
          value = { var lock = false; var credit = 0; var deposit = 0 };
          state = self;
        });
      };
    };

    /// Returns how often the tree was accessed. Only for statistics.
    public func lookupCount<K>(self : Data<K>) : Nat = self.lookupCount_;

    /// Returns the number of keys in the registry.
    public func size<K>(self : Data<K>) : Nat = self.size_;

    /// Returns the number of locked keys.
    public func locks<K>(self : Data<K>) : Nat = self.locks_;

    /// Returns the sum of the credits of all keys. It does not include the handler credit.
    public func creditSum<K>(self : Data<K>) : Nat = self.credit_sum;

    /// Returns the number of keys with a deposit.
    public func depositsCount<K>(self : Data<K>) : Nat = self.deposits_count;

    /// Returns the sum of all tracked deposits.
    public func depositSum<K>(self : Data<K>) : Nat = self.deposit_sum;

    /// Returns the largest deposit, or 0 if there is none. Includes locked keys.
    func maxDeposit<K>(self : Data<K>) : Nat {
      let ?((deposit, _), _) = self.depositsTree.reverseEntries().next() else return 0;
      deposit;
    };

    /// Returns true if no deposit is above `threshold`. Then all deposits are unusable and their sum is known.
    /// Otherwise the sum is marked as outdated. Calculating it would need a pass over the small deposits.
    func updateUnusableDeposit<K>(self : Data<K>, threshold : Nat) : Bool {
      let correct = maxDeposit(self) <= threshold;
      if (correct) self.unusable_deposit.sum := self.deposit_sum;
      self.unusable_deposit.correct := correct;
      return correct;
    };

    /// Returns the largest unlocked deposit above `threshold`.
    public func getMaxEligibleDeposit<K>(self : Data<K>, threshold : Nat) : ?Entry.Entry<K> = getMaxEligibleDepositExcept(self, threshold, func(_) = false);

    /// Returns the largest unlocked deposit above `threshold` whose key is not skipped.
    public func getMaxEligibleDepositExcept<K>(self : Data<K>, threshold : Nat, skip : K -> Bool) : ?Entry.Entry<K> {
      if (updateUnusableDeposit(self, threshold)) return null;
      // From the largest deposit down. Stops at the first one that is too small.
      for (((deposit, key), value) in self.depositsTree.reverseEntries()) {
        if (deposit <= threshold) return null;
        if (not value.lock and not skip(key)) return ?{
          var inside = true;
          key_ = key;
          value;
          state = self;
        };
      };
      return null;
    };

    /// Must be called when the ledger fee changes, because it decides which deposits are usable.
    public func thresholdChanged<K>(self : Data<K>, newThreshold : Nat) = ignore updateUnusableDeposit(self, newThreshold);

    /// Returns the sum of the deposits that are large enough to consolidate.
    /// `correct` is false if the value can be outdated.
    public func usableDeposit<K>(self : Data<K>) : (deposit : Int, correct : Bool) = (
      self.deposit_sum : Int - self.unusable_deposit.sum : Int,
      self.unusable_deposit.correct,
    );
  };
};
