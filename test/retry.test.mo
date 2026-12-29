// Transfers with an unknown outcome that are sent again: retryTransfer.
import Array "mo:core/Array";
import List "mo:core/List";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import TokenHandler "../src";
import ICRC1 "../src/internal/icrc1-api";
import Util "util/common";
import Sim "util/sim_ledger";

/// A user.
let user = Principal.fromBlob("1");
/// Another user.
let user2 = Principal.fromBlob("2");
/// Source of allowance deposits and destination of withdrawals.
let external = Util.external();

/// The kinds of transfers.
type Kind = {
  #withdraw;
  #withdrawFromPool;
  #consolidate;
  #allowance;
};
/// All kinds.
let kinds : [Kind] = [#withdraw, #withdrawFromPool, #consolidate, #allowance];

/// Starts a transfer of `kind`. Returns true if it throws. Consolidations never throw.
func start(kind : Kind, {
  handler;
  ctx;
} : Util.Handler) : async* Bool {
  try {
    switch kind {
      case (#withdraw) ignore await* handler.withdrawFromCredit(
        user,
        external,
        100,
        null,
        ctx,
      );
      case (#withdrawFromPool) ignore await* handler.withdrawFromPool(
        external,
        100,
        null,
        ctx,
      );
      case (#consolidate) await* handler.trigger(1, ctx);
      case (#allowance) ignore await* handler.depositFromAllowance(
        user,
        external,
        100,
        null,
        ctx,
      );
    };
    false;
  } catch _ true;
};

/// A ledger with fee 5 and a handler with surcharge 2. The user has credit and a deposit of 200
/// that is not consolidated, the pool has credit.
func funded() : async* (Sim.Sim, Util.Handler) {
  let ledger = Sim.Sim(Util.own(), 5);
  ledger.openAllowance := true;
  ledger.mint(external, 10_000);
  let h = Util.createHandler(ledger, false);
  let {
    handler;
    ctx;
  } = h;
  ignore await* handler.fetchFee(ctx);
  handler.setSurcharge(2, ctx);
  assert (await* handler.depositFromAllowance(
    user,
    external,
    1_000,
    null,
    ctx,
  )) == #ok(1_000, 7);
  assert handler.debitUser(user, 300, ctx);
  ledger.mint(ledger.dep(user), 200);
  assert (await* handler.notify(user, ctx)) == ?(200, 193);
  assert h.journal.matchesBooks();
  (ledger, h);
};

/// The balances of all accounts, and the books.
func snapshot(ledger : Sim.Sim, { handler } : Util.Handler) : Text = debug_show (
  ledger.get(ledger.main()),
  ledger.get(ledger.dep(user)),
  ledger.get(external),
  handler.state(),
  handler.userCredit(user),
  handler.poolCredit(),
);

/// Tokens in the main account must match the books.
func isConsistent(ledger : Sim.Sim, {
  handler;
  ctx;
  journal;
} : Util.Handler) : Bool =
  ledger.get(ledger.main()) == handler.state().balance.consolidated
  and handler.assertInvariant(ctx)
  and journal.matchesBooks();

// A retry has the same effect as a transfer that worked at once, whether or not the ledger has
// executed the first request. It is not sent twice.
for (kind in kinds.values()) {
  let expected = do {
    let (ledger, h) = await* funded();
    assert not (await* start(kind, h));
    snapshot(ledger, h);
  };
  for (executed in [false, true].values()) {
    let (ledger, h) = await* funded();
    let {
      handler;
      ctx;
      journal;
    } = h;
    ledger.executeLost := executed;
    ledger.loseAnswer := func() = true;
    assert (await* start(kind, h)) == (kind != #consolidate);
    let unresolved = handler.unresolvedTransfers();
    assert unresolved.size() == 1;
    let (id, transfer) = unresolved[0];
    assert transfer.fee == 5 and transfer.createdAt != null;
    let before = snapshot(ledger, h);
    assert before != expected;
    ignore journal.eventsSinceLastCheck();
    assert journal.matchesBooks();

    // retries must be allowed first
    assert not handler.retriesAllowed();
    assert (await* handler.retryTransfer(id, ctx)) == #err(#RetriesNotAllowed);
    handler.allowRetries(true);
    assert handler.retriesAllowed();
    assert (await* handler.retryTransfer(id + 1, ctx)) == #err(#NotFound);
    assert handler.unresolvedTransfers() == unresolved;
    assert journal.hasEvents([]);

    // The fees in between do not matter for the bookkeeping: they are part of the transfer.
    handler.setSurcharge(3, ctx);

    ledger.loseAnswer := func() = false;
    assert (await* handler.retryTransfer(id, ctx)) == #ok(
      if executed #executedBefore 7 else #executedNow 7
    );
    assert ledger.duplicates == (if executed 1 else 0);
    assert handler.unresolvedTransfers() == [];
    assert isConsistent(ledger, h);
    handler.setSurcharge(2, ctx);
    assert snapshot(ledger, h) == expected;

    // settled only once
    assert (await* handler.retryTransfer(id, ctx)) == #err(#NotFound);
    assert not handler.resolveTransfer(id, false, ctx);
    assert not handler.resolveTransfer(id, true, ctx);
    assert snapshot(ledger, h) == expected;
  };
};

// The retry has an unknown outcome too: nothing changes, and it can be sent again.
for (kind in kinds.values()) {
  let (ledger, h) = await* funded();
  let {
    handler;
    ctx;
    journal;
  } = h;
  handler.allowRetries(true);
  ledger.loseAnswer := func() = true;
  ignore await* start(kind, h);
  let unresolved = handler.unresolvedTransfers();
  let (id, _) = unresolved[0];
  let before = snapshot(ledger, h);
  assert journal.matchesBooks();
  for (_ in Nat.range(0, 3)) {
    assert (await* handler.retryTransfer(id, ctx)) == #err(#StillUnknown "answer lost");
    assert handler.unresolvedTransfers() == unresolved;
    assert snapshot(ledger, h) == before;
    assert journal.hasEvents([
      #error("Outcome still unknown after a retry: " # debug_show {
        id;
        message = "answer lost";
      }),
    ]);
  };
  // executed this time, but the answer is lost: the next retry finds it
  ledger.executeLost := true;
  assert (await* handler.retryTransfer(id, ctx)) == #err(#StillUnknown "answer lost");
  assert handler.unresolvedTransfers() == unresolved;
  ledger.loseAnswer := func() = false;
  assert (await* handler.retryTransfer(id, ctx)) == #ok(#executedBefore 7);
  assert ledger.duplicates == 1;
  assert isConsistent(ledger, h);
};

