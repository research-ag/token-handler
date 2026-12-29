// Transfers of deposits to the main account: trigger, triggerOnNotifications, resolveTransfer.
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import TokenHandler "../src";
import ICRC1 "../src/internal/icrc1-api";
import Util "util/common";

/// A user.
let user1 = Principal.fromBlob("1");
/// Another user.
let user2 = Principal.fromBlob("2");
/// A third user.
let user3 = Principal.fromBlob("3");

// Fee changes and concurrent calls of `trigger`.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "trigger";
    fee = 3;
    surcharge = 2;
  });

  // increase fee while deposit is being consolidated (implicitly)
  // scenario 1: old_ledger_fee < deposit <= new_ledger_fee
  // consolidation should fail
  ignore ledger.balance_.stage_unlocked(?10);
  assert (await* handler.notify(user1, ctx)) == ?(10, 5);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 5;
      depositInc = 10;
      ledgerFee = 3;
      surcharge = 2;
    },
  ]);
  assert state() == (10, 0, 1);
  ignore ledger.transfer_.stage_unlocked(?#Err(#BadFee { expected_fee = 10 }));
  await* handler.trigger(1, ctx);
  assert handler.userCredit(user1) == 5; // credit has not been corrected after consolidation
  assert state() == (10, 0, 1);
  assert journal.hasEvents([
    #feeUpdated({
      new = 10;
      old = 3;
      delta = 7;
    }),
  ]);

  // increase fee while deposit is being consolidated (implicitly)
  // scenario 2: old_ledger_fee < new_ledger_fee < deposit
  // consolidation should fail
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1, ctx)) == ?(10, 10);
  assert journal.hasEvents([
    #depositInc(10),
  ]);
  assert state() == (20, 0, 1);
  ignore ledger.transfer_.stage_unlocked(?#Err(#BadFee { expected_fee = 15 }));
  await* handler.trigger(1, ctx);
  assert handler.userCredit(user1) == 15; // credit has not been corrected after consolidation
  assert state() == (20, 0, 1); // consolidation failed without updated deposit
  assert journal.hasEvents([
    #feeUpdated({
      new = 15;
      old = 10;
      delta = 5;
    }),
  ]);

  // increase fee while deposit is being consolidated (explicitly)
  // scenario 1: old_ledger_fee < deposit <= new_ledger_fee
  // consolidation should fail, the credit should not change

  assert handler.debitUser(user1, 12, ctx);
  assert journal.hasEvents([
    #debited(12),
  ]);

  assert handler.userCredit(user1) == 3; // initial credit
  assert journal.hasEvents([]);
  assert state() == (20, 0, 1);
  ignore ledger.transfer_.stage_unlocked(?#Err(#BadFee { expected_fee = 100 }));
  ignore ledger.fee_.stage_unlocked(?100);
  let f1 = async { await* handler.trigger(1, ctx) };
  ignore await* handler.fetchFee(ctx);
  assert journal.hasEvents([
    #feeUpdated({
      new = 100;
      old = 15;
      delta = 85;
    }),
  ]);
  await f1;
  assert handler.userCredit(user1) == 3; // credit has not been corrected
  assert state() == (20, 0, 1); // consolidation failed without deposit reset
  assert journal.hasEvents([]);

  // increase fee while deposit is being consolidated (explicitly)
  // scenario 2: old_fee < new_fee < deposit
  // consolidation should fail, deposit and credit should not change
  ignore ledger.fee_.stage_unlocked(?5);
  ignore await* handler.fetchFee(ctx);
  assert journal.hasEvents([
    #feeUpdated({
      new = 5;
      old = 100;
      delta = -95;
    }),
  ]);

  assert state() == (20, 0, 1);
  ignore ledger.transfer_.stage_unlocked(?#Err(#BadFee { expected_fee = 6 }));
  ignore ledger.fee_.stage_unlocked(?6);
  let f2 = async { await* handler.trigger(1, ctx) };
  ignore await* handler.fetchFee(ctx);
  assert journal.hasEvents([
    #feeUpdated({
      new = 6;
      old = 5;
      delta = 1;
    }),
  ]);
  await f2;
  assert state() == (20, 0, 1); // consolidation failed, deposit unchanged
  assert handler.userCredit(user1) == 3; // credit has not been corrected
  assert journal.hasEvents([]);

  // only 1 consolidation process can be triggered for same user at same time
  // consolidation with deposit > fee should be successful
  //
  // We are only staging one transfer response, despite two trigger calls below.
  // We are thereby asserting that only the first trigger call will call transfer().
  ignore ledger.transfer_.stage_unlocked(?#Ok 42);
  let f3 = async { await* handler.trigger(1, ctx) };
  let f4 = async { await* handler.trigger(1, ctx) };
  await f3;
  await f4;
  assert handler.userCredit(user1) == 3; // credit unchanged
  assert state() == (0, 14, 0); // consolidation successful
  assert journal.hasEvents([
    #consolidated({
      credited = 14;
      deducted = 20;
      fee = 6;
    }),
  ]);

  done();
};

