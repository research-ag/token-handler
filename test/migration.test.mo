// Migration of the stable data of version 0.0.4 and of development versions before 0.1.0.
import Array "mo:core/Array";
import Principal "mo:core/Principal";
import VarArray "mo:core/VarArray";

import TokenHandler "../src";
import Migration "../src/Migration";
import TokenHandlerContext "../src/TokenHandlerContext";
import Util "util/common";
import MockLedger "util/mock_ledger";

/// External account.
let external = Util.external();
/// User with credit only.
let withCredit = Principal.fromBlob("1");
/// User with credit and a deposit.
let withDeposit = Principal.fromBlob("2");
/// User that was deleted, the root of the old tree.
let deleted1 = Principal.fromBlob("3");
/// User with a consolidation underway.
let underway = Principal.fromBlob("4");
/// User that was deleted, a leaf of the old tree.
let deleted2 = Principal.fromBlob("5");

/// Content of `withCredit`.
let v1 = {
  var lock = false;
  var credit = 5;
  var deposit = 0;
};
/// Content of `withDeposit`.
let v2 = {
  var lock = false;
  var credit = 17;
  var deposit = 20;
};
/// Content of `underway`. Its consolidation was underway when the canister was stopped.
let v4 = {
  var lock = true;
  var credit = 5;
  var deposit = 8;
};

/// Stable data of version 0.0.4. Deleted entries stay in the old trees with value `null`, also as
/// inner nodes.
let old : Migration.StableDataV1 = {
  data = {
    tree = #node(
      #B,
      #node(#R, #leaf, (withCredit, ?v1), #node(#B, #leaf, (withDeposit, ?v2), #leaf)),
      (deleted1, null),
      #node(#R, #leaf, (underway, ?v4), #node(#B, #leaf, (deleted2, null), #leaf)),
    );
    depositsTree = #node(
      #B,
      #node(#R, #leaf, ((8, underway), ?v4), #leaf),
      ((9, deleted1), null),
      #node(#R, #leaf, ((20, withDeposit), ?v2), #leaf),
    );
    handlerPool = 9;
    lookupCount = 77;
    size = 3;
    locks = 1;
    credit_sum = 27;
    deposits_count = 2;
    deposit_sum = 28;
    unusable_deposit = {
      correct = false;
      sum = 6;
    };
  };
  depositManager = {
    totalConsolidated = 30;
    paused = true;
    totalCredited = 99;
    underwayFunds = 8;
  };
  creditManager = { pool = 4 };
  feeManager = {
    surcharge = 1;
    outstandingFees = 6;
  };
  ledger = { fee = 3 };
  withdrawalManager = {
    totalWithdrawn = 20;
    lockedFunds = 2;
  };
  allowanceManager = { totalCredited = 10 };
};

/// The migrated handler.
let handler = Migration.migrateStableDataV1(old, {
  ownPrincipal = Util.own();
  triggerOnNotifications = true;
});
/// Its ledger.
let ledger = MockLedger.MockLedger("migration");
/// Its context.
let ctx = TokenHandlerContext.new(handler, ledger, func(_, _) {});

// all values are taken over
assert handler.ownPrincipal == Util.own();
assert handler.triggerOnNotifications;
assert not handler.isFrozen();
assert handler.notificationsOnPause();
assert (
  handler.userCredit(withCredit),
  handler.userCredit(withDeposit),
  handler.userCredit(underway),
) == (5, 17, 5);
assert (
  handler.trackedDeposit(withCredit),
  handler.trackedDeposit(withDeposit),
  handler.trackedDeposit(underway),
) == (?0, ?20, null);
assert (handler.userCredit(deleted1), handler.userCredit(deleted2)) == (0, 0);
assert handler.poolCredit() == 4;
assert handler.state() == {
  balance = {
    deposited = 28;
    underway = 8;
    queued = 20;
    consolidated = 20; // 30 consolidated + 10 drawn - 20 withdrawn
    usableDeposit = (22, false);
  };
  flow = {
    consolidated = 30;
    withdrawn = 20;
  };
  credit = {
    total = 36;
    pool = 9;
  };
  users = {
    queued = 2;
    locked = 1;
    total = 3;
  };
  depositManager = {
    paused = true;
    totalConsolidated = 30;
    totalCredited = 99;
    funds = {
      deposited = 28;
      underway = 8;
      queued = 20;
    };
  };
  withdrawalManager = {
    totalWithdrawn = 20;
    lockedFunds = 2;
  };
  feeManager = {
    ledger = 3;
    deposit = 4;
    surcharge = 1;
    outstandingFees = 6;
  };
};
assert handler.assertInvariant(ctx);

