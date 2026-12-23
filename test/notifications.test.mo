import Principal "mo:core/Principal";

import TokenHandler "../src";
import MockLedger "util/mock_ledger";
import Util "util/common";

let DEBUG = false;
let user1 = Principal.fromBlob("1");

// Basic tests
do {
  let mock_ledger = MockLedger.MockLedger(DEBUG, "");
  let (handler, ctx, journal, state) = Util.createHandler(mock_ledger, false);

  // init state
  assert handler.ledgerFee() == 0;
  assert journal.hasEvents([]);

  // update fee first time
  ignore mock_ledger.fee_.stage_unlocked(?3);
  ignore await* handler.fetchFee(ctx);
  assert handler.ledgerFee() == 3;
  assert journal.hasEvents([
    #feeUpdated({ new = 3; old = 0; delta = 0 }),
  ]);

  // update surcharge
  handler.setSurcharge(2, ctx);
  assert handler.surcharge() == 2;
  assert journal.hasEvents([
    #surchargeUpdated({ new = 2; old = 0 }),
  ]);

  // fee = ledger_fee + surcharge

  // notify with 0 balance
  ignore mock_ledger.balance_.stage_unlocked(?0);
  assert (await* handler.notify(user1, ctx)) == ?(0, 0);
  assert state() == (0, 0, 0);
  assert journal.hasEvents([]);

  // notify with balance <= fee
  ignore mock_ledger.balance_.stage_unlocked(?5);
  assert (await* handler.notify(user1, ctx)) == ?(0, 0);
  assert state() == (0, 0, 0);
  assert journal.hasEvents([]);

  // notify with balance > fee
  ignore mock_ledger.balance_.stage_unlocked(?6);
  assert (await* handler.notify(user1, ctx)) == ?(6, 1);
  assert state() == (6, 0, 1);
  assert journal.hasEvents([
    #newDeposit { creditInc = 1; depositInc = 6; ledgerFee = 3; surcharge = 2 },
  ]);

  assert not handler.isFrozen();
};

// Race condition tests
do {
  let mock_ledger = MockLedger.MockLedger(DEBUG, "");
  let (handler, ctx, journal, state) = Util.createHandler(mock_ledger, false);

  // update fee first time
  ignore mock_ledger.fee_.stage_unlocked(?5);
  ignore await* handler.fetchFee(ctx);
  assert handler.ledgerFee() == 5;
  assert journal.hasEvents([
    #feeUpdated({ new = 5; old = 0; delta = 0 }),
  ]);

  // notify with balance > fee
  ignore mock_ledger.balance_.stage_unlocked(?6);
  assert (await* handler.notify(user1, ctx)) == ?(6, 1);
  assert state() == (6, 0, 1);
  assert journal.hasEvents([
    #newDeposit { creditInc = 1; depositInc = 6; ledgerFee = 5; surcharge = 0 },
  ]);

  // increase fee while item still in queue (trigger did not run yet)
  ignore mock_ledger.fee_.stage_unlocked(?6);
  ignore await* handler.fetchFee(ctx);
  assert state() == (6, 0, 1); // recalculation after fee update
  assert journal.hasEvents([
    #feeUpdated({ new = 6; old = 5; delta = 1 }),
  ]);

  // increase deposit again
  ignore mock_ledger.balance_.stage_unlocked(?7);
  assert (await* handler.notify(user1, ctx)) == ?(1, 1);
  assert state() == (7, 0, 1);
  assert journal.hasEvents([
    #depositInc(1),
  ]);

  // increase fee while notify is underway (and item still in queue)
  // scenario 1: old_fee < previous = latest <= new_fee
  // this means no new deposit has happened (latest = previous)
  ignore mock_ledger.balance_.stage_unlocked(?7);
  ignore mock_ledger.fee_.stage_unlocked(?10); // fee 6 -> 10
  let f1 = async { await* handler.notify(user1, ctx) };
  assert state() == (7, 0, 1); // state from before
  ignore await* handler.fetchFee(ctx);
  assert journal.hasEvents([
    #feeUpdated({ new = 10; old = 6; delta = 4 }),
  ]);
  assert state() == (7, 0, 1); // state not changed
  assert (await f1) == ?(0, 0); // deposit <= new_fee
  assert journal.hasEvents([]);

  // increase deposit again
  ignore mock_ledger.balance_.stage_unlocked(?15);
  assert (await* handler.notify(user1, ctx)) == ?(8, 8);
  assert state() == (15, 0, 1);
  assert journal.hasEvents([
    #depositInc(8),
  ]);

  // increase fee while notify is underway (and item still in queue)
  // scenario 2: old_fee < previous <= new_fee < latest
  ignore mock_ledger.balance_.stage_unlocked(?20);
  ignore mock_ledger.fee_.stage_unlocked(?15); // fee 10 -> 15
  let f2 = async { await* handler.notify(user1, ctx) }; // would return ?(5, _) at old fee
  assert state() == (15, 0, 1); // state from before
  ignore await* handler.fetchFee(ctx);
  assert journal.hasEvents([
    #feeUpdated({ new = 15; old = 10; delta = 5 }),
  ]);
  assert state() == (15, 0, 1); // state not changed
  assert (await f2) == ?(5, 5); // credit = latest - old balance
  assert state() == (20, 0, 1); // state should have changed
  assert journal.hasEvents([
    #depositInc(5),
  ]);

  // decrease fee while notify is underway (and item still in queue)
  // new_fee < old_fee < previous == latest
  let i = mock_ledger.balance_.stage(?20);
  ignore mock_ledger.fee_.stage_unlocked(?10); // fee 15 -> 10
  let f3 = async { await* handler.notify(user1, ctx) };
  assert state() == (20, 0, 1); // state from before
  ignore await* handler.fetchFee(ctx);
  assert journal.hasEvents([
    #feeUpdated({ new = 10; old = 15; delta = -5 }),
  ]);
  assert state() == (20, 0, 1); // state unchanged
  mock_ledger.balance_.release(i); // let notify return
  assert (await f3) == ?(0, 0);
  assert handler.userCredit(user1) == 15; // credit unchanged
  assert state() == (20, 0, 1); // state unchanged

  // call multiple notify() simultaneously
  // only the first should return state, the rest should not be executed
  let j = mock_ledger.balance_.stage(?20);
  let fut1 = async { await* handler.notify(user1, ctx) };
  let fut2 = async { await* handler.notify(user1, ctx) };
  let fut3 = async { await* handler.notify(user1, ctx) };
  assert (await fut2) == null; // should return null
  assert (await fut3) == null; // should return null
  mock_ledger.balance_.release(j); // let notify return
  assert (await fut1) == ?(0, 0); // first notify() should return state
  assert handler.userCredit(user1) == 15; // credit unchanged
  assert state() == (20, 0, 1); // state unchanged because deposit has not changed
  assert journal.hasEvents([]);

  assert not handler.isFrozen();
};