// The ledger has executed the first request, but refuses the retry because its fee has changed.
// This must not be taken as "not executed". The books use the fee of the request, not the current
// one.
for (kind in kinds.values()) {
  let (ledger, h) = await* funded();
  let {
    handler;
    ctx;
  } = h;
  handler.allowRetries(true);
  ledger.executeLost := true;
  ledger.loseAnswer := func() = true;
  ignore await* start(kind, h);
  ledger.loseAnswer := func() = false;
  let unresolved = handler.unresolvedTransfers();
  let (id, _) = unresolved[0];
  ledger.feeNow := 9;
  assert (await* handler.fetchFee(ctx)) == ?9;
  let before = snapshot(ledger, h);
  assert (await* handler.retryTransfer(id, ctx)) == #err(
    #StillUnknown(debug_show (#BadFee { expected_fee = 9 }))
  );
  assert handler.unresolvedTransfers() == unresolved;
  assert handler.ledgerFee() == 9;
  assert snapshot(ledger, h) == before;
  assert handler.resolveTransfer(id, true, ctx);
  assert isConsistent(ledger, h);
};

// No answer except #Ok and #Duplicate settles a transfer.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    done;
  } = await* Util.setup({
    Util.defaults with name = "other answers";
    fee = 3;
  });
  handler.allowRetries(true);
  ignore ledger.transfer_from_.stage_unlocked(null);
  try ignore await* handler.depositFromAllowance(
    user,
    external,
    10,
    null,
    ctx,
  ) catch _ {};
  let first = ledger.lastTransferFrom();
  let errors : [ICRC1.TransferFromError] = [
    #BadFee { expected_fee = 4 },
    #BadBurn { min_burn_amount = 1 },
    #InsufficientFunds { balance = 2 },
    #InsufficientAllowance { allowance = 3 },
    #TooOld,
    #CreatedInFuture { ledger_time = 4 },
    #TemporarilyUnavailable,
    #GenericError {
      error_code = 6;
      message = "m";
    },
  ];
  for (e in errors.values()) {
    ignore ledger.transfer_from_.stage_unlocked(?#Err e);
    assert (await* handler.retryTransfer(0, ctx)) == #err(#StillUnknown(debug_show e));
    assert ledger.lastTransferFrom() == first; // exactly the same request
    assert handler.unresolvedTransfers().size() == 1;
    assert handler.userCredit(user) == 0;
  };
  ignore ledger.transfer_from_.stage_unlocked(?#Err(#Duplicate { duplicate_of = 42 }));
  assert (await* handler.retryTransfer(0, ctx)) == #ok(#executedBefore 42);
  assert handler.userCredit(user) == 10;
  // plus #error, #allowanceDrawn, #transferSettled
  assert journal.eventsSinceLastCheck().size() == errors.size() + 3;
  assert journal.matchesBooks();

  // The requests of a withdrawal and of a consolidation are repeated exactly, too.
  ignore ledger.transfer_.stage_unlocked(null);
  try ignore await* handler.withdrawFromCredit(
    user,
    external,
    10,
    null,
    ctx,
  ) catch _ {};
  let withdrawal = ledger.lastTransfer();
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user2, ctx)) == ?(20, 17);
  ignore ledger.transfer_.stage_unlocked(null);
  await* handler.trigger(1, ctx);
  let consolidation = ledger.lastTransfer();
  assert withdrawal != consolidation;
  for ((id, request) in [(1, withdrawal), (2, consolidation)].values()) {
    ignore ledger.transfer_.stage_unlocked(?#Ok 1);
    assert (await* handler.retryTransfer(id, ctx)) == #ok(#executedNow 1);
    assert ledger.lastTransfer() == request;
  };
  ignore journal.eventsSinceLastCheck();
  assert journal.matchesBooks();
  done();
};

