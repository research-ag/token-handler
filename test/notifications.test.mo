// Detection of deposits: notify, pauseNotifications, trackedDeposit.
import Principal "mo:core/Principal";

import TokenHandler "../src";
import Util "util/common";

/// A user.
let user1 = Principal.fromBlob("1");

// Deposits below, equal to and above the fee.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "basic";
    fee = 3;
    surcharge = 2;
  });

  // fee = ledger_fee + surcharge

  // notify with 0 balance
  ignore ledger.balance_.stage_unlocked(?0);
  assert (await* handler.notify(user1, ctx)) == ?(0, 0);
  assert ledger.lastBalanceOf() == ?{
    owner = Util.own();
    subaccount = ?TokenHandler.toSubaccount(user1);
  };
  assert state() == (0, 0, 0);
  assert journal.hasEvents([]);

  // The ledger rejects the balance query. The user does not stay locked.
  ignore ledger.balance_.stage_unlocked(null);
  assert (await* handler.notify(user1, ctx)) == null;
  assert handler.trackedDeposit(user1) == ?0;
  assert handler.state().users.locked == 0;

  // notify with balance <= fee
  ignore ledger.balance_.stage_unlocked(?5);
  assert (await* handler.notify(user1, ctx)) == ?(0, 0);
  assert state() == (0, 0, 0);
  assert journal.hasEvents([]);

  // notify with balance > fee
  ignore ledger.balance_.stage_unlocked(?6);
  assert (await* handler.notify(user1, ctx)) == ?(6, 1);
  assert state() == (6, 0, 1);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 1;
      depositInc = 6;
      ledgerFee = 3;
      surcharge = 2;
    },
  ]);

  done();
};

// The ledger fee changes between or during notifications.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "fee changes during notify";
    fee = 5;
  });

  // notify with balance > fee
  ignore ledger.balance_.stage_unlocked(?6);
  assert (await* handler.notify(user1, ctx)) == ?(6, 1);
  assert state() == (6, 0, 1);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 1;
      depositInc = 6;
      ledgerFee = 5;
      surcharge = 0;
    },
  ]);

  // increase fee while item still in queue (trigger did not run yet)
  ignore ledger.fee_.stage_unlocked(?6);
  ignore await* handler.fetchFee(ctx);
  assert state() == (6, 0, 1); // recalculation after fee update
  assert journal.hasEvents([
    #feeUpdated({
      new = 6;
      old = 5;
      delta = 1;
    }),
  ]);

  // increase deposit again
  ignore ledger.balance_.stage_unlocked(?7);
  assert (await* handler.notify(user1, ctx)) == ?(1, 1);
  assert state() == (7, 0, 1);
  assert journal.hasEvents([
    #depositInc(1),
  ]);

  // increase fee while notify is underway (and item still in queue)
  // scenario 1: old_fee < previous = latest <= new_fee
  // this means no new deposit has happened (latest = previous)
  ignore ledger.balance_.stage_unlocked(?7);
  ignore ledger.fee_.stage_unlocked(?10); // fee 6 -> 10
  let f1 = async { await* handler.notify(user1, ctx) };
  assert state() == (7, 0, 1); // state from before
  ignore await* handler.fetchFee(ctx);
  assert journal.hasEvents([
    #feeUpdated({
      new = 10;
      old = 6;
      delta = 4;
    }),
  ]);
  assert state() == (7, 0, 1); // state not changed
  assert (await f1) == ?(0, 0); // deposit <= new_fee
  assert journal.hasEvents([]);

  // increase deposit again
  ignore ledger.balance_.stage_unlocked(?15);
  assert (await* handler.notify(user1, ctx)) == ?(8, 8);
  assert state() == (15, 0, 1);
  assert journal.hasEvents([
    #depositInc(8),
  ]);

  // increase fee while notify is underway (and item still in queue)
  // scenario 2: old_fee < previous <= new_fee < latest
  ignore ledger.balance_.stage_unlocked(?20);
  ignore ledger.fee_.stage_unlocked(?15); // fee 10 -> 15
  let f2 = async { await* handler.notify(user1, ctx) }; // would return ?(5, _) at old fee
  assert state() == (15, 0, 1); // state from before
  ignore await* handler.fetchFee(ctx);
  assert journal.hasEvents([
    #feeUpdated({
      new = 15;
      old = 10;
      delta = 5;
    }),
  ]);
  assert state() == (15, 0, 1); // state not changed
  assert (await f2) == ?(5, 5); // credit = latest - old balance
  assert state() == (20, 0, 1); // state should have changed
  assert journal.hasEvents([
    #depositInc(5),
  ]);

  // decrease fee while notify is underway (and item still in queue)
  // new_fee < old_fee < previous == latest
  let i = ledger.balance_.stage(?20);
  ignore ledger.fee_.stage_unlocked(?10); // fee 15 -> 10
  let f3 = async { await* handler.notify(user1, ctx) };
  assert state() == (20, 0, 1); // state from before
  ignore await* handler.fetchFee(ctx);
  assert journal.hasEvents([
    #feeUpdated({
      new = 10;
      old = 15;
      delta = -5;
    }),
  ]);
  assert state() == (20, 0, 1); // state unchanged
  ledger.balance_.release(i); // let notify return
  assert (await f3) == ?(0, 0);
  assert handler.userCredit(user1) == 15; // credit unchanged
  assert state() == (20, 0, 1); // state unchanged

  // call multiple notify() simultaneously
  // only the first should return state, the rest should not be executed
  let j = ledger.balance_.stage(?20);
  let fut1 = async { await* handler.notify(user1, ctx) };
  let fut2 = async { await* handler.notify(user1, ctx) };
  let fut3 = async { await* handler.notify(user1, ctx) };
  assert (await fut2) == null; // should return null
  assert (await fut3) == null; // should return null
  ledger.balance_.release(j); // let notify return
  assert (await fut1) == ?(0, 0); // first notify() should return state
  assert handler.userCredit(user1) == 15; // credit unchanged
  assert state() == (20, 0, 1); // state unchanged because deposit has not changed
  assert journal.hasEvents([]);

  done();
};

