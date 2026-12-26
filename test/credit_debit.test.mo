// Transfers between user credit and the pool: creditUser and debitUser.
import Principal "mo:core/Principal";

import TokenHandler "../src";
import Util "util/common";

/// A user.
let user1 = Principal.fromBlob("1");
/// Another user.
let user2 = Principal.fromBlob("2");

do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    done;
  } = await* Util.setup({
    Util.defaults with name = "credit and debit";
  });

  // unknown user
  assert (handler.userCredit(user2), handler.poolCredit(), handler.handlerCredit()) == (0, 0, 0);
  assert not handler.debitUser(user2, 1, ctx);

  ignore ledger.transfer_from_.stage_unlocked(?#Ok 1);
  assert (await* handler.depositFromAllowance(
    user1,
    Util.external(),
    100,
    null,
    ctx,
  )) == #ok(100, 1);
  assert journal.hasEvents([#allowanceDrawn {
    amount = 100;
    credited = 100;
    surcharge = 0;
  }]);

  // amount > credit: no change
  assert not handler.debitUser(user1, 101, ctx);
  assert (handler.userCredit(user1), handler.poolCredit()) == (100, 0);
  assert journal.hasEvents([]);

  // amount < credit
  assert handler.debitUser(user1, 60, ctx);
  assert (handler.userCredit(user1), handler.poolCredit()) == (40, 60);
  assert journal.hasEvents([#debited(60)]);

  // amount == credit
  assert handler.debitUser(user1, 40, ctx);
  assert (handler.userCredit(user1), handler.poolCredit()) == (0, 100);
  assert journal.hasEvents([#debited(40)]);
  assert handler.state().users.total == 0; // users without funds are not stored

  // amount > pool: no change
  assert not handler.creditUser(user1, 101, ctx);
  assert (handler.userCredit(user1), handler.poolCredit()) == (0, 100);
  assert journal.hasEvents([]);

  // amount < pool
  assert handler.creditUser(user1, 30, ctx);
  assert (handler.userCredit(user1), handler.poolCredit()) == (30, 70);
  assert journal.hasEvents([#credited(30)]);

  // amount == pool, another user than the one who was debited
  assert handler.creditUser(user2, 70, ctx);
  assert (handler.userCredit(user2), handler.poolCredit()) == (70, 0);
  assert journal.hasEvents([#credited(70)]);

  // empty pool
  assert not handler.creditUser(user1, 1, ctx);
  done();
};

// The surcharge goes to the handler pool, which is separate from the pool of creditUser.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    done;
  } = await* Util.setup({
    Util.defaults with name = "separate pools";
    surcharge = 15;
  });
  ignore ledger.balance_.stage_unlocked(?16);
  assert (await* handler.notify(user1, ctx)) == ?(16, 1);
  ignore ledger.transfer_.stage_unlocked(?#Ok 0);
  await* handler.trigger(1, ctx);
  assert journal.hasEvents([
    #newDeposit({
      creditInc = 1;
      depositInc = 16;
      ledgerFee = 0;
      surcharge = 15;
    }),
    #consolidated({
      credited = 16;
      deducted = 16;
      fee = 0;
    }),
  ]);
  assert (handler.handlerCredit(), handler.poolCredit()) == (15, 0);
  assert not handler.creditUser(user1, 1, ctx);
  done();
};
