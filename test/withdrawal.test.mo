// Withdrawals from user credit and from the pool.
import Error "mo:core/Error";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import TokenHandler "../src";
import ICRC1 "../src/internal/icrc1-api";
import Util "util/common";
import MockLedger "util/mock_ledger";
import Sim "util/sim_ledger";

/// A user.
let user1 = Principal.fromBlob("1");
/// Destination of the withdrawals.
let external = Util.external();

/// Checks the latest request: a withdrawal to `external`. `id` is the id of the transfer.
func sent(
  ledger : MockLedger.MockLedger,
  id : Nat,
  amount : Nat,
  fee : Nat,
) : Bool {
  let ?request = ledger.lastTransfer() else return false;
  request.created_at_time != null and { request with created_at_time = null } == {
    from_subaccount = null;
    to = external;
    amount;
    fee = ?fee;
    memo = ?("token-handler:" # id.toText()).encodeUtf8();
    created_at_time = null;
  };
};

/// Handler where user1 has `credit` and the pool has `pool`.
func funded(options : Util.Options, credit : Nat, pool : Nat) : async* Util.Setup {
  let s = await* Util.setup(options);
  let {
    handler;
    ctx;
    journal;
    ledger;
  } = s;
  ignore ledger.transfer_from_.stage_unlocked(?#Ok 0);
  assert (await* handler.depositFromAllowance(
    user1,
    external,
    credit + pool,
    null,
    ctx,
  )) == #ok(credit + pool, 0);
  if (pool > 0) assert handler.debitUser(user1, pool, ctx);
  assert journal.matchesBooks();
  s;
};

do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* funded({
    Util.defaults with name = "from credit";
    fee = 1;
    surcharge = 2;
  }, 15, 0);
  assert handler.fee(#withdrawal) == 3;
  assert state() == (0, 17, 0);

  // fee < amount <= credit
  ignore ledger.transfer_.stage_unlocked(?#Ok 42);
  assert (await* handler.withdrawFromCredit(
    user1,
    external,
    5,
    ?3,
    ctx,
  )) == #ok(42, 2);
  assert sent(
    ledger,
    1,
    2,
    1,
  );
  assert handler.userCredit(user1) == 10;
  assert handler.handlerCredit() == 4; // surcharges of the deposit and of the withdrawal
  assert state() == (0, 14, 0);
  assert journal.hasEvents([
    #locked(5),
    #withdraw({
      amount = 5;
      surcharge = 2;
      withdrawn = 3;
      to = external;
    }),
  ]);

  // The cases below are refused without a ledger call.
  // amount <= fee
  assert (await* handler.withdrawFromCredit(
    user1,
    external,
    3,
    null,
    ctx,
  )) == #err(#TooLowQuantity);
  // credit < amount
  assert (await* handler.withdrawFromCredit(
    user1,
    external,
    11,
    null,
    ctx,
  )) == #err(#InsufficientCredit);
  // unexpected fee
  assert (await* handler.withdrawFromCredit(
    user1,
    external,
    10,
    ?100,
    ctx,
  )) == #err(#BadFee { expected_fee = 3 });
  // malformed subaccount
  let bad = {
    owner = user1;
    subaccount = ?("short" : Blob);
  };
  let #err(#GenericError _) = await* handler.withdrawFromCredit(
    user1,
    bad,
    10,
    null,
    ctx,
  ) else Runtime.trap("#GenericError expected");
  assert handler.userCredit(user1) == 10;
  assert journal.hasEvents([]);

  // The ledger reports a changed fee: the user is refunded, the fee is updated.
  ignore ledger.transfer_.stage_unlocked(?#Err(#BadFee { expected_fee = 2 }));
  ignore ledger.fee_.stage_unlocked(?2); // the handler asks the ledger for its fee
  assert (await* handler.withdrawFromCredit(
    user1,
    external,
    5,
    null,
    ctx,
  )) == #err(#BadFee { expected_fee = 4 });
  assert handler.userCredit(user1) == 10;
  assert journal.hasEvents([
    #locked(5),
    #locked(-5),
    #feeUpdated({
      new = 2;
      old = 1;
      delta = 0;
    }),
  ]);

  // The same, but the new fee has become known while the withdrawal was underway.
  // The handler does not ask the ledger again.
  let i = ledger.transfer_.stage(?#Err(#BadFee { expected_fee = 5 }));
  let f = async {
    await* handler.withdrawFromCredit(
      user1,
      external,
      5,
      null,
      ctx,
    );
  };
  await* ledger.transfer_.wait(i, #called);
  assert handler.withdrawalManager.lockedFunds == 5;
  ignore ledger.fee_.stage_unlocked(?5);
  assert (await* handler.fetchFee(ctx)) == ?5;
  ledger.transfer_.release(i);
  assert (await f) == #err(#BadFee { expected_fee = 7 });
  assert handler.userCredit(user1) == 10;
  assert journal.hasEvents([
    #locked(5),
    #feeUpdated({
      new = 5;
      old = 2;
      delta = 0;
    }),
    #locked(-5),
  ]);

  done();
};

