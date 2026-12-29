// Deposits via allowance: depositFromAllowance.
import Error "mo:core/Error";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import TokenHandler "../src";
import ICRC1 "../src/internal/icrc1-api";
import Util "util/common";
import Sim "util/sim_ledger";

/// A user.
let user1 = Principal.fromBlob("1");
/// Another user.
let user2 = Principal.fromBlob("2");
/// Source of the deposits.
let external = Util.external();

do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "deposit";
    fee = 3;
    surcharge = 2;
  });
  assert handler.fee(#allowance) == 5;

  // The user is credited with the full amount and pays the fees on top.
  ignore ledger.transfer_from_.stage_unlocked(?#Ok 42);
  assert (await* handler.depositFromAllowance(
    user1,
    external,
    7,
    ?5,
    ctx,
  )) == #ok(7, 42);
  let ?request = ledger.lastTransferFrom() else Runtime.trap("no request");
  assert ({ request with created_at_time = null }) == {
    spender_subaccount = ?TokenHandler.toSubaccount(user1); // the allowance is given to user1 only
    from = external;
    to = Util.main();
    amount = 9; // 7 + surcharge
    fee = ?3;
    memo = ?("token-handler:0" : Blob);
    created_at_time = null;
  };
  assert request.created_at_time != null;
  assert handler.userCredit(user1) == 7;
  assert handler.handlerCredit() == 2;
  assert state() == (0, 9, 0);
  assert journal.hasEvents([#allowanceDrawn {
    amount = 9;
    credited = 7;
    surcharge = 2;
  }]);

  // An unexpected fee is refused without a ledger call.
  assert (await* handler.depositFromAllowance(
    user1,
    external,
    2,
    ?100,
    ctx,
  )) == #err(#BadFee { expected_fee = 5 });

  // Errors of the ledger are passed on, nothing changes.
  let errors : [ICRC1.TransferFromError] = [
    #BadBurn { min_burn_amount = 1 },
    #InsufficientFunds { balance = 2 },
    #InsufficientAllowance { allowance = 3 },
    #TooOld,
    #CreatedInFuture { ledger_time = 4 },
    #Duplicate { duplicate_of = 5 },
    #TemporarilyUnavailable,
    #GenericError {
      error_code = 6;
      message = "m";
    },
  ];
  for (e in errors.values()) {
    ignore ledger.transfer_from_.stage_unlocked(?#Err e);
    let #err actual = await* handler.depositFromAllowance(
      user1,
      external,
      4,
      null,
      ctx,
    ) else Runtime.trap("error expected");
    assert debug_show actual == debug_show e;
  };
  assert handler.userCredit(user1) == 7;
  assert state() == (0, 9, 0);

  done();
};

// The ledger reports a changed fee. The returned expected_fee is the allowance fee (ledger fee +
// surcharge).
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    done;
  } = await* Util.setup({
    Util.defaults with name = "bad fee";
    fee = 3;
    surcharge = 2;
  });
  ignore ledger.transfer_from_.stage_unlocked(?#Err(#BadFee { expected_fee = 4 }));
  ignore ledger.fee_.stage_unlocked(?4); // the handler asks the ledger for its fee
  assert (await* handler.depositFromAllowance(
    user1,
    external,
    10,
    ?5,
    ctx,
  )) == #err(#BadFee { expected_fee = 6 });
  assert handler.fee(#allowance) == 6;
  assert handler.userCredit(user1) == 0;
  assert journal.hasEvents([#feeUpdated({
    new = 4;
    old = 3;
    delta = 0;
  })]);
  done();
};