// With triggerOnNotifications the consolidation starts after the notification.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "trigger on notifications";
    fee = 5;
    surcharge = 2;
    triggerOnNotifications = true;
  });

  // notify with balance > fee
  ignore ledger.balance_.stage_unlocked(?8);
  let i = ledger.transfer_.stage_unlocked(?#Ok 42);
  assert (await* handler.notify(user1, ctx)) == ?(8, 1);
  assert state() == (8, 0, 1);
  assert journal.hasEvents([
    #newDeposit({
      creditInc = 1;
      depositInc = 8;
      ledgerFee = 5;
      surcharge = 2;
    }),
  ]);

  // Wait until the ledger has responded
  await* ledger.transfer_.wait(i, #responded);

  assert state() == (0, 3, 0); // consolidation successful
  await async (); // the event is logged after the self-call has returned
  assert journal.hasEvents([
    #consolidated({
      credited = 3;
      deducted = 8;
      fee = 5;
    }),
  ]);

  done();
};

// The ledger rejects the call: the outcome is unknown. The user stays locked
// until the administrator has found out what happened.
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
    fee = 5;
    surcharge = 1;
  });

  // nothing to resolve: no transfer yet, or the user is locked by a notification
  assert not handler.resolveTransfer(0, false, ctx);
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1, ctx)) == ?(20, 14);
  let i = ledger.balance_.stage(?20);
  let f = async { await* handler.notify(user1, ctx) };
  await* ledger.balance_.wait(i, #called);
  assert handler.trackedDeposit(user1) == null;
  assert not handler.resolveTransfer(0, false, ctx);
  assert not handler.resolveTransfer(0, true, ctx);
  assert handler.unresolvedTransfers() == [];
  ledger.balance_.release(i);
  assert (await f) == ?(0, 0);
  assert journal.hasEvents([#newDeposit({
    creditInc = 14;
    depositInc = 20;
    ledgerFee = 5;
    surcharge = 1;
  })]);

  /// Makes a consolidation with an unknown outcome and checks that the user stays locked.
  /// `id` is the id of the transfer, and also the number of the ledger transfer in this test.
  func triggerUnknown(id : Nat) : async* () {
    ignore ledger.transfer_.stage_unlocked(null);
    await* handler.trigger(1, ctx);
    assert handler.trackedDeposit(user1) == null;
    assert state() == (20, 0, 1);
    assert handler.state().balance.underway == 20;
    assert Util.unresolved(handler) == [(id, #consolidation {
      p = user1;
      deposit = 20;
    })];
    assert journal.hasEvents([
      #error("Consolidation outcome unknown: " # debug_show {
        id;
        p = user1;
        deposit = 20;
        fee = 5;
        message = "Response rejected. Method name: unknown outcome transfer. Index: "
        # id.toText()
        # ".";
      }),
    ]);
  };

  // not executed: the deposit is queued again
  await* triggerUnknown(0);
  assert (await* handler.notify(user1, ctx)) == null; // locked
  await* handler.trigger(1, ctx); // not picked again
  assert handler.resolveTransfer(0, false, ctx);
  assert handler.trackedDeposit(user1) == ?20;
  assert handler.state().balance.underway == 0;
  assert state() == (20, 0, 1);
  let kind = #consolidation {
    p = user1;
    deposit = 20;
  };
  assert journal.hasEvents([#transferSettled {
    id = 0;
    kind;
    executed = false;
    by = #administrator;
  }]);

  // executed
  await* triggerUnknown(1);
  assert not handler.resolveTransfer(0, true, ctx); // was already settled
  assert not handler.resolveTransfer(2, true, ctx);
  assert handler.resolveTransfer(1, true, ctx);
  assert handler.trackedDeposit(user1) == ?0;
  assert state() == (0, 15, 0);
  assert handler.userCredit(user1) == 14;
  assert handler.handlerCredit() == 1;
  assert journal.hasEvents([#consolidated({
    credited = 15;
    deducted = 20;
    fee = 5;
  }), #transferSettled {
    id = 1;
    kind;
    executed = true;
    by = #administrator;
  }]);
  assert not handler.resolveTransfer(1, true, ctx);
  assert handler.unresolvedTransfers() == [];

  // a consolidation that is in flight cannot be settled
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1, ctx)) == ?(20, 14);
  let j = ledger.transfer_.stage(?#Ok 1);
  let g = async { await* handler.trigger(1, ctx) };
  await* ledger.transfer_.wait(j, #called);
  assert handler.unresolvedTransfers() == [];
  assert not handler.resolveTransfer(2, false, ctx);
  assert not handler.resolveTransfer(2, true, ctx);
  assert handler.trackedDeposit(user1) == null;
  ledger.transfer_.release(j);
  await g;
  assert handler.trackedDeposit(user1) == ?0;
  assert not handler.resolveTransfer(2, false, ctx);
  assert journal.hasEvents([
    #newDeposit({
      creditInc = 14;
      depositInc = 20;
      ledgerFee = 5;
      surcharge = 1;
    }),
    #consolidated({
      credited = 15;
      deducted = 20;
      fee = 5;
    }),
  ]);

  done();
};