// While a retry is in flight the transfer cannot be settled or sent a second time.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    done;
  } = await* Util.setup({
    Util.defaults with name = "in flight";
    fee = 3;
  });
  handler.allowRetries(true);
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user, ctx)) == ?(20, 17);
  ignore ledger.transfer_.stage_unlocked(null);
  await* handler.trigger(1, ctx);
  assert handler.unresolvedTransfers().size() == 1;

  for (answer in ([null, ?#Ok 5] : [?ICRC1.TransferResult]).values()) {
    let i = ledger.transfer_.stage(answer);
    let f = async { await* handler.retryTransfer(0, ctx) };
    await* ledger.transfer_.wait(i, #called);
    assert handler.unresolvedTransfers() == [];
    assert not handler.resolveTransfer(0, false, ctx);
    assert not handler.resolveTransfer(0, true, ctx);
    assert (await* handler.retryTransfer(0, ctx)) == #err(#NotFound);
    assert handler.trackedDeposit(user) == null; // still locked
    await* handler.trigger(1, ctx); // does not make a second consolidation
    assert handler.state().balance.underway == 20;
    ledger.transfer_.release(i);
    switch answer {
      case null {
        let #err(#StillUnknown _) = await f else Runtime.trap("still unknown");
        assert handler.unresolvedTransfers().size() == 1;
      };
      case _ assert (await f) == #ok(#executedNow 5);
    };
  };
  assert handler.unresolvedTransfers() == [];
  assert handler.trackedDeposit(user) == ?0;
  assert handler.state().flow.consolidated == 17;
  ignore journal.eventsSinceLastCheck();
  assert journal.matchesBooks();
  done();
};

// Each settled transfer is logged with its user, after the event for the change of the books.
for (kind in kinds.values()) {
  for (by in ([#administrator, #retry] : [{
    #administrator;
    #retry;
  }]).values()) {
    for (executed in [false, true].values()) {
      let (ledger, h) = await* funded();
      let { handler } = h;
      handler.allowRetries(true);
      ledger.loseAnswer := func() = true;
      ignore await* start(kind, h);
      ledger.loseAnswer := func() = false;
      let (id, transfer) = handler.unresolvedTransfers()[0];

      let events = List.empty<(Principal, TokenHandler.LogEvent)>();
      let ctx = {
        h.ctx with log = func(p : Principal, e : TokenHandler.LogEvent) = events.add((p, e));
      };
      // a retry can only settle a transfer as executed
      let isExecuted = executed or by == #retry;
      switch by {
        case (#administrator) assert handler.resolveTransfer(id, executed, ctx);
        case (#retry) assert (await* handler.retryTransfer(id, ctx)) == #ok(#executedNow 7);
      };
      assert events.last() == ?(
        if (kind == #withdrawFromPool) Principal.fromBlob("") else user,
        #transferSettled {
          id;
          kind = transfer.kind;
          executed = isExecuted;
          by;
        },
      );
      let isWithdrawal = kind == #withdraw or kind == #withdrawFromPool;
      assert events.size() == (if (isExecuted or isWithdrawal) 2 else 1);
    };
  };
};

// Equal transfers are not duplicates of each other: each of them has its own memo. All kinds share
// the ids.
do {
  let (ledger, h) = await* funded();
  let {
    handler;
    ctx;
  } = h;
  let before = ledger.get(external);
  ledger.executeLost := true;
  ledger.loseAnswer := func() = true;
  for (kind in ([#withdraw, #withdraw, #consolidate, #allowance, #allowance] : [Kind]).values()) {
    ignore await* start(kind, h);
  };
  let ids = handler.unresolvedTransfers().map(func(id, _) = id);
  assert ids == [1, 2, 3, 4, 5]; // 0 was used by `funded`
  assert ledger.duplicates == 0;
  // the ledger executed all of them: two withdrawals and two deposits via allowance
  assert ledger.get(external) + 2 * 107 == before + 2 * 93;
  handler.allowRetries(true);
  ledger.loseAnswer := func() = false;
  for (id in ids.values()) {
    assert (await* handler.retryTransfer(id, ctx)) == #ok(#executedBefore 7);
  };
  assert ledger.duplicates == 5;
  assert isConsistent(ledger, h);
};