// The ledger rejects the call: the outcome is unknown. The function throws, nobody is credited.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "unknown outcome";
    fee = 3;
    surcharge = 2;
  });
  ignore ledger.transfer_from_.stage_unlocked(null);
  let text = try {
    ignore await* handler.depositFromAllowance(
      user1,
      external,
      10,
      null,
      ctx,
    );
    Runtime.trap("must throw");
  } catch e e.message();
  assert text.startsWith(#text "Allowance deposit outcome unknown: ");
  assert handler.userCredit(user1) == 0;
  assert state() == (0, 0, 0);
  assert journal.hasEvents([#error text]);
  let id = 0;
  assert text.contains(#text "id = 0;");
  let deposit = {
    p = user1;
    source = external;
    creditAmount = 10;
    surcharge = 2;
  };
  assert Util.unresolved(handler) == [(id, #allowanceDeposit deposit)];

  // the surcharge of a deposit does not change afterwards
  handler.setSurcharge(7, ctx);
  assert journal.hasEvents([#surchargeUpdated({
    old = 2;
    new = 7;
  })]);

  // executed: the user gets the credit, once
  assert not handler.resolveTransfer(id + 1, true, ctx);
  assert handler.resolveTransfer(id, true, ctx);
  assert not handler.resolveTransfer(id, true, ctx);
  assert handler.userCredit(user1) == 10;
  assert handler.handlerCredit() == 2;
  assert state() == (0, 12, 0);
  assert journal.hasEvents([#allowanceDrawn({
    amount = 12;
    credited = 10;
    surcharge = 2;
  }), #transferSettled {
    id;
    kind = #allowanceDeposit deposit;
    executed = true;
    by = #administrator;
  }]);

  // not executed: nothing changes. The deposit cannot be settled while it is in flight.
  let i = ledger.transfer_from_.stage(null);
  let f = async {
    try {
      ignore await* handler.depositFromAllowance(
        user1,
        external,
        20,
        null,
        ctx,
      );
      false;
    } catch _ true;
  };
  await* ledger.transfer_from_.wait(i, #called);
  assert handler.unresolvedTransfers() == [];
  assert not handler.resolveTransfer(1, true, ctx);
  ledger.transfer_from_.release(i);
  assert await f;
  assert Util.unresolved(handler) == [(1, #allowanceDeposit {
    deposit with creditAmount = 20;
    surcharge = 7;
  })];
  assert handler.resolveTransfer(1, false, ctx);
  assert not handler.resolveTransfer(1, true, ctx);
  assert handler.userCredit(user1) == 10;
  assert state() == (0, 12, 0);

  // deposits with a known outcome are not stored
  ignore ledger.transfer_from_.stage_unlocked(?#Ok 1);
  assert (await* handler.depositFromAllowance(
    user1,
    external,
    5,
    null,
    ctx,
  )) == #ok(5, 1);
  ignore ledger.transfer_from_.stage_unlocked(?#Err(#TemporarilyUnavailable));
  assert (await* handler.depositFromAllowance(
    user1,
    external,
    5,
    null,
    ctx,
  )) == #err(#TemporarilyUnavailable);
  assert handler.unresolvedTransfers() == [];
  let events = journal.eventsSinceLastCheck();
  assert events.size() == 3; // `#error`, `#transferSettled` and `#allowanceDrawn`
  assert journal.matchesBooks();
  done();
};

// Credit from an allowance can be withdrawn without any consolidation.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "withdraw drawn funds";
  });
  ignore ledger.transfer_from_.stage_unlocked(?#Ok 42);
  assert (await* handler.depositFromAllowance(
    user1,
    external,
    10,
    null,
    ctx,
  )) == #ok(10, 42);
  assert state() == (0, 10, 0);
  ignore ledger.transfer_.stage_unlocked(?#Ok 43);
  assert (await* handler.withdrawFromCredit(
    user1,
    external,
    10,
    null,
    ctx,
  )) == #ok(43, 10);
  assert state() == (0, 0, 0);
  assert handler.state().flow == {
    consolidated = 0;
    withdrawn = 10;
  };
  assert journal.hasEvents([
    #allowanceDrawn {
      amount = 10;
      credited = 10;
      surcharge = 0;
    },
    #locked(10),
    #withdraw({
      to = external;
      amount = 10;
      withdrawn = 10;
      surcharge = 0;
    }),
  ]);
  done();
};

// Sources that are refused without a ledger call.
do {
  let {
    handler;
    ctx;
    done;
  } = await* Util.setup({
    Util.defaults with name = "refused sources";
  });
  let refused : [ICRC1.Account] = [
    // accounts of the service
    Util.main(),
    {
      owner = Util.own();
      subaccount = ?TokenHandler.toSubaccount(user1);
    },
    {
      owner = Util.own();
      subaccount = ?TokenHandler.toSubaccount(user2);
    },
    // malformed subaccounts
    {
      owner = user1;
      subaccount = ?"";
    },
    {
      owner = user1;
      subaccount = ?"short";
    },
  ];
  for (source in refused.values()) {
    let #err(#GenericError _) = await* handler.depositFromAllowance(
      user1,
      source,
      10,
      null,
      ctx,
    ) else Runtime.trap("#GenericError expected");
  };
  assert handler.userCredit(user1) == 0;
  done();
};

// The same while the deposit of the user is being notified, with a ledger that has real balances.
for (triggerOnNotifications in [false, true].values()) {
  let ledger = Sim.Sim(Util.own(), 1);
  let {
    handler;
    ctx;
    journal;
  } = Util.createHandler(ledger, triggerOnNotifications);
  ignore await* handler.fetchFee(ctx);
  ledger.mint(ledger.dep(user2), 1001);
  ignore await* handler.notify(user2, ctx);
  await* handler.trigger(1, ctx);
  await* Util.settle();

  ledger.mint(ledger.dep(user1), 1001);
  let n = async { await* handler.notify(user1, ctx) };
  let d = async {
    await* handler.depositFromAllowance(
      user1,
      ledger.dep(user1),
      999,
      null,
      ctx,
    );
  };
  assert (await n) == ?(1001, 1000);
  let #err(#GenericError _) = await d else Runtime.trap("#GenericError expected");
  await* handler.trigger(1, ctx);
  await* Util.settle();
  assert handler.userCredit(user1) == 1000;
  assert ledger.get(ledger.main()) == 2000;
  assert not handler.isFrozen();
  assert journal.matchesBooks();
};
