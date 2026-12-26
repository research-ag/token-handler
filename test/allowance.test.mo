import Principal "mo:core/Principal";

import TokenHandler "../src";
import MockLedger "util/mock_ledger";
import Util "util/common";

let DEBUG = false;
let user1 = Principal.fromBlob("1");
let user2 = Principal.fromBlob("2");
let user1_account = { owner = user1; subaccount = null };
let user2_account = { owner = user2; subaccount = null };

do {
  let mock_ledger = MockLedger.MockLedger(DEBUG, "");
  let (handler, ctx, journal, state) = Util.createHandler(mock_ledger, false);

  // update fee first time
  ignore mock_ledger.fee_.stage_unlocked(?3);
  ignore await* handler.fetchFee(ctx);
  assert handler.ledgerFee() == 3;
  assert journal.hasEvents([
    #feeUpdated({ new = 3; old = 0; delta = 0 }),
  ]);

  // update surcharge
  handler.setSurcharge(2, ctx);
  assert handler.surcharge() == 2;
  assert journal.hasEvents([
    #surchargeUpdated({ new = 2; old = 0 }),
  ]);

  // deposit via allowance < amount + fee
  ignore mock_ledger.transfer_from_.stage_unlocked(?#Err(#InsufficientAllowance({ allowance = 8 })));
  assert (await* handler.depositFromAllowance(user1, user1_account, 4, null, ctx)) == #err(#InsufficientAllowance({ allowance = 8 }));
  assert state() == (0, 0, 0);
  assert journal.hasEvents([]);

  // deposit via allowance >= amount + fee
  ignore mock_ledger.transfer_from_.stage_unlocked(?#Ok 42);
  assert (await* handler.depositFromAllowance(user1, user1_account, 3, null, ctx)) == #ok(3, 42);
  assert handler.userCredit(user1) == 3;
  assert handler.state().credit == { pool = 2; total = 5 };
  assert journal.hasEvents([
    #allowanceDrawn { amount = 5; credited = 3; surcharge = 2 },
  ]);

  // deposit from allowance >= amount
  // caller principal != account owner
  ignore mock_ledger.transfer_from_.stage_unlocked(?#Ok 42);
  assert (await* handler.depositFromAllowance(user1, user2_account, 7, null, ctx)) == #ok(7, 42);
  assert handler.userCredit(user1) == 10;
  assert handler.state().credit == { pool = 4; total = 14 };
  assert journal.hasEvents([
    #allowanceDrawn { amount = 9; credited = 7; surcharge = 2 },
  ]);

  // deposit via allowance with fee expectation
  // expected_fee != allowance fee
  // not staging a response to assert that no call is happening
  // allowance fee = 5
  assert (await* handler.depositFromAllowance(user1, user1_account, 2, ?100, ctx)) == #err(#BadFee({ expected_fee = 5 }));
  assert handler.userCredit(user1) == 10; // not changed
  assert handler.state().credit == { pool = 4; total = 14 }; // not changed
  assert journal.hasEvents([]);

  assert not handler.isFrozen();
};

// Withdraw credit that was deposited via allowance (no consolidation involved).
// state() must not trap: funds drawn from allowances count towards the main account balance.
do {
  let mock_ledger = MockLedger.MockLedger(DEBUG, "allowance withdrawal");
  let (handler, ctx, journal, state) = Util.createHandler(mock_ledger, false);

  ignore mock_ledger.transfer_from_.stage_unlocked(?#Ok 42);
  assert (await* handler.depositFromAllowance(user1, user1_account, 10, null, ctx)) == #ok(10, 42);
  assert state() == (0, 10, 0);
  assert journal.hasEvents([
    #allowanceDrawn { amount = 10; credited = 10; surcharge = 0 },
  ]);

  ignore mock_ledger.transfer_.stage_unlocked(?#Ok 43);
  assert (await* handler.withdrawFromCredit(user1, user2_account, 10, null, ctx)) == #ok(43, 10);
  assert handler.userCredit(user1) == 0;
  assert state() == (0, 0, 0);
  assert handler.state().flow == { consolidated = 0; withdrawn = 10 };
  assert journal.hasEvents([
    #locked(10),
    #withdraw({ to = user2_account; amount = 10; withdrawn = 10; surcharge = 0 }),
  ]);

  assert not handler.isFrozen();
};

// The ledger reports a changed fee while drawing from the allowance.
// The returned expected_fee must be the allowance fee (ledger fee + surcharge), not the bare ledger fee.
do {
  let mock_ledger = MockLedger.MockLedger(DEBUG, "allowance bad fee");
  let (handler, ctx, journal, state) = Util.createHandler(mock_ledger, false);

  ignore mock_ledger.fee_.stage_unlocked(?3);
  ignore await* handler.fetchFee(ctx);
  handler.setSurcharge(2, ctx);
  assert journal.hasEvents([
    #feeUpdated({ new = 3; old = 0; delta = 0 }),
    #surchargeUpdated({ new = 2; old = 0 }),
  ]);

  ignore mock_ledger.transfer_from_.stage_unlocked(?#Err(#BadFee { expected_fee = 4 }));
  ignore mock_ledger.fee_.stage_unlocked(?4); // the handler asks the ledger for its fee
  assert (await* handler.depositFromAllowance(user1, user1_account, 10, ?5, ctx)) == #err(#BadFee { expected_fee = 6 });
  assert handler.fee(#allowance) == 6;
  assert handler.userCredit(user1) == 0;
  assert state() == (0, 0, 0);
  assert journal.hasEvents([
    #feeUpdated({ new = 4; old = 3; delta = 0 }),
  ]);

  assert not handler.isFrozen();
};
