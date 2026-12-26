// The full `state()` record across the life of a deposit.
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
    Util.defaults with name = "state";
    fee = 3;
    surcharge = 2;
  });

  // notify
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1, ctx)) == ?(20, 15);
  let afterNotify = {
    balance = {
      deposited = 20;
      underway = 0;
      queued = 20;
      consolidated = 0;
      usableDeposit = (20 : Int, false);
    };
    flow = {
      consolidated = 0;
      withdrawn = 0;
    };
    credit = {
      total = 17 : Int;
      pool = 2 : Int;
    }; // user 15, surcharge 2
    users = {
      queued = 1;
      locked = 0;
      total = 1;
    };
    depositManager = {
      paused = false;
      totalConsolidated = 0;
      totalCredited = 15;
      funds = {
        deposited = 20;
        underway = 0;
        queued = 20;
      };
    };
    withdrawalManager = {
      totalWithdrawn = 0;
      lockedFunds = 0;
    };
    feeManager = {
      ledger = 3;
      deposit = 5;
      surcharge = 2;
      outstandingFees = 3;
    };
  };
  assert handler.state() == afterNotify;

  // consolidation underway
  let i = ledger.transfer_.stage(?#Ok 0);
  let f = async { await* handler.trigger(1, ctx) };
  await* ledger.transfer_.wait(i, #called);
  let underway = {
    deposited = 20;
    underway = 20;
    queued = 0;
  };
  assert handler.state() == {
    afterNotify with
    balance = {
      afterNotify.balance with underway = 20;
      queued = 0;
    };
    users = {
      queued = 1;
      locked = 1;
      total = 1;
    };
    depositManager = { afterNotify.depositManager with funds = underway };
  };

  // consolidation done
  ledger.transfer_.release(i);
  await f;
  let s = handler.state();
  assert s.balance == {
    deposited = 0;
    underway = 0;
    queued = 0;
    consolidated = 17;
    usableDeposit = (0 : Int, false);
  };
  assert s.flow == {
    consolidated = 17;
    withdrawn = 0;
  };
  assert s.credit == {
    total = 17;
    pool = 2;
  };
  assert s.users == {
    queued = 0;
    locked = 0;
    total = 1;
  };
  assert s.feeManager.outstandingFees == 0;

  // withdrawal underway
  let j = ledger.transfer_.stage(?#Ok 1);
  let g = async {
    await* handler.withdrawFromCredit(
      user1,
      Util.external(),
      10,
      null,
      ctx,
    );
  };
  await* ledger.transfer_.wait(j, #called);
  assert handler.state().withdrawalManager == {
    totalWithdrawn = 0;
    lockedFunds = 10;
  };
  assert handler.state().credit == {
    total = 7;
    pool = 2;
  };

  // withdrawal done
  ledger.transfer_.release(j);
  assert (await g) == #ok(1, 5);
  let t = handler.state();
  assert t.withdrawalManager == {
    totalWithdrawn = 8;
    lockedFunds = 0;
  };
  assert t.flow == {
    consolidated = 17;
    withdrawn = 8;
  };
  assert t.balance.consolidated == 9;
  assert t.credit == {
    total = 9;
    pool = 4;
  };

  assert journal.matchesBooks();
  done();
};

// The part of the deposits that can be consolidated follows the ledger fee.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    done;
  } = await* Util.setup({
    Util.defaults with name = "usable deposit";
    fee = 3;
  });
  ignore ledger.balance_.stage_unlocked(?10);
  assert (await* handler.notify(user1, ctx)) == ?(10, 7);
  assert handler.state().balance.usableDeposit == (10, false);
  ignore ledger.fee_.stage_unlocked(?10);
  ignore await* handler.fetchFee(ctx);
  assert handler.state().balance.usableDeposit == (0, true);
  assert journal.matchesBooks();
  done();
};
