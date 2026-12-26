// Ledger fee, surcharge, and the effect of their changes on deposits.
import Principal "mo:core/Principal";

import TokenHandler "../src";
import Util "util/common";

/// A user.
let user1 = Principal.fromBlob("1");

do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    done;
  } = await* Util.setup({
    Util.defaults with name = "fee and surcharge";
  });
  assert (handler.ledgerFee(), handler.surcharge()) == (0, 0);

  ignore ledger.fee_.stage_unlocked(?2);
  assert (await* handler.fetchFee(ctx)) == ?2;
  assert handler.ledgerFee() == 2;
  assert journal.hasEvents([#feeUpdated({
    new = 2;
    old = 0;
    delta = 0;
  })]);

  handler.setSurcharge(3, ctx);
  assert handler.surcharge() == 3;
  assert journal.hasEvents([#surchargeUpdated({
    new = 3;
    old = 0;
  })]);
  assert (handler.fee(#deposit), handler.fee(#allowance), handler.fee(#withdrawal)) == (5, 5, 5);

  handler.setSurcharge(5, ctx);
  assert journal.hasEvents([#surchargeUpdated({
    new = 5;
    old = 3;
  })]);
  assert (handler.fee(#deposit), handler.fee(#allowance), handler.fee(#withdrawal)) == (7, 7, 7);

  // an unchanged fee is not logged
  ignore ledger.fee_.stage_unlocked(?2);
  assert (await* handler.fetchFee(ctx)) == ?2;
  assert journal.hasEvents([]);
  done();
};

// Fee queries do not overlap. The lock is released after success and after an error of the ledger.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    done;
  } = await* Util.setup({
    Util.defaults with name = "overlapping fetchFee";
    fee = 5;
  });
  let i = ledger.fee_.stage(?6);
  let f = async { await* handler.fetchFee(ctx) };
  await* ledger.fee_.wait(i, #called);
  assert (await* handler.fetchFee(ctx)) == null;
  ledger.fee_.release(i);
  assert (await f) == ?6;
  assert journal.hasEvents([#feeUpdated({
    new = 6;
    old = 5;
    delta = 0;
  })]);

  ignore ledger.fee_.stage_unlocked(null);
  assert (await* handler.fetchFee(ctx)) == null;
  assert handler.ledgerFee() == 6;

  ignore ledger.fee_.stage_unlocked(?7);
  assert (await* handler.fetchFee(ctx)) == ?7;
  assert journal.hasEvents([#feeUpdated({
    new = 7;
    old = 6;
    delta = 0;
  })]);
  done();
};

// The fee changes while the first notification of a user is underway. The user is registered with
// deposit 0 at this time, which must not be counted as a deposit when the reserved fees are
// adjusted.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "fee change during notify";
    fee = 2;
    surcharge = 2;
  });

  // increase: the deposit is not above the new fee
  let i = ledger.balance_.stage(?5);
  let f1 = async { await* handler.notify(user1, ctx) };
  await* ledger.balance_.wait(i, #called);
  ignore ledger.fee_.stage_unlocked(?4);
  ignore await* handler.fetchFee(ctx);
  assert journal.hasEvents([#feeUpdated({
    new = 4;
    old = 2;
    delta = 0;
  })]);
  ledger.balance_.release(i);
  assert (await f1) == ?(0, 0);
  assert state() == (0, 0, 0);
  assert handler.userCredit(user1) == 0;
  assert journal.hasEvents([]);

  // decrease: the deposit is above the new fee and is credited with the new fee
  let j = ledger.balance_.stage(?5);
  let f2 = async { await* handler.notify(user1, ctx) };
  await* ledger.balance_.wait(j, #called);
  ignore ledger.fee_.stage_unlocked(?2);
  ignore await* handler.fetchFee(ctx);
  assert journal.hasEvents([#feeUpdated({
    new = 2;
    old = 4;
    delta = 0;
  })]);
  ledger.balance_.release(j);
  assert (await f2) == ?(5, 1);
  assert state() == (5, 0, 1);
  assert journal.hasEvents([#newDeposit({
    creditInc = 1;
    depositInc = 5;
    ledgerFee = 2;
    surcharge = 2;
  })]);

  // Later changes do not change the credit. The handler pool pays the difference.
  var old = 2;
  for (new in [1, 2, 5].values()) {
    ignore ledger.fee_.stage_unlocked(?new);
    ignore await* handler.fetchFee(ctx);
    let delta = new - old : Int;
    assert journal.hasEvents([#feeUpdated({
      new;
      old;
      delta;
    })]);
    assert handler.userCredit(user1) == 1;
    assert handler.handlerCredit() == (4 : Int) - new;
    assert handler.state().feeManager.outstandingFees == new;
    old := new;
  };
  done();
};
