// The registry of users and deposits.
import Nat "mo:core/Nat";
import Runtime "mo:core/Runtime";

import {
  Data;
  Entry;
} "../src/internal/Data";

/// Key of the largest deposit that can be consolidated.
func maxKey(data : Data.Data<Nat>, threshold : Nat, skip : Nat -> Bool) : ?Nat {
  let ?e = data.getMaxEligibleDepositExcept(threshold, skip) else return null;
  ?e.key();
};
/// Skips no key.
func none(_ : Nat) : Bool = false;

// Users are stored only while they have a lock, credit or deposit.
do {
  let data = Data.empty<Nat>();
  let e = data.entry(1);
  assert data.size() == 0;
  let null = data.get(1) else Runtime.trap("must not be stored");

  assert e.lock() and not e.lock();
  assert (data.size(), data.locks()) == (1, 1);
  assert data.entry(1).locked();
  e.setDeposit(5);
  assert e.changeCredit(3);
  assert not e.changeCredit(-4);
  assert (data.creditSum(), data.depositSum(), data.depositsCount()) == (3, 5, 1);

  assert e.unlock() and not e.unlock();
  e.setDeposit(0);
  assert (data.size(), data.locks(), data.depositSum(), data.depositsCount()) == (1, 0, 0, 0);
  assert e.changeCredit(-3);
  assert (data.size(), data.creditSum()) == (0, 0);

  // an entry can be used again after it was removed
  assert e.changeCredit(2);
  assert data.size() == 1 and data.entry(1).credit() == 2;
};

// The largest deposit above the threshold that is neither locked nor skipped comes first.
do {
  let data = Data.empty<Nat>();
  for ((k, d) in [(1, 10), (2, 30), (3, 20), (4, 30)].values()) data.entry(k).setDeposit(d);
  assert (data.depositsCount(), data.depositSum()) == (4, 90);

  // equal deposits do not replace each other
  assert maxKey(data, 0, none) == ?4;
  assert maxKey(data, 0, func(k) = k == 4) == ?2;
  assert data.entry(4).lock();
  assert maxKey(data, 0, none) == ?2;
  assert maxKey(data, 0, func(k) = k == 2) == ?3;
  assert maxKey(data, 20, func(k) = k == 2) == null; // 20 is not above the threshold
  assert maxKey(data, 19, func(k) = k == 2) == ?3;

  // a changed deposit is moved, a removed one is forgotten
  data.entry(1).setDeposit(40);
  assert maxKey(data, 0, none) == ?1;
  data.entry(1).setDeposit(0);
  assert maxKey(data, 0, none) == ?2;
  assert (data.depositsCount(), data.depositSum()) == (3, 80);
};

// usableDeposit tells how much of the deposits is above the threshold.
// The value is exact only if the flag is true.
do {
  let data = Data.empty<Nat>();
  assert data.usableDeposit() == (0, true);
  data.entry(1).setDeposit(10);
  assert data.usableDeposit() == (10, false);
  data.thresholdChanged(10); // no deposit is above the threshold
  assert data.usableDeposit() == (0, true);
  data.entry(2).setDeposit(30);
  data.thresholdChanged(10);
  assert data.usableDeposit() == (30, false);
  data.thresholdChanged(30);
  assert data.usableDeposit() == (0, true);
};