// Withdrawals from the pool pay the ledger fee, but no surcharge.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* funded({
    Util.defaults with name = "from pool";
    fee = 1;
    surcharge = 2;
  }, 0, 10);

  // ledger fee < amount <= pool
  ignore ledger.transfer_.stage_unlocked(?#Ok 42);
  assert (await* handler.withdrawFromPool(
    external,
    4,
    ?1,
    ctx,
  )) == #ok(42, 3);
  assert sent(
    ledger,
    1,
    3,
    1,
  );
  assert handler.poolCredit() == 6;
  assert state() == (0, 8, 0);
  assert journal.hasEvents([
    #locked(4),
    #withdraw({
      amount = 4;
      to = external;
      surcharge = 0;
      withdrawn = 4;
    }),
  ]);

  // refused without a ledger call
  assert (await* handler.withdrawFromPool(
    external,
    1,
    null,
    ctx,
  )) == #err(#TooLowQuantity);
  assert (await* handler.withdrawFromPool(
    external,
    7,
    null,
    ctx,
  )) == #err(#InsufficientCredit);
  assert (await* handler.withdrawFromPool(
    external,
    6,
    ?3,
    ctx,
  )) == #err(#BadFee { expected_fee = 1 });
  assert handler.poolCredit() == 6;
  assert journal.hasEvents([]);

  // the ledger reports a changed fee: the pool is refunded, the fee is updated
  ignore ledger.transfer_.stage_unlocked(?#Err(#BadFee { expected_fee = 3 }));
  ignore ledger.fee_.stage_unlocked(?3);
  assert (await* handler.withdrawFromPool(
    external,
    6,
    null,
    ctx,
  )) == #err(#BadFee { expected_fee = 3 });
  assert handler.poolCredit() == 6;
  assert journal.hasEvents([
    #locked(6),
    #locked(-6),
    #feeUpdated({
      new = 3;
      old = 1;
      delta = 0;
    }),
  ]);

  // the full pool
  ignore ledger.transfer_.stage_unlocked(?#Ok 43);
  assert (await* handler.withdrawFromPool(
    external,
    6,
    null,
    ctx,
  )) == #ok(43, 3);
  assert handler.poolCredit() == 0;

  assert journal.matchesBooks();
  done();
};

