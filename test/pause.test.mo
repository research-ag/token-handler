// New transfers are paused after repeated unknown outcomes. The clock of the interpreter stands
// still, so these tests change `nextTest` instead. The real clock is used in
// traps.replica.test.mo.
import List "mo:core/List";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Time "mo:core/Time";

import TokenHandler "../src";
import ICRC1 "../src/internal/icrc1-api";
import Util "util/common";
import Transfers "util/transfers";

/// A user.
let user = Transfers.user();
/// Another user.
let user2 = Principal.fromBlob("2");
/// Source of allowance deposits and destination of withdrawals.
let external = Transfers.external();

/// The event at the beginning of a pause.
let pauseEvent : TokenHandler.LogEvent = #error(
  "Transfers are paused: 3 transfers have an unknown outcome and none was executed in between"
);
/// Five minutes in nanoseconds.
let minutes5 = 300_000_000_000;

/// Number of events that report the beginning of a pause since the last check.
func pauseEvents({ journal } : Util.Handler) : Nat {
  var n = 0;
  for (e in journal.eventsSinceLastCheck().values()) if (e == pauseEvent) n += 1;
  assert journal.matchesBooks();
  n;
};

/// The errors of the three functions that return one. `trigger` returns nothing.
func refusals({
  handler;
  ctx;
} : Util.Handler) : async* Bool {
  await* handler.trigger(5, ctx);
  (await* handler.withdrawFromCredit(
    user,
    external,
    100,
    null,
    ctx,
  )) == #err(#TemporarilyUnavailable)
  and (await* handler.withdrawFromPool(
    external,
    100,
    null,
    ctx,
  )) == #err(#TemporarilyUnavailable)
  and (await* handler.depositFromAllowance(
    user,
    external,
    100,
    null,
    ctx,
  )) == #err(#TemporarilyUnavailable);
};