// The migrated handler works. Calls that were underway are resolved by the administrator.
assert handler.unresolvedTransfers() == [
  (
    0,
    {
      kind = #withdrawal {
        p = null;
        to = Util.main();
        creditAmount = 2;
        withdrawn = 2;
      };
      fee = 3;
      createdAt = null;
    },
  ),
  (
    1,
    {
      kind = #consolidation {
        p = underway;
        deposit = 8;
      };
      fee = 3;
      createdAt = null;
    },
  ),
];
// their requests are not known, so they cannot be sent again
assert not handler.retriesAllowed();
handler.allowRetries(true);
for (id in [0, 1].values()) assert (
  await* handler.retryTransfer(id, ctx)
) == #err(#NotRepeatable);
assert handler.unresolvedTransfers().size() == 2;
assert handler.resolveTransfer(1, false, ctx);
// a new withdrawal with an unknown outcome does not replace the old one
ignore ledger.transfer_.stage_unlocked(null);
try {
  ignore await* handler.withdrawFromCredit(
    withCredit,
    external,
    5,
    null,
    ctx,
  );
} catch _ {};
assert handler.unresolvedTransfers().map(func(id, _) = id) == [0, 2];
assert handler.resolveTransfer(2, false, ctx);
assert handler.resolveTransfer(0, true, ctx);
assert not handler.resolveTransfer(0, true, ctx);
assert handler.trackedDeposit(underway) == ?8;
ignore ledger.transfer_.stage_unlocked(?#Ok 1);
ignore ledger.transfer_.stage_unlocked(?#Ok 2);
await* handler.trigger(5, ctx);
assert handler.state().balance.deposited == 0;
assert handler.state().users == {
  queued = 0;
  locked = 0;
  total = 3;
};
ignore ledger.transfer_.stage_unlocked(?#Ok 3);
assert (await* handler.withdrawFromCredit(
  withDeposit,
  external,
  17,
  null,
  ctx,
)) == #ok(3, 13);
assert handler.state().users.total == 2;

handler.unpauseNotifications();
ignore ledger.balance_.stage_unlocked(?10);
ignore ledger.transfer_.stage_unlocked(?#Ok 4);
assert (await* handler.notify(deleted1, ctx)) == ?(10, 6);
await* Util.settle(); // consolidated without a call of `trigger`
assert handler.trackedDeposit(deleted1) == ?0;
assert not handler.isFrozen();
ledger.dispose();

// A user that a trapped notification has left locked, and no locked withdrawal.
do {
  let stuck = {
    var lock = true;
    var credit = 0;
    var deposit = 0;
  };
  let handler = Migration.migrateStableDataV1(
    {
      old with
      data = {
        old.data with
        tree = #node(#B, #leaf, (withCredit, ?stuck), #leaf);
        depositsTree = #leaf;
        handlerPool = 0;
        size = 1;
        locks = 1;
        credit_sum = 0;
        deposits_count = 0;
        deposit_sum = 0;
      };
      depositManager = { old.depositManager with underwayFunds = 0 };
      creditManager = { pool = 20 };
      feeManager = {
        surcharge = 1;
        outstandingFees = 0;
      };
      withdrawalManager = {
        totalWithdrawn = 20;
        lockedFunds = 0;
      };
    },
    {
      ownPrincipal = Util.own();
      triggerOnNotifications = false;
    },
  );
  let ctx = TokenHandlerContext.new(handler, ledger, func(_, _) {});
  assert Util.unresolved(handler) == [(0, #consolidation {
    p = withCredit;
    deposit = 0;
  })];
  assert not handler.resolveTransfer(0, true, ctx); // the deposit is smaller than the fee
  assert handler.trackedDeposit(withCredit) == null;
  assert handler.resolveTransfer(0, false, ctx);
  assert handler.trackedDeposit(withCredit) == ?0;
  assert handler.state().users.total == 0;
  assert not handler.isFrozen();
};

// The record of a development version.
do {
  let ledger = MockLedger.MockLedger("migration of the record");
  let old = TokenHandler.new({
    ownPrincipal = Util.own();
    initialFee = 1;
    triggerOnNotifications = false;
  });
  let oldCtx = TokenHandlerContext.new(old, ledger, func(_, _) {});
  old.setSurcharge(2, oldCtx);
  ignore ledger.transfer_from_.stage_unlocked(?#Ok 1);
  assert (await* old.depositFromAllowance(
    withCredit,
    external,
    50,
    null,
    oldCtx,
  )) == #ok(50, 1);
  assert old.debitUser(withCredit, 10, oldCtx);
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* old.notify(withDeposit, oldCtx)) == ?(20, 17);
  ignore ledger.balance_.stage_unlocked(?30);
  assert (await* old.notify(underway, oldCtx)) == ?(30, 27);
  // a locked consolidation and two locked withdrawals
  ignore ledger.transfer_.stage_unlocked(null);
  await* old.trigger(1, oldCtx);
  for (amount in [11, 12].values()) {
    ignore ledger.transfer_.stage_unlocked(null);
    try ignore await* old.withdrawFromCredit(
      withCredit,
      external,
      amount,
      null,
      oldCtx,
    ) catch _ {};
  };
  old.pauseNotifications();
  old.ledger.feeLock := true; // a trap has left the lock behind
  let before = old.state();
  assert (before.users.locked, before.withdrawalManager.lockedFunds) == (1, 23);

  /// The same data in the old format.
  func toV2(h : TokenHandler.TokenHandler) : Migration.StableDataV2 = {
    h with
    data = {
      var tree = h.data.tree;
      var depositsTree = h.data.depositsTree;
      var handlerPool = h.data.handlerPool;
      var lookupCount_ = 99;
      var size_ = h.state().users.total;
      var locks_ = h.data.locks_;
      var credit_sum = h.data.credit_sum;
      var deposits_count = h.state().users.queued;
      var deposit_sum = h.data.deposit_sum;
      unusable_deposit = h.data.unusable_deposit;
    };
    var triggerOnNotifications = h.triggerOnNotifications;
    var isFrozen_ = h.isFrozen_;
  };
  let handler = Migration.migrateStableDataV2(toV2(old));
  let ctx = TokenHandlerContext.new(handler, ledger, func(_, _) {});
  assert handler.state() == before;
  assert handler.ownPrincipal == Util.own()
    and not handler.triggerOnNotifications
    and not handler.isFrozen();
  assert (
    handler.userCredit(withCredit),
    handler.userCredit(withDeposit),
    handler.userCredit(underway),
  ) == (17, 17, 27);
  assert (handler.poolCredit(), handler.surcharge(), handler.ledgerFee()) == (10, 2, 1);
  assert handler.assertInvariant(ctx);

  // the administrator can settle what was locked
  assert Util.unresolved(handler) == [
    (
      0,
      #withdrawal {
        p = null;
        to = Util.main();
        creditAmount = 23;
        withdrawn = 23;
      },
    ),
    (
      1,
      #consolidation {
        p = underway;
        deposit = 30;
      },
    ),
  ];
  assert handler.resolveTransfer(1, true, ctx); // with the ledger fee at the time of the migration
  assert handler.state().flow.consolidated == before.flow.consolidated + 29;
  assert handler.resolveTransfer(0, false, ctx);
  assert handler.creditUser(withCredit, 23, ctx);
  assert (handler.userCredit(withCredit), handler.trackedDeposit(underway)) == (40, ?0);

  // everything works again
  handler.unpauseNotifications();
  ignore ledger.fee_.stage_unlocked(?3);
  assert (await* handler.fetchFee(ctx)) == ?3;
  ignore ledger.transfer_.stage_unlocked(?#Ok 2);
  await* handler.trigger(5, ctx);
  assert handler.state().balance.deposited == 0;
  // new withdrawals and allowance deposits get their own ids
  ignore ledger.transfer_.stage_unlocked(null);
  try ignore await* handler.withdrawFromCredit(
    withCredit,
    external,
    40,
    null,
    ctx,
  ) catch _ {};
  assert handler.unresolvedTransfers().map(func(id, _) = id) == [3]; // 2 was a consolidation
  ignore ledger.transfer_from_.stage_unlocked(null);
  try ignore await* handler.depositFromAllowance(
    withCredit,
    external,
    5,
    null,
    ctx,
  ) catch _ {};
  assert handler.resolveTransfer(4, true, ctx);
  assert handler.userCredit(withCredit) == 5;
  assert handler.assertInvariant(ctx);
  ledger.dispose();

  // a frozen handler stays frozen
  old.isFrozen_ := true;
  assert Migration.migrateStableDataV2(toV2(old)).isFrozen();
};

// Stored events of the old version can be copied into data for the current events, as described in
// the README.
do {
  func migrateEvents(old : [var Migration.LogEventV2]) : [var TokenHandler.LogEvent] {
    old.map<Migration.LogEventV2, TokenHandler.LogEvent>(func(event) = event);
  };
  let events = migrateEvents([
    var #credited 1,
    #withdraw {
      to = external;
      amount = 3;
      withdrawn = 2;
      surcharge = 1;
    },
  ]);
  assert events[1] == #withdraw {
    to = external;
    amount = 3;
    withdrawn = 2;
    surcharge = 1;
  };
};