// Test credit inc from notify
do {
  let mock_ledger = MockLedger.MockLedger(DEBUG, "");
  let (handler, ctx, journal, state) = Util.createHandler(mock_ledger, false);

  // update fee first time
  ignore mock_ledger.fee_.stage_unlocked(?5);
  ignore await* handler.fetchFee(ctx);
  assert handler.ledgerFee() == 5;
  assert journal.hasEvents([
    #feeUpdated({ new = 5; old = 0; delta = 0 }),
  ]);

  // notify 1
  ignore mock_ledger.balance_.stage_unlocked(?7);
  assert (await* handler.notify(user1, ctx)) == ?(7, 2);
  assert handler.userCredit(user1) == 2;
  assert state() == (7, 0, 1);
  assert journal.hasEvents([
    #newDeposit { creditInc = 2; depositInc = 7; ledgerFee = 5; surcharge = 0 },
  ]);

  // notify 2
  ignore mock_ledger.balance_.stage_unlocked(?17);
  assert (await* handler.notify(user1, ctx)) == ?(10, 10);
  assert handler.userCredit(user1) == 12;
  assert state() == (17, 0, 1);
  assert journal.hasEvents([
    #depositInc(10),
  ]);

  assert not handler.isFrozen();
};

// Test notifications pause
do {
  let mock_ledger = MockLedger.MockLedger(DEBUG, "");
  let (handler, ctx, journal, state) = Util.createHandler(mock_ledger, false);

  // notify with 0 balance
  ignore mock_ledger.balance_.stage_unlocked(?0);
  assert (await* handler.notify(user1, ctx)) == ?(0, 0);

  // initial state
  assert handler.notificationsOnPause() == false;

  // pause notifications
  handler.pauseNotifications();
  assert handler.notificationsOnPause() == true;

  // notify with 0 balance
  ignore mock_ledger.balance_.stage_unlocked(?0);
  assert (await* handler.notify(user1, ctx)) == null;

  // unpause notifications
  handler.unpauseNotifications();
  assert handler.notificationsOnPause() == false;

  // notify with 0 balance
  ignore mock_ledger.balance_.stage_unlocked(?0);
  assert (await* handler.notify(user1, ctx)) == ?(0, 0);

  assert not handler.isFrozen();
};

// Deposit balance decreases between two notifications.
// This must not happen, the handler freezes. The user must not remain locked.
do {
  let mock_ledger = MockLedger.MockLedger(DEBUG, "decreased deposit");
  let (handler, ctx, journal, state) = Util.createHandler(mock_ledger, false);

  ignore mock_ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1, ctx)) == ?(20, 20);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 20;
      depositInc = 20;
      ledgerFee = 0;
      surcharge = 0;
    },
  ]);

  ignore mock_ledger.balance_.stage_unlocked(?10);
  assert (await* handler.notify(user1, ctx)) == null;
  assert handler.isFrozen();
  assert journal.hasEvents([
    #error("latestDeposit < prevDeposit on notify"),
  ]);
  assert state() == (20, 0, 1); // tracked deposit unchanged
  assert handler.userCredit(user1) == 20;
  assert handler.state().users.locked == 0;
};

// Tracked deposit
do {
  let mock_ledger = MockLedger.MockLedger(DEBUG, "tracked deposit");
  let (handler, ctx, journal, _) = Util.createHandler(mock_ledger, false);

  // unknown user
  assert handler.trackedDeposit(user1) == ?0;

  // not available while a notification is underway
  let i = mock_ledger.balance_.stage(?20);
  let f = async { await* handler.notify(user1, ctx) };
  await* mock_ledger.balance_.wait(i, #called);
  assert handler.trackedDeposit(user1) == null;
  mock_ledger.balance_.release(i);
  assert (await f) == ?(20, 20);
  assert handler.trackedDeposit(user1) == ?20;
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 20;
      depositInc = 20;
      ledgerFee = 0;
      surcharge = 0;
    },
  ]);

  // not available while a consolidation is underway
  let j = mock_ledger.transfer_.stage(?#Ok 42);
  let g = async { await* handler.trigger(1, ctx) };
  await* mock_ledger.transfer_.wait(j, #called);
  assert handler.trackedDeposit(user1) == null;
  mock_ledger.transfer_.release(j);
  await g;
  assert handler.trackedDeposit(user1) == ?0;
  assert journal.hasEvents([
    #consolidated({ credited = 20; deducted = 20; fee = 0 }),
  ]);

  assert not handler.isFrozen();
};
