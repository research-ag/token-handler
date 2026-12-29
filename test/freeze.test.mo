// When the handler freezes, what it refuses then, and how it is unfrozen.
// The functions that trap when frozen are tested in traps.replica.test.mo.
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import TokenHandler "../src";
import Util "util/common";
import Sim "util/sim_ledger";

/// A user.
let user1 = Principal.fromBlob("1");
/// Another user.
let user2 = Principal.fromBlob("2");
/// Another user.
let user3 = Principal.fromBlob("3");
/// External account.
let external = Util.external();

// A deposit can only decrease by a consolidation. If it is found lower otherwise then the handler
// freezes.
for (balance in [10, 0].values()) {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "decreased deposit";
  });
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1, ctx)) == ?(20, 20);
  assert journal.hasEvents([#newDeposit {
    creditInc = 20;
    depositInc = 20;
    ledgerFee = 0;
    surcharge = 0;
  }]);

  ignore ledger.balance_.stage_unlocked(?balance);
  assert (await* handler.notify(user1, ctx)) == null;
  assert handler.isFrozen();
  assert journal.hasEvents([#error("latestDeposit < prevDeposit on notify")]);
  // the books are unchanged and the user is not locked
  assert state() == (20, 0, 1);
  assert handler.userCredit(user1) == 20;
  assert handler.trackedDeposit(user1) == ?20;

  // no ledger calls while frozen
  assert (await* handler.notify(user2, ctx)) == null;
  await* handler.trigger(1, ctx);
  assert handler.isFrozen();

  // the books match, so it can be unfrozen and works again
  assert handler.unfreeze(ctx);
  assert not handler.isFrozen();
  ignore ledger.transfer_.stage_unlocked(?#Ok 1);
  await* handler.trigger(1, ctx);
  assert journal.hasEvents([#consolidated({
    credited = 20;
    deducted = 20;
    fee = 0;
  })]);
  done();
};

// The ledger refuses a consolidation because the deposit account has less tokens than the tracked
// deposit. Then tokens are missing and the handler freezes. A consolidation that another call has
// started before is finished, but that call does not start more of them.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "missing tokens";
    fee = 1;
  });
  for ((p, balance) in [(user1, 30), (user2, 20), (user3, 10)].values()) {
    ignore ledger.balance_.stage_unlocked(?balance);
    ignore await* handler.notify(p, ctx);
  };
  assert journal.matchesBooks();
  let i = ledger.transfer_.stage(?#Ok 1);
  let f = async { await* handler.trigger(5, ctx) };
  await* ledger.transfer_.wait(i, #called);

  ignore ledger.transfer_.stage_unlocked(?#Err(#InsufficientFunds { balance = 19 }));
  await* handler.trigger(5, ctx);
  assert handler.isFrozen();
  assert journal.hasEvents([
    #error("Tokens are missing in a deposit account: " # debug_show {
      p = user2;
      deposit = 20;
      balance = 19;
    }),
  ]);
  assert handler.trackedDeposit(user2) == ?20; // unchanged and not locked

  ledger.transfer_.release(i);
  await f;
  assert handler.trackedDeposit(user1) == ?0;
  assert state() == (30, 29, 2);
  assert journal.hasEvents([#consolidated({
    credited = 29;
    deducted = 30;
    fee = 1;
  })]);

  // It freezes again as long as the tokens are missing.
  assert handler.unfreeze(ctx);
  ignore ledger.transfer_.stage_unlocked(?#Err(#InsufficientFunds { balance = 0 }));
  await* handler.trigger(5, ctx);
  assert handler.isFrozen();
  assert journal.eventsSinceLastCheck().size() == 1;

  // Somebody has sent the missing tokens to the deposit account.
  assert handler.unfreeze(ctx);
  ignore ledger.transfer_.stage_unlocked(?#Ok 2);
  ignore ledger.transfer_.stage_unlocked(?#Ok 3);
  await* handler.trigger(5, ctx);
  assert state() == (0, 57, 0);
  assert journal.matchesBooks();
  done();
};

// The answer to a retry is no reason to freeze: the account is empty if the ledger has executed the
// first request.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    done;
  } = await* Util.setup({
    Util.defaults with name = "retry";
  });
  handler.allowRetries(true);
  ignore ledger.balance_.stage_unlocked(?20);
  ignore await* handler.notify(user1, ctx);
  ignore ledger.transfer_.stage_unlocked(null);
  await* handler.trigger(1, ctx);
  ignore ledger.transfer_.stage_unlocked(?#Err(#InsufficientFunds { balance = 0 }));
  let #err(
    #StillUnknown _
  ) = await* handler.retryTransfer(0, ctx) else Runtime.trap("still unknown");
  assert not handler.isFrozen();
  assert journal.matchesBooks();
  done();
};

// If the books do not match then the handler freezes before it makes a transfer, and cannot be
// unfrozen.
do {
  let ledger = Sim.Sim(Util.own(), 1);
  let {
    handler;
    ctx;
    journal;
  } = Util.createHandler(ledger, false);
  ignore await* handler.fetchFee(ctx);
  ledger.mint(ledger.dep(user1), 1000);
  assert (await* handler.notify(user1, ctx)) == ?(1000, 999);
  assert journal.matchesBooks();

  handler.depositManager.totalConsolidated += 1;
  await* handler.trigger(2, ctx);
  assert handler.isFrozen();
  assert ledger.get(ledger.dep(user1)) == 1000;

  assert not handler.unfreeze(ctx);
  assert handler.isFrozen();

  handler.depositManager.totalConsolidated -= 1;
  assert handler.unfreeze(ctx);
  await* handler.trigger(1, ctx);
  assert ledger.get(ledger.main()) == 999;
  assert journal.matchesBooks();
};

// The ledger fee rises and nearly all credit is withdrawn: assets are negative, which is not an
// error.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    done;
  } = await* Util.setup({
    Util.defaults with name = "negative assets";
    fee = 1;
  });
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1, ctx)) == ?(20, 19);
  ignore ledger.fee_.stage_unlocked(?10);
  ignore await* handler.fetchFee(ctx);
  assert handler.handlerCredit() == -9;
  ignore ledger.transfer_.stage_unlocked(?#Ok 1);
  await* handler.trigger(1, ctx);
  ignore ledger.transfer_.stage_unlocked(?#Err(#InsufficientFunds { balance = 10 }));
  assert (await* handler.withdrawFromCredit(
    user1,
    external,
    19,
    null,
    ctx,
  )) == #err(#InsufficientFunds { balance = 10 });
  assert handler.userCredit(user1) == 19;
  assert journal.matchesBooks();
  done();
};
