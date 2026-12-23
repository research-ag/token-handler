import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import TokenHandler "../src";
import MockLedger "util/mock_ledger";
import Sim "util/sim_ledger";
import Util "util/common";

let own = Principal.fromBlob("");
let user1 = Principal.fromBlob("1");
let user2 = Principal.fromBlob("2");
let out = { owner = Principal.fromBlob("o"); subaccount = null : ?Blob };

func settle() : async* () {
  for (_ in [1, 2, 3, 4, 5, 6, 7, 8].values()) await async {};
};

// An account of the service is not accepted as the source of an allowance deposit.
for (triggerOnNotifications in [false, true].values()) {
  let ledger = Sim.Sim(own, 1);
  let (handler, ctx, _, _) = Util.createHandler(ledger, triggerOnNotifications);
  ignore await* handler.fetchFee(ctx);
  ledger.mint(ledger.dep(user2), 1001);
  ignore await* handler.notify(user2, ctx);
  await* handler.trigger(1, ctx);
  await* settle();

  ledger.mint(ledger.dep(user1), 1001);
  let n = async { await* handler.notify(user1, ctx) };
  let d = async {
    await* handler.depositFromAllowance(user1, ledger.dep(user1), 999, null, ctx);
  };
  assert (await n) == ?(1001, 1000);
  let #err(#GenericError _) = await d else Runtime.trap("#GenericError expected");
  let #err(#GenericError _) = await* handler.depositFromAllowance(user1, ledger.main(), 999, null, ctx) else Runtime.trap("#GenericError expected");
  await* handler.trigger(1, ctx);
  await* settle();
  assert handler.userCredit(user1) == 1000;
  assert ledger.get(ledger.main()) == 2000;
  assert not handler.isFrozen();
};

// A withdrawal to the minting account needs fee 0. This must not change the tracked ledger fee.
do {
  let ledger = Sim.Sim(own, 10);
  let (handler, ctx, _, _) = Util.createHandler(ledger, false);
  ignore await* handler.fetchFee(ctx);
  ledger.mint(ledger.dep(user1), 100);
  assert (await* handler.notify(user1, ctx)) == ?(100, 90);
  await* handler.trigger(1, ctx);
  let #err(#GenericError _) = await* handler.withdrawFromCredit(user1, ledger.minting, 50, null, ctx) else Runtime.trap("#GenericError expected");
  assert handler.ledgerFee() == 10;
  assert handler.userCredit(user1) == 90;

  // a real fee change is still detected
  ledger.feeNow := 20;
  assert (await* handler.withdrawFromCredit(user1, out, 50, null, ctx)) == #err(#BadFee { expected_fee = 20 });
  assert handler.ledgerFee() == 20;
  assert (await* handler.withdrawFromCredit(user1, out, 50, null, ctx)) == #ok(7, 30);

  // malformed subaccounts do not reach the ledger
  let bad = { owner = user1; subaccount = ?Text.encodeUtf8("short") };
  let #err(#GenericError _) = await* handler.withdrawFromCredit(user1, bad, 30, null, ctx) else Runtime.trap("#GenericError expected");
  let #err(#GenericError _) = await* handler.depositFromAllowance(user1, bad, 30, null, ctx) else Runtime.trap("#GenericError expected");
  assert handler.userCredit(user1) == 40;
};

// A deposit that decreases to a value below the fee freezes the handler. It can be unfrozen.
do {
  let ledger = MockLedger.MockLedger(false, "decrease");
  let (handler, ctx, _, _) = Util.createHandler(ledger, false);
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1, ctx)) == ?(20, 20);
  ignore ledger.balance_.stage_unlocked(?0);
  assert (await* handler.notify(user1, ctx)) == null;
  assert handler.isFrozen();
  assert handler.unfreeze(ctx);
  assert not handler.isFrozen();
  // books that do not match freeze it again
  handler.depositManager.totalConsolidated += 1;
  assert not handler.unfreeze(ctx);
  assert handler.isFrozen();
};

// The ledger fee rises and nearly all credit is withdrawn: assets are negative, which is not an error.
do {
  let ledger = MockLedger.MockLedger(false, "negative assets");
  let (handler, ctx, _, _) = Util.createHandler(ledger, false);
  ignore ledger.fee_.stage_unlocked(?1);
  ignore await* handler.fetchFee(ctx);
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1, ctx)) == ?(20, 19);
  ignore ledger.fee_.stage_unlocked(?10);
  ignore await* handler.fetchFee(ctx);
  assert handler.handlerCredit() == -9;
  ignore ledger.transfer_.stage_unlocked(?#Ok 1);
  await* handler.trigger(1, ctx);
  ignore ledger.transfer_.stage_unlocked(?#Err(#InsufficientFunds { balance = 10 }));
  assert (await* handler.withdrawFromCredit(user1, out, 19, null, ctx)) == #err(#InsufficientFunds { balance = 10 });
  assert handler.userCredit(user1) == 19;
  assert not handler.isFrozen();
};

// Tokens sent directly to the main account are withdrawn before the consolidation: state() must not trap.
do {
  let ledger = Sim.Sim(own, 1);
  let (handler, ctx, _, _) = Util.createHandler(ledger, false);
  ignore await* handler.fetchFee(ctx);
  ledger.mint(ledger.dep(user1), 100);
  ignore await* handler.notify(user1, ctx);
  ledger.mint(ledger.main(), 50);
  assert (await* handler.withdrawFromCredit(user1, out, 50, null, ctx)) == #ok(7, 49);
  assert handler.state().balance.consolidated == 0;
};

// A deposit that the ledger refuses to transfer does not block smaller deposits.
do {
  let ledger = Sim.Sim(own, 1);
  let (handler, ctx, _, _) = Util.createHandler(ledger, false);
  ignore await* handler.fetchFee(ctx);
  ledger.mint(ledger.dep(user1), 1000);
  ignore await* handler.notify(user1, ctx);
  ledger.mint(ledger.dep(user2), 500);
  ignore await* handler.notify(user2, ctx);
  ledger.set(ledger.dep(user1), 0);
  await* handler.trigger(3, ctx);
  assert ledger.get(ledger.dep(user2)) == 0;
  assert handler.trackedDeposit(user1) == ?1000;
  assert handler.trackedDeposit(user2) == ?0;
  assert handler.state().users.locked == 0;
};

// No transfers are made when the books do not match.
do {
  let ledger = Sim.Sim(own, 1);
  let (handler, ctx, _, _) = Util.createHandler(ledger, false);
  ignore await* handler.fetchFee(ctx);
  ledger.mint(ledger.dep(user1), 1000);
  ignore await* handler.notify(user1, ctx);
  handler.depositManager.totalConsolidated += 1;
  await* handler.trigger(2, ctx);
  assert handler.isFrozen();
  assert ledger.get(ledger.dep(user1)) == 1000;
};
