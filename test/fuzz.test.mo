// Random interleavings against a ledger with real balances.
// After each batch the books must match the ledger and the event log.
import List "mo:core/List";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import TokenHandler "../src";
import Util "util/common";
import Sim "util/sim_ledger";

/// The users of all rounds.
let users : [Principal] = [
  Principal.fromBlob("1"),
  Principal.fromBlob("2"),
  Principal.fromBlob("3"),
  Principal.fromBlob("4"),
  Principal.fromBlob("5"),
];
/// Has enough credit that withdrawals are not limited by deposits which are not consolidated yet.
let whale = Principal.fromBlob("W");
/// Source of all allowance deposits.
let source = {
  owner = Principal.fromBlob("s");
  subaccount = null : ?Blob;
};
/// Destination of all withdrawals.
let destination = Util.external();

/// State of `random`.
var seed = 0;
/// Pseudo-random number below `n`. The sequence depends only on `seed`, so a failure can be
/// repeated.
func random(n : Nat) : Nat {
  seed := (seed * 1103515245 + 12345) % 2147483648;
  (seed / 65536) % n;
};

// Number of successful operations. They are checked at the end, a test that only sees refusals is
// worthless.
/// Attempts of any kind.
var operations = 0;
/// Deposits by transfer.
var deposits = 0;
/// Deposits via allowance.
var draws = 0;
/// Withdrawals from credit.
var withdrawals = 0;
/// Withdrawals from the pool.
var poolWithdrawals = 0;
/// Rounds with at least one consolidation.
var consolidations = 0;
/// Refusals because of a wrong fee.
var badFees = 0;
/// Withdrawals settled by `resolveAll`.
var settledWithdrawals = 0;
/// Consolidations settled by `resolveAll`.
var settledConsolidations = 0;
/// Deposits via allowance settled by `resolveAll`.
var settledDraws = 0;

