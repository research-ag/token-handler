// Migration of the stable data of version 0.0.4.
import Principal "mo:core/Principal";

import TokenHandler "../src";
import Migration "../src/Migration";
import TokenHandlerContext "../src/TokenHandlerContext";
import MockLedger "util/mock_ledger";
import Util "util/common";

let external = Util.external();
let withCredit = Principal.fromBlob("1");
let withDeposit = Principal.fromBlob("2");
let deleted1 = Principal.fromBlob("3");
let underway = Principal.fromBlob("4");
let deleted2 = Principal.fromBlob("5");

let v1 = { var lock = false; var credit = 5; var deposit = 0 };
let v2 = { var lock = false; var credit = 17; var deposit = 20 };
// its consolidation was underway when the canister was stopped
let v4 = { var lock = true; var credit = 5; var deposit = 8 };

// Deleted entries stay in the old trees with value `null`, also as inner nodes.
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
    unusable_deposit = { correct = false; sum = 6 };
  };
  depositManager = {
    totalConsolidated = 30;
    paused = true;
    totalCredited = 99;
    underwayFunds = 8;
  };
  creditManager = { pool = 4 };
  feeManager = { surcharge = 1; outstandingFees = 6 };
  ledger = { fee = 3 };
  withdrawalManager = { totalWithdrawn = 20; lockedFunds = 2 };
  allowanceManager = { totalCredited = 10 };
};

let handler = Migration.migrateStableDataV1(old, { ownPrincipal = Util.own(); triggerOnNotifications = true });
let ledger = MockLedger.MockLedger("migration");
let ctx = TokenHandlerContext.new(handler, ledger, func(_, _) {});

// all values are taken over
assert handler.ownPrincipal == Util.own();
assert handler.triggerOnNotifications;
assert not handler.isFrozen();
assert handler.notificationsOnPause();
assert (handler.userCredit(withCredit), handler.userCredit(withDeposit), handler.userCredit(underway)) == (5, 17, 5);
assert (handler.trackedDeposit(withCredit), handler.trackedDeposit(withDeposit), handler.trackedDeposit(underway)) == (?0, ?20, null);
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
  flow = { consolidated = 30; withdrawn = 20 };
  credit = { total = 36; pool = 9 };
  users = { queued = 2; locked = 1; total = 3 };
  depositManager = {
    paused = true;
    totalConsolidated = 30;
    totalCredited = 99;
    funds = { deposited = 28; underway = 8; queued = 20 };
  };
  withdrawalManager = { totalWithdrawn = 20; lockedFunds = 2 };
  feeManager = { ledger = 3; deposit = 4; surcharge = 1; outstandingFees = 6 };
};
assert handler.assertInvariant(ctx);

// The migrated handler works. Calls that were underway are resolved by the administrator.
assert handler.unresolvedConsolidations() == [(underway, 8)];
assert handler.unresolvedWithdrawals() == [(0, { p = null; to = Util.main(); creditAmount = 2; withdrawn = 2 })];
assert handler.resolveConsolidation(underway, null, ctx);
// a new withdrawal with an unknown outcome does not replace the old one
ignore ledger.transfer_.stage_unlocked(null);
try {
  ignore await* handler.withdrawFromCredit(withCredit, external, 5, null, ctx);
} catch _ {};
assert handler.unresolvedWithdrawals().size() == 2;
assert handler.resolveWithdrawal(1, false, ctx);
assert handler.resolveWithdrawal(0, true, ctx);
assert not handler.resolveWithdrawal(0, true, ctx);
assert handler.trackedDeposit(underway) == ?8;
ignore ledger.transfer_.stage_unlocked(?#Ok 1);
ignore ledger.transfer_.stage_unlocked(?#Ok 2);
await* handler.trigger(5, ctx);
assert handler.state().balance.deposited == 0;
assert handler.state().users == { queued = 0; locked = 0; total = 3 };
ignore ledger.transfer_.stage_unlocked(?#Ok 3);
assert (await* handler.withdrawFromCredit(withDeposit, external, 17, null, ctx)) == #ok(3, 13);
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
  let stuck = { var lock = true; var credit = 0; var deposit = 0 };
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
      feeManager = { surcharge = 1; outstandingFees = 0 };
      withdrawalManager = { totalWithdrawn = 20; lockedFunds = 0 };
    },
    { ownPrincipal = Util.own(); triggerOnNotifications = false },
  );
  let ctx = TokenHandlerContext.new(handler, ledger, func(_, _) {});
  assert handler.unresolvedWithdrawals() == [];
  assert handler.unresolvedConsolidations() == [(withCredit, 0)];
  assert handler.resolveConsolidation(withCredit, null, ctx);
  assert handler.trackedDeposit(withCredit) == ?0;
  assert handler.state().users.total == 0;
  assert not handler.isFrozen();
};