// After a BadFee response the same deposit is tried again with the new fee.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "retry with new fee";
    fee = 5;
  });
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1, ctx)) == ?(20, 15);
  ignore ledger.transfer_.stage_unlocked(?#Err(#BadFee { expected_fee = 7 }));
  ignore ledger.transfer_.stage_unlocked(?#Ok 1);
  await* handler.trigger(2, ctx);
  let ?request = ledger.lastTransfer() else Runtime.trap("no request");
  assert ({ request with created_at_time = null }) == {
    from_subaccount = ?TokenHandler.toSubaccount(user1);
    to = Util.main();
    amount = 13;
    fee = ?7;
    memo = ?("token-handler:1" : Blob);
    created_at_time = null;
  };
  assert state() == (0, 13, 0);
  assert handler.userCredit(user1) == 15;
  assert handler.handlerCredit() == -2; // the pool pays the higher fee
  assert journal.hasEvents([
    #newDeposit({
      creditInc = 15;
      depositInc = 20;
      ledgerFee = 5;
      surcharge = 0;
    }),
    #feeUpdated({
      new = 7;
      old = 5;
      delta = 2;
    }),
    #consolidated({
      credited = 13;
      deducted = 20;
      fee = 7;
    }),
  ]);
  done();
};

// A deposit that the ledger refuses to transfer does not block smaller deposits. It does not freeze
// the handler either, unless the account has less tokens than the tracked deposit.
for (
error in (
  [
    #TemporarilyUnavailable,
    // some ledgers check the balance with their current fee before they check the fee
    #InsufficientFunds { balance = 1000 },
    #InsufficientFunds { balance = 1001 },
  ] : [ICRC1.TransferError]
).values()
) {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "refused deposit";
    fee = 1;
  });
  ignore ledger.balance_.stage_unlocked(?1000);
  ignore await* handler.notify(user1, ctx);
  ignore ledger.balance_.stage_unlocked(?500);
  ignore await* handler.notify(user2, ctx);
  ignore ledger.transfer_.stage_unlocked(?#Err error);
  ignore ledger.transfer_.stage_unlocked(?#Ok 1);
  await* handler.trigger(3, ctx);
  assert handler.trackedDeposit(user1) == ?1000;
  assert handler.trackedDeposit(user2) == ?0;
  assert state() == (1000, 499, 1);
  assert handler.state().users.locked == 0;
  assert journal.matchesBooks();
  done();
};

// Order and number of the consolidations of several users.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "several users";
    fee = 5;
  });

  // user1 notify with balance > fee
  ignore ledger.balance_.stage_unlocked(?6);
  assert (await* handler.notify(user1, ctx)) == ?(6, 1);
  assert state() == (6, 0, 1);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 1;
      depositInc = 6;
      ledgerFee = 5;
      surcharge = 0;
    },
  ]);

  // user2 notify with balance > fee
  ignore ledger.balance_.stage_unlocked(?10);
  assert (await* handler.notify(user2, ctx)) == ?(10, 5);
  assert state() == (16, 0, 2);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 5;
      depositInc = 10;
      ledgerFee = 5;
      surcharge = 0;
    },
  ]);

  // trigger only 1 consolidation (the maximum one)
  do {
    let i = ledger.transfer_.stage_unlocked(?(#Ok 0));
    await* handler.trigger(1, ctx);
    assert ledger.transfer_.state(i) == #responded;
    assert state() == (6, 5, 1); // user2 funds consolidated
    assert journal.hasEvents([
      #consolidated({
        credited = 5;
        deducted = 10;
        fee = 5;
      }),
    ]);
  };

  // user2 notify again
  ignore ledger.balance_.stage_unlocked(?10);
  assert (await* handler.notify(user2, ctx)) == ?(10, 5);
  assert state() == (16, 5, 2);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 5;
      depositInc = 10;
      ledgerFee = 5;
      surcharge = 0;
    },
  ]);

  // trigger consolidation of all the deposits
  // n >= deposit_number
  do {
    let i = ledger.transfer_.stage_unlocked(?(#Ok 0));
    let j = ledger.transfer_.stage_unlocked(?(#Ok 0));
    await* handler.trigger(10, ctx);
    assert (ledger.transfer_.state(i), ledger.transfer_.state(j)) == (#responded, #responded);
    assert state() == (0, 11, 0); // all deposits consolidated
    assert journal.hasEvents([
      #consolidated({
        credited = 5;
        deducted = 10;
        fee = 5;
      }),
      #consolidated({
        credited = 1;
        deducted = 6;
        fee = 5;
      }),
    ]);
  };

  // user1 notify again
  ignore ledger.balance_.stage_unlocked(?6);
  assert (await* handler.notify(user1, ctx)) == ?(6, 1);
  assert state() == (6, 11, 1);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 1;
      depositInc = 6;
      ledgerFee = 5;
      surcharge = 0;
    },
  ]);

  // user2 notify again
  ignore ledger.balance_.stage_unlocked(?10);
  assert (await* handler.notify(user2, ctx)) == ?(10, 5);
  assert state() == (16, 11, 2);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 5;
      depositInc = 10;
      ledgerFee = 5;
      surcharge = 0;
    },
  ]);

  // user3 notify with balance > fee
  ignore ledger.balance_.stage_unlocked(?8);
  assert (await* handler.notify(user3, ctx)) == ?(8, 3);
  assert state() == (24, 11, 3);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 3;
      depositInc = 8;
      ledgerFee = 5;
      surcharge = 0;
    },
  ]);

  // trigger consolidation of all the deposits (n >= deposit_number)
  // with error calling the ledger on the 2nd deposit
  // so the consolidation loop must be stopped after attempting to consolidate the 2nd deposit
  do {
    let i = ledger.transfer_.stage_unlocked(?(#Ok 0));
    let j = ledger.transfer_.stage_unlocked(null);
    // there is no response for a third call, it would trap
    await* handler.trigger(10, ctx);
    assert (ledger.transfer_.state(i), ledger.transfer_.state(j)) == (#responded, #responded);
    assert state() == (14, 16, 2); // only user2 deposit consolidated
    assert journal.hasEvents([
      #consolidated({
        credited = 5;
        deducted = 10;
        fee = 5;
      }),
      #error("Consolidation outcome unknown: " # debug_show {
        id = 4;
        p = user3;
        deposit = 8;
        fee = 5;
        message = "Response rejected. Method name: several users transfer. Index: "
        # debug_show j
        # ".";
      }),
    ]);
  };

  done();
};