// Errors of the ledger are passed on, the source of the withdrawal is refunded.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    done;
  } = await* funded({
    Util.defaults with name = "ledger errors";
    fee = 1;
    surcharge = 2;
  }, 10, 10);
  let errors : [ICRC1.TransferError] = [
    #BadBurn { min_burn_amount = 1 },
    #InsufficientFunds { balance = 2 },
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
    ignore ledger.transfer_.stage_unlocked(?#Err e);
    let #err fromCredit = await* handler.withdrawFromCredit(
      user1,
      external,
      10,
      null,
      ctx,
    ) else Runtime.trap("error expected");
    ignore ledger.transfer_.stage_unlocked(?#Err e);
    let #err fromPool = await* handler.withdrawFromPool(
      external,
      10,
      null,
      ctx,
    ) else Runtime.trap("error expected");
    assert debug_show fromCredit == debug_show e and debug_show fromPool == debug_show e;
    assert handler.userCredit(user1) == 10 and handler.poolCredit() == 10;
    assert journal.hasEvents([#locked(10), #locked(-10), #locked(10), #locked(-10)]);
  };
  done();
};

// The ledger rejects the call: the outcome is unknown. The function throws and the amount stays
// locked until the administrator has found out what happened.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* funded({
    Util.defaults with name = "unknown outcome";
    fee = 1;
    surcharge = 2;
  }, 20, 10);

  /// Makes a withdrawal with an unknown outcome and checks that it throws. `p` is null for the
  /// pool. Returns the id of the withdrawal.
  func withdrawUnknown(p : ?Principal, amount : Nat, withdrawn : Nat) : async* Nat {
    handler.resumeTransfers(); // this test makes more unknown transfers than the handler allows
    ignore ledger.transfer_.stage_unlocked(null);
    let text = try {
      ignore switch p {
        case (?p) await* handler.withdrawFromCredit(
          p,
          external,
          amount,
          null,
          ctx,
        );
        case null await* handler.withdrawFromPool(
          external,
          amount,
          null,
          ctx,
        );
      };
      Runtime.trap("must throw");
    } catch e e.message();
    assert text.startsWith(#text "Withdrawal outcome unknown: ");
    assert handler.withdrawalManager.lockedFunds == amount;
    assert journal.hasEvents([#locked(amount), #error text]);
    assert handler.unresolvedTransfers().size() == 1;
    let (id, w) = Util.unresolved(handler)[0];
    assert w == #withdrawal {
      p;
      to = external;
      creditAmount = amount;
      withdrawn;
    };
    assert text.contains(#text("id = " # id.toText() # ";"));
    id;
  };

  /// The event for a settled withdrawal.
  func settled(
    id : Nat,
    p : ?Principal,
    creditAmount : Nat,
    withdrawn : Nat,
    executed : Bool,
  ) : TokenHandler.LogEvent = #transferSettled {
    id;
    kind = #withdrawal {
      p;
      to = external;
      creditAmount;
      withdrawn;
    };
    executed;
    by = #administrator;
  };

  // from credit, not executed
  let id1 = await* withdrawUnknown(?user1, 10, 8);
  assert handler.userCredit(user1) == 10;
  assert not handler.resolveTransfer(id1 + 1, false, ctx);
  assert handler.resolveTransfer(id1, false, ctx);
  assert handler.userCredit(user1) == 20;
  assert journal.hasEvents([#locked(-10), settled(
    id1,
    ?user1,
    10,
    8,
    false,
  )]);

  // from credit, executed
  let id2 = await* withdrawUnknown(?user1, 10, 8);
  assert not handler.resolveTransfer(id1, false, ctx); // was already settled
  assert handler.resolveTransfer(id2, true, ctx);
  assert handler.userCredit(user1) == 10;
  assert handler.handlerCredit() == 4;
  assert journal.hasEvents([#withdraw({
    to = external;
    amount = 10;
    withdrawn = 8;
    surcharge = 2;
  }), settled(
    id2,
    ?user1,
    10,
    8,
    true,
  )]);

  // from the pool, not executed
  let id3 = await* withdrawUnknown(null, 6, 6);
  assert handler.poolCredit() == 4;
  assert handler.resolveTransfer(id3, false, ctx);
  assert handler.poolCredit() == 10;
  assert journal.hasEvents([#locked(-6), settled(
    id3,
    null,
    6,
    6,
    false,
  )]);

  // from the pool, executed
  let id4 = await* withdrawUnknown(null, 6, 6);
  assert handler.resolveTransfer(id4, true, ctx);
  assert handler.poolCredit() == 4;
  assert journal.hasEvents([#withdraw({
    to = external;
    amount = 6;
    withdrawn = 6;
    surcharge = 0;
  }), settled(
    id4,
    null,
    6,
    6,
    true,
  )]);

  // nothing is locked any more
  assert handler.withdrawalManager.lockedFunds == 0;
  for (id in [id1, id2, id3, id4].values()) assert not handler.resolveTransfer(id, false, ctx);
  assert handler.unresolvedTransfers() == [];
  assert state() == (0, 18, 0);
  done();
};