for (round in Nat.range(0, 150)) {
  seed := round * 7919 + 1;
  let ledger = Sim.Sim(Util.own(), random(6));
  ledger.openAllowance := true;
  let {
    handler;
    ctx;
    journal;
  } = Util.createHandler(ledger, random(2) == 0);
  ledger.mint(source, 100_000_000);
  ignore await* handler.fetchFee(ctx);
  let #ok _ = await* handler.depositFromAllowance(
    whale,
    source,
    1_000_000,
    null,
    ctx,
  ) else Runtime.trap("whale");
  var received = 0; // by `destination`
  // in half of the rounds the answers of some transfers are lost
  ledger.executeLost := random(2) == 0;
  if (round % 2 == 0) ledger.loseAnswer := func() = random(6) == 0;
  var thrown = 0;
  var settled = 0;

  /// What an administrator does: settles all transfers with an unknown outcome.
  /// It is right at any time, also while other transfers are in flight.
  func resolveAll() {
    for ((id, _) in handler.unresolvedWithdrawals().values()) {
      if (
        not handler.resolveWithdrawal(id, ledger.executeLost, ctx)
      ) Runtime.trap("withdrawal not settled");
      settled += 1;
      settledWithdrawals += 1;
    };
    for ((p, _) in handler.unresolvedConsolidations().values()) {
      let executed = if (ledger.executeLost) ledger.latestFee(ledger.dep(p)) else null;
      if (
        not handler.resolveConsolidation(p, executed, ctx)
      ) Runtime.trap("consolidation not settled");
      settledConsolidations += 1;
    };
    for ((id, _) in handler.unresolvedAllowanceDeposits().values()) {
      if (
        not handler.resolveAllowanceDeposit(id, ledger.executeLost, ctx)
      ) Runtime.trap("allowance deposit not settled");
      settled += 1;
      settledDraws += 1;
    };
  };

  /// Adds a successful withdrawal to `received`. Returns true if it was successful.
  func countWithdrawal(r : {
    #ok : (Nat, Nat);
    #err : Any;
  }) : Bool = switch r {
    case (#ok(_, amount)) {
      received += amount;
      true;
    };
    case (#err _) false;
  };

  for (_ in Nat.range(0, 25)) {
    let calls = List.empty<async ()>();
    for (_ in Nat.range(0, 1 + random(6))) {
      operations += 1;
      let p = users[random(5)];
      let amount = random(60);
      let expectedFee = if (random(4) == 0) ?random(9) else null;
      switch (random(11)) {
        case 0 ledger.mint(ledger.dep(p), 3 * amount);
        case 1 ledger.feeNow := random(15);
        case 2 calls.add(async { ignore await* handler.fetchFee(ctx) });
        case 3 handler.setSurcharge(random(8), ctx);
        case 4 calls.add(async {
          ledger.mint(ledger.dep(p), 3 * amount);
          switch (await* handler.notify(p, ctx)) {
            case (?(n, _)) if (n > 0) deposits += 1;
            case null {};
          };
        });
        case 5 calls.add(async { await* handler.trigger(1 + amount % 4, ctx) });
        case 6 calls.add(async {
          switch (await* handler.withdrawFromCredit(
            p,
            destination,
            amount,
            expectedFee,
            ctx,
          )) {
            case (#err(#BadFee _)) badFees += 1;
            case r if (countWithdrawal(r)) withdrawals += 1;
          };
        });
        case 7 calls.add(async {
          switch (await* handler.depositFromAllowance(
            p,
            source,
            3 * amount,
            expectedFee,
            ctx,
          )) {
            case (#ok _) draws += 1;
            case _ {};
          };
        });
        // the minting account has another fee than all other accounts
        case 8 calls.add(async {
          ignore await* handler.withdrawFromCredit(
            p,
            ledger.minting,
            amount,
            null,
            ctx,
          );
        });
        // an account of the service is never a valid source
        case 9 calls.add(async {
          switch (await* handler.depositFromAllowance(
            p,
            ledger.dep(p),
            amount,
            null,
            ctx,
          )) {
            case (#ok _) Runtime.trap("own account accepted");
            case (#err _) {};
          };
        });
        case _ {
          ignore handler.debitUser(p, amount, ctx);
          calls.add(async {
            if (countWithdrawal(await* handler.withdrawFromPool(
              destination,
              amount / 2,
              expectedFee,
              ctx,
            ))) poolWithdrawals += 1;
          });
          ignore handler.creditUser(p, amount / 3, ctx);
        };
      };
      if (random(3) == 0) await async {};
      if (random(3) == 0) resolveAll();
    };
    // a call throws only if the outcome of its transfer is unknown
    for (c in calls.values()) try await c catch _ thrown += 1;
    await* Util.settle();
    resolveAll();
    assert settled == thrown;

    // nothing is underway now
    let s = handler.state();
    assert handler.assertInvariant(ctx) and not handler.isFrozen();
    assert journal.matchesBooks();
    if (
      ledger.get(ledger.main()) != s.balance.consolidated
    ) Runtime.trap(debug_show (round, ledger.get(ledger.main()), s));
    assert ledger.get(destination) == received + ledger.receivedLost(destination);
    var tracked = 0;
    var credits = handler.userCredit(whale);
    var queued = 0;
    for (p in users.values()) {
      let ?d = handler.trackedDeposit(p) else Runtime.trap("locked");
      assert d <= ledger.get(ledger.dep(p));
      tracked += d;
      credits += handler.userCredit(p);
      if (d > 0) queued += 1;
    };
    assert tracked == s.balance.deposited
      and queued == s.users.queued
      and s.users.locked == 0
      and s.balance.underway == 0;
    assert s.feeManager.outstandingFees == queued * s.feeManager.ledger;
    assert credits + handler.handlerCredit() == s.credit.total
      and s.withdrawalManager.lockedFunds == 0;
  };
  if (handler.state().flow.consolidated > 0) consolidations += 1;
};

/// All counters, for the output.
let counts = {
  operations;
  deposits;
  draws;
  withdrawals;
  poolWithdrawals;
  consolidations;
  badFees;
  settledWithdrawals;
  settledConsolidations;
  settledDraws;
};
if (
  operations < 10_000
    or deposits < 300
    or draws < 300
    or withdrawals < 200
    or poolWithdrawals < 200
    or consolidations < 100
    or badFees < 50
    or settledWithdrawals < 50
    or settledConsolidations < 50
    or settledDraws < 50
) {
  Runtime.trap("not enough activity: " # debug_show counts);
};
