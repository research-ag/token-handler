import Principal "mo:base/Principal";

import MockLedger "util/mock_ledger";
import Util "util/common";

let DEBUG = false;
let user1 = Principal.fromBlob("1");
let user2 = Principal.fromBlob("2");
let user2_account = { owner = user2; subaccount = null };

// share/unshare round trip
do {
  let mock_ledger = MockLedger.MockLedger(DEBUG, "upgrade");
  let (handler, _, _) = Util.createHandler(mock_ledger, false);

  ignore mock_ledger.fee_.stage_unlocked(?3);
  ignore await* handler.fetchFee();
  handler.setSurcharge(2);
  handler.pauseNotifications();
  handler.unpauseNotifications();

  // queued deposit of user1
  ignore mock_ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1)) == ?(20, 15);
  // consolidated deposit of user2
  ignore mock_ledger.balance_.stage_unlocked(?10);
  assert (await* handler.notify(user2)) == ?(10, 5);
  ignore mock_ledger.balance_.stage_unlocked(?30);
  assert (await* handler.notify(user2)) == ?(20, 20);
  ignore mock_ledger.transfer_.stage_unlocked(? #Ok 0);
  await* handler.trigger(1);
  // allowance deposit, withdrawal and pool credit
  ignore mock_ledger.transfer_from_.stage_unlocked(? #Ok 1);
  assert (await* handler.depositFromAllowance(user2, user2_account, 7, null)) == #ok(7, 1);
  ignore mock_ledger.transfer_.stage_unlocked(? #Ok 2);
  assert (await* handler.withdrawFromCredit(user2, user2_account, 10, null)) == #ok(2, 5);
  assert handler.debitUser(user2, 4);
  assert handler.assertInvariant();

  let (handler2, _, _) = Util.createHandler(mock_ledger, false);
  handler2.unshare(handler.share());

  assert handler2.state() == handler.state();
  assert handler2.ledgerFee() == 3;
  assert handler2.surcharge() == 2;
  assert handler2.userCredit(user1) == 15;
  assert handler2.userCredit(user2) == handler.userCredit(user2);
  assert handler2.poolCredit() == 4;
  assert handler2.handlerCredit() == handler.handlerCredit();
  assert handler2.trackedDeposit(user1) == ?20;
  assert handler2.assertInvariant();

  // the restored handler keeps working
  ignore mock_ledger.transfer_.stage_unlocked(? #Ok 3);
  await* handler2.trigger(1);
  assert handler2.trackedDeposit(user1) == ?0;
  assert handler2.state().balance.deposited == 0;
  assert handler2.state().feeManager.outstandingFees == 0;
  assert handler2.assertInvariant();
  assert not handler2.isFrozen();
};