// Only withdrawals with an unknown outcome can be settled, each of them once.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    done;
  } = await* funded({
    Util.defaults with name = "settle once";
    fee = 1;
  }, 60, 0);

  /// Makes a withdrawal of 20.
  func withdraw() : async* Text {
    try debug_show (await* handler.withdrawFromCredit(
      user1,
      external,
      20,
      null,
      ctx,
    )) catch _ "threw";
  };
  /// Tries to settle all ids that were used so far. Returns the number of successes.
  func resolveAll() : Nat {
    var n = 0;
    for (id in [0, 1, 2, 3].values()) if (handler.resolveTransfer(id, false, ctx)) n += 1;
    n;
  };

  let i = ledger.transfer_.stage(null);
  let f = async { await* withdraw() };
  await* ledger.transfer_.wait(i, #called);
  let j = ledger.transfer_.stage(?#Ok 5);
  let g = async { await* withdraw() };
  await* ledger.transfer_.wait(j, #called);
  assert handler.withdrawalManager.lockedFunds == 40;

  // both are in flight
  assert handler.unresolvedTransfers() == [];
  assert resolveAll() == 0;

  // one has an unknown outcome, the other one is still in flight and stays locked
  ledger.transfer_.release(i);
  assert (await f) == "threw";
  assert handler.unresolvedTransfers().size() == 1;
  assert resolveAll() == 1;
  assert resolveAll() == 0;
  assert (handler.userCredit(user1), handler.withdrawalManager.lockedFunds) == (40, 20);

  ledger.transfer_.release(j);
  assert (await g) == debug_show (#ok(5, 19));
  assert resolveAll() == 0;
  assert (handler.userCredit(user1), handler.withdrawalManager.lockedFunds) == (40, 0);
  assert journal.matchesBooks();
  done();
};

// A withdrawal to the minting account needs fee 0. This must not change the tracked ledger fee.
do {
  let ledger = Sim.Sim(Util.own(), 10);
  let {
    handler;
    ctx;
    journal;
  } = Util.createHandler(ledger, false);
  ignore await* handler.fetchFee(ctx);
  ledger.mint(ledger.dep(user1), 100);
  assert (await* handler.notify(user1, ctx)) == ?(100, 90);
  await* handler.trigger(1, ctx);
  let #err(#GenericError _) = await* handler.withdrawFromCredit(
    user1,
    ledger.minting,
    50,
    null,
    ctx,
  ) else Runtime.trap("#GenericError expected");
  assert handler.ledgerFee() == 10;
  assert handler.userCredit(user1) == 90;

  // a real fee change is still detected
  ledger.feeNow := 20;
  assert (await* handler.withdrawFromCredit(
    user1,
    external,
    50,
    null,
    ctx,
  )) == #err(#BadFee { expected_fee = 20 });
  assert handler.ledgerFee() == 20;
  assert (await* handler.withdrawFromCredit(
    user1,
    external,
    50,
    null,
    ctx,
  )) == #ok(7, 30);
  assert ledger.get(external) == 30;
  assert journal.matchesBooks();
};

// Tokens sent directly to the main account are withdrawn before the consolidation: state() must not
// trap.
do {
  let ledger = Sim.Sim(Util.own(), 1);
  let {
    handler;
    ctx;
    journal;
  } = Util.createHandler(ledger, false);
  ignore await* handler.fetchFee(ctx);
  ledger.mint(ledger.dep(user1), 100);
  ignore await* handler.notify(user1, ctx);
  ledger.mint(ledger.main(), 50);
  assert (await* handler.withdrawFromCredit(
    user1,
    external,
    50,
    null,
    ctx,
  )) == #ok(7, 49);
  assert handler.state().balance.consolidated == 0;
  assert journal.matchesBooks();
};