// The third unknown outcome starts the pause, for each kind of transfer. During the pause nothing
// is sent and nothing changes, even if the ledger works again. A successful test ends it.
for (kind in Transfers.kinds.values()) {
  let (ledger, h) = await* Transfers.funded();
  let {
    handler;
    journal;
    ctx;
  } = h;
  assert handler.debitUser(user, 200, ctx); // enough for four withdrawals from the pool
  ledger.loseAnswer := func() = true;
  // `funded` makes only one deposit, and a consolidation locks its user
  let first : Transfers.Kind = if (kind == #consolidate) #withdraw else kind;
  for (_ in Nat.range(0, 2)) {
    ignore await* Transfers.start(first, h);
    assert not handler.transfersPaused();
  };
  assert pauseEvents(h) == 0;
  ignore await* Transfers.start(kind, h);
  assert handler.transfersPaused();
  assert handler.transfers.nextTest == Time.now() + minutes5;
  assert pauseEvents(h) == 1;
  assert handler.unresolvedTransfers().size() == 3;

  ledger.loseAnswer := func() = false;
  let before = Transfers.snapshot(ledger, h);
  let nextId = handler.transfers.nextId;
  assert await* refusals(h);
  assert Transfers.snapshot(ledger, h) == before;
  assert handler.transfers.nextId == nextId;
  assert journal.hasEvents([]);

  // deposits are still detected
  ledger.mint(ledger.dep(user2), 100);
  assert (await* handler.notify(user2, ctx)) == ?(100, 93);

  handler.transfers.nextTest := Time.now();
  assert not (await* Transfers.start(kind, h));
  assert not handler.transfersPaused();
  assert not (await* refusals(h));
  assert handler.unresolvedTransfers().size() == 3;
  assert pauseEvents(h) == 0;
  for ((id, _) in handler.unresolvedTransfers().values()) assert handler.resolveTransfer(
    id,
    false,
    ctx,
  );
  assert Transfers.isConsistent(ledger, h);
};

// Each failed test doubles the time until the next one, up to a limit. After the pause the time is
// as in the beginning.
do {
  let (ledger, h) = await* Transfers.funded();
  let {
    handler;
    ctx;
  } = h;
  ledger.loseAnswer := func() = true;
  for (_ in Nat.range(0, 3)) ignore await* Transfers.start(#allowance, h);
  assert pauseEvents(h) == 1;
  for (factor in [2, 4, 8, 16, 32, 64, 64, 64].values()) {
    handler.transfers.nextTest := Time.now();
    assert await* Transfers.start(#allowance, h);
    assert handler.transfers.nextTest == Time.now() + factor * minutes5;
    assert await* refusals(h); // only one test
  };
  assert handler.unresolvedTransfers().size() == 11;
  assert pauseEvents(h) == 0;

  // an administrator ends the pause
  handler.resumeTransfers();
  assert not handler.transfersPaused();
  for (i in Nat.range(0, 3)) {
    assert not handler.transfersPaused();
    assert await* Transfers.start(#allowance, h);
  };
  assert handler.transfersPaused();
  assert handler.transfers.nextTest == Time.now() + minutes5;
  assert pauseEvents(h) == 1;

  // `trigger` makes only one test, too
  ledger.mint(ledger.dep(user2), 300);
  assert (await* handler.notify(user2, ctx)) == ?(300, 293);
  handler.transfers.nextTest := Time.now();
  await* handler.trigger(5, ctx);
  assert handler.state().users.locked == 1;
  // but if the test works then it goes on
  ledger.loseAnswer := func() = false;
  for ((id, _) in handler.unresolvedTransfers().values()) assert handler.resolveTransfer(
    id,
    false,
    ctx,
  );
  assert handler.transfersPaused(); // settling by hand says nothing about the ledger
  handler.transfers.nextTest := Time.now();
  await* handler.trigger(5, ctx);
  assert handler.state().users.queued == 0;
  assert not handler.transfersPaused();
  assert Transfers.isConsistent(ledger, h);
};

/// Handler with fee 3 and a credit of 100 for `user`. Returns also a function that makes a
/// withdrawal of 10 with the given answer of the ledger, null for an unknown outcome.
func mocked(name : Text) : async* (
  Util.Setup,
  ?ICRC1.TransferResult -> async* TokenHandler.WithdrawResponse,
) {
  let s = await* Util.setup({
    Util.defaults with name;
    fee = 3;
  });
  let {
    handler;
    ctx;
    ledger;
  } = s;
  ignore ledger.transfer_from_.stage_unlocked(?#Ok 1);
  assert (await* handler.depositFromAllowance(
    user,
    external,
    100,
    null,
    ctx,
  )) == #ok(100, 1);
  func withdraw(answer : ?ICRC1.TransferResult) : async* TokenHandler.WithdrawResponse {
    ignore ledger.transfer_.stage_unlocked(answer);
    try await* handler.withdrawFromCredit(
      user,
      external,
      10,
      null,
      ctx,
    ) catch _ #err(#CallIcrc1LedgerError); // stands for an unknown outcome
  };
  (s, withdraw);
};

// An error of the ledger does not end the row and does not count. A transfer ends it.
do {
  let (s, withdraw) = await* mocked("row");
  let {
    handler;
    done;
  } = s;
  ignore await* withdraw(null);
  ignore await* withdraw(null);
  assert (await* withdraw(?#Ok 1)) == #ok(1, 7);
  ignore await* withdraw(null);
  for (_ in Nat.range(0, 3)) {
    assert (await* withdraw(?#Err(#TemporarilyUnavailable))) == #err(#TemporarilyUnavailable);
  };
  ignore await* withdraw(null);
  assert not handler.transfersPaused();
  ignore await* withdraw(null);
  assert handler.transfersPaused();
  assert pauseEvents(s) == 1;

  // A test with an error of the ledger leaves nothing behind, so the next one is allowed at once.
  handler.transfers.nextTest := Time.now();
  for (_ in Nat.range(0, 3)) {
    assert (await* withdraw(?#Err(#TooOld))) == #err(#TooOld);
    assert handler.transfersPaused();
  };
  // A request that is refused before the ledger call is not a test.
  assert (await* handler.withdrawFromCredit(
    user2,
    external,
    10,
    null,
    s.ctx,
  )) == #err(#InsufficientCredit);
  assert (await* withdraw(?#Ok 2)) == #ok(2, 7);
  assert not handler.transfersPaused();
  assert pauseEvents(s) == 0;
  done();
};

// Only one test is in flight. Transfers that were started before the pause do not change the time
// of the next test, but end the pause if they are executed.
do {
  let (s, withdraw) = await* mocked("in flight");
  let {
    handler;
    ledger;
    done;
  } = s;
  let answers : [?ICRC1.TransferResult] = [null, ?#Err(#TemporarilyUnavailable), ?#Ok 5];
  let calls = List.empty<(Nat, async TokenHandler.WithdrawResponse)>();
  for (answer in answers.values()) {
    let i = ledger.transfer_.stage(answer);
    let f = async {
      try await* handler.withdrawFromCredit(
        user,
        external,
        10,
        null,
        s.ctx,
      ) catch _ #err(#CallIcrc1LedgerError);
    };
    calls.add((i, f));
  };
  for ((i, _) in calls.values()) await* ledger.transfer_.wait(i, #called);
  for (_ in Nat.range(0, 3)) ignore await* withdraw(null);
  assert handler.transfersPaused();

  // the test
  handler.transfers.nextTest := Time.now();
  let i = ledger.transfer_.stage(null);
  let f = async { await* handler.trigger(1, s.ctx) };
  await f; // no deposit, so this is not a test
  let g = async {
    try ignore await* handler.withdrawFromPool(
      external,
      10,
      null,
      s.ctx,
    ) catch _ {};
  };
  assert handler.debitUser(user, 10, s.ctx);
  await* ledger.transfer_.wait(i, #called);
  let next = Time.now() + minutes5;
  assert handler.transfers.nextTest == next;
  assert await* refusals(s);

  // unknown, then refused
  for (n in [0, 1].values()) {
    ledger.transfer_.release(calls.at(n).0);
    ignore await calls.at(n).1;
    assert handler.transfers.nextTest == next;
    assert handler.transfersPaused();
  };
  assert await* refusals(s);
  // executed
  ledger.transfer_.release(calls.at(2).0);
  assert (await calls.at(2).1) == #ok(5, 7);
  assert not handler.transfersPaused();
  // the failed test counts as the first unknown outcome of a new row
  ledger.transfer_.release(i);
  await g;
  assert not handler.transfersPaused();
  ignore await* withdraw(null);
  assert not handler.transfersPaused();
  ignore await* withdraw(null);
  assert handler.transfersPaused();
  assert pauseEvents(s) == 2;
  done();
};

// A retry is possible during the pause. It ends the pause only if the ledger executes the transfer
// now. An unknown outcome is not counted, because the transfer was already unknown.
do {
  let (s, withdraw) = await* mocked("retry");
  let {
    handler;
    ctx;
    ledger;
    done;
  } = s;
  handler.allowRetries(true);
  ignore await* withdraw(null);
  for (_ in Nat.range(0, 4)) {
    ignore ledger.transfer_.stage_unlocked(null);
    let #err(
      #StillUnknown _
    ) = await* handler.retryTransfer(1, ctx) else Runtime.trap("still unknown");
  };
  assert not handler.transfersPaused();
  ignore await* withdraw(null);
  ignore await* withdraw(null);
  assert handler.transfersPaused();
  let next = handler.transfers.nextTest;

  for (answer in ([null, ?#Err(#TemporarilyUnavailable)] : [?ICRC1.TransferResult]).values()) {
    ignore ledger.transfer_.stage_unlocked(answer);
    let #err(
      #StillUnknown _
    ) = await* handler.retryTransfer(1, ctx) else Runtime.trap("still unknown");
  };
  ignore ledger.transfer_.stage_unlocked(?#Err(#Duplicate { duplicate_of = 8 }));
  assert (await* handler.retryTransfer(1, ctx)) == #ok(#executedBefore 8);
  assert handler.transfersPaused() and handler.transfers.nextTest == next;

  ignore ledger.transfer_.stage_unlocked(?#Ok 9);
  assert (await* handler.retryTransfer(2, ctx)) == #ok(#executedNow 9);
  assert not handler.transfersPaused();
  assert pauseEvents(s) == 1;
  done();
};