// Only the first notification of a deposit pays the fee.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "growing deposit";
    fee = 5;
  });

  // notify 1
  ignore ledger.balance_.stage_unlocked(?7);
  assert (await* handler.notify(user1, ctx)) == ?(7, 2);
  assert handler.userCredit(user1) == 2;
  assert state() == (7, 0, 1);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 2;
      depositInc = 7;
      ledgerFee = 5;
      surcharge = 0;
    },
  ]);

  // notify 2
  ignore ledger.balance_.stage_unlocked(?17);
  assert (await* handler.notify(user1, ctx)) == ?(10, 10);
  assert handler.userCredit(user1) == 12;
  assert state() == (17, 0, 1);
  assert journal.hasEvents([
    #depositInc(10),
  ]);

  done();
};

// Notifications can be paused.
do {
  let {
    handler;
    ctx;
    ledger;
    done;
  } = await* Util.setup({
    Util.defaults with name = "pause";
  });
  // notify with 0 balance
  ignore ledger.balance_.stage_unlocked(?0);
  assert (await* handler.notify(user1, ctx)) == ?(0, 0);

  // initial state
  assert handler.notificationsOnPause() == false;

  // pause notifications
  handler.pauseNotifications();
  assert handler.notificationsOnPause() == true;

  // no ledger call is made
  assert (await* handler.notify(user1, ctx)) == null;

  // unpause notifications
  handler.unpauseNotifications();
  assert handler.notificationsOnPause() == false;

  // notify with 0 balance
  ignore ledger.balance_.stage_unlocked(?0);
  assert (await* handler.notify(user1, ctx)) == ?(0, 0);

  done();
};

// The tracked deposit is not available while it can change.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "tracked deposit";
  });
  // unknown user
  assert handler.trackedDeposit(user1) == ?0;

  // not available while a notification is underway
  let i = ledger.balance_.stage(?20);
  let f = async { await* handler.notify(user1, ctx) };
  await* ledger.balance_.wait(i, #called);
  assert handler.trackedDeposit(user1) == null;
  ledger.balance_.release(i);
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
  let j = ledger.transfer_.stage(?#Ok 42);
  let g = async { await* handler.trigger(1, ctx) };
  await* ledger.transfer_.wait(j, #called);
  assert handler.trackedDeposit(user1) == null;
  ledger.transfer_.release(j);
  await g;
  assert handler.trackedDeposit(user1) == ?0;
  assert journal.hasEvents([
    #consolidated({
      credited = 20;
      deducted = 20;
      fee = 0;
    }),
  ]);

  done();
};