// Ledger fee changes while a successful consolidation is underway.
// The transfer was made with the old fee, but the fee reserved for the deposit
// has already been adjusted to the new fee. The difference goes back to the handler pool.
do {
  let {
    handler;
    ctx;
    journal;
    ledger;
    state;
    done;
  } = await* Util.setup({
    Util.defaults with name = "fee change during consolidation";
    fee = 5;
  });

  // scenario 1: fee decreases
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1, ctx)) == ?(20, 15);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 15;
      depositInc = 20;
      ledgerFee = 5;
      surcharge = 0;
    },
  ]);
  do {
    let i = ledger.transfer_.stage(?#Ok 42);
    let f = async { await* handler.trigger(1, ctx) };
    await* ledger.transfer_.wait(i, #called);
    ignore ledger.fee_.stage_unlocked(?3);
    ignore await* handler.fetchFee(ctx);
    assert journal.hasEvents([
      #feeUpdated({
        new = 3;
        old = 5;
        delta = -2;
      }),
    ]);
    assert handler.handlerCredit() == 2;
    ledger.transfer_.release(i);
    await f;
  };
  assert state() == (0, 15, 0);
  assert handler.state().feeManager.outstandingFees == 0;
  assert handler.handlerCredit() == 0;
  assert handler.state().users.locked == 0;
  assert journal.hasEvents([
    #consolidated({
      credited = 15;
      deducted = 20;
      fee = 5;
    }),
  ]);

  // scenario 2: fee increases
  ignore ledger.balance_.stage_unlocked(?20);
  assert (await* handler.notify(user1, ctx)) == ?(20, 17);
  assert journal.hasEvents([
    #newDeposit {
      creditInc = 17;
      depositInc = 20;
      ledgerFee = 3;
      surcharge = 0;
    },
  ]);
  do {
    let i = ledger.transfer_.stage(?#Ok 42);
    let f = async { await* handler.trigger(1, ctx) };
    await* ledger.transfer_.wait(i, #called);
    ignore ledger.fee_.stage_unlocked(?4);
    ignore await* handler.fetchFee(ctx);
    assert journal.hasEvents([
      #feeUpdated({
        new = 4;
        old = 3;
        delta = 1;
      }),
    ]);
    assert handler.handlerCredit() == -1;
    ledger.transfer_.release(i);
    await f;
  };
  assert state() == (0, 32, 0);
  assert handler.state().feeManager.outstandingFees == 0;
  assert handler.handlerCredit() == 0;
  assert handler.state().users.locked == 0;
  assert journal.hasEvents([
    #consolidated({
      credited = 17;
      deducted = 20;
      fee = 3;
    }),
  ]);

  done();
};
