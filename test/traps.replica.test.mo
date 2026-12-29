// Traps and rejects that need real Wasm: the interpreter stops at the first trap and never runs
// `finally`, and it cannot produce rejects of the system.
import Array "mo:core/Array";
import Error "mo:core/Error";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Time "mo:core/Time";

import TokenHandler "../src";
import TokenHandlerContext "../src/TokenHandlerContext";
import ICRC1 "../src/internal/icrc1-api";

/// The ledger functions are methods of this actor. `run` is called through a message so that its
/// traps are contained.
actor Test {
  /// The operations that `run` can execute.
  type Operation = {
    #notify;
    #trigger;
    #withdraw;
    #withdrawFromPool;
    /// Withdraws, then the code of the application traps.
    #withdrawAndTrap;
    #allowance;
    #fetchFee;
    #creditUser;
    #debitUser;
    #pause;
    #unpause;
    /// Sends the first unresolved transfer again.
    #retry;
  };

  /// The user of all operations.
  let user = Principal.fromBlob("\01");
  /// Destination of all withdrawals and source of all allowance deposits.
  let external : ICRC1.Account = {
    owner = Principal.fromBlob("\02");
    subaccount = null;
  };
  /// True if the log function shall trap.
  var trapOnLog = false;
  /// True if the ledger shall reject transfers.
  var rejectTransfer = false;
  /// The fee of the ledger.
  var ledgerFee = 5;
  /// The latest event.
  var lastEvent : ?TokenHandler.LogEvent = null;
  /// Number of calls that the ledger received.
  var ledgerCalls = 0;

  /// The latest transfer that this ledger has received, as text.
  var lastRequest = "";
  /// The management canister. A call takes at least one round, so the clock advances.
  let ic = actor ("aaaaa-aa") : actor { raw_rand : () -> async Blob };

  /// Ledger function, see ICRC-1.
  public func fee() : async Nat {
    ledgerCalls += 1;
    ledgerFee;
  };
  /// Ledger function, see ICRC-1. Every account has 100 tokens.
  public func balance_of(_ : ICRC1.Account) : async Nat {
    ledgerCalls += 1;
    100;
  };
  /// Ledger function, see ICRC-1. Succeeds unless `rejectTransfer` is set.
  public func transfer(args : ICRC1.TransferArgs) : async ICRC1.TransferResult {
    ledgerCalls += 1;
    lastRequest := debug_show args;
    if (rejectTransfer) throw Error.reject("rejected by the ledger");
    #Ok 1;
  };
  /// Ledger function, see ICRC-2. Succeeds unless `rejectTransfer` is set.
  public func transfer_from(args : ICRC1.TransferFromArgs) : async ICRC1.TransferFromResult {
    ledgerCalls += 1;
    lastRequest := debug_show args;
    if (rejectTransfer) throw Error.reject("rejected by the ledger");
    #Ok 1;
  };

  /// The tested handler.
  let handler = TokenHandler.new({
    ownPrincipal = Principal.fromActor(Test);
    initialFee = 5;
    triggerOnNotifications = false;
  });
  /// Log function that traps if `trapOnLog` is set. It never traps for `#locked`, which is logged
  /// before the ledger call.
  func log(_ : Principal, e : TokenHandler.LogEvent) {
    lastEvent := ?e;
    switch e {
      case (#locked _) {};
      case _ if (trapOnLog) Runtime.trap("trap in log");
    };
  };
  /// Its context, with this actor as ledger.
  transient let ctx = TokenHandlerContext.new(handler, {
    fee;
    balance_of;
    transfer;
    transfer_from;
  }, log);
  /// Context for the same handler, but with a ledger that the system rejects all calls to.
  func ctxWithLedger(ledger : Text) : TokenHandler.TokenHandlerContext = TokenHandlerContext.new(
    handler,
    TokenHandler.buildLedgerApi(Principal.fromText(ledger)),
    log,
  );

  /// Runs one operation in its own message, so that a trap does not stop the test.
  public func run(op : Operation) : async () {
    switch op {
      case (#notify) ignore await* handler.notify(user, ctx);
      case (#trigger) await* handler.trigger(1, ctx);
      case (#withdraw) ignore await* handler.withdrawFromCredit(
        user,
        external,
        50,
        null,
        ctx,
      );
      case (#withdrawFromPool) ignore await* handler.withdrawFromPool(
        external,
        50,
        null,
        ctx,
      );
      case (#withdrawAndTrap) {
        try ignore await* handler.withdrawFromCredit(
          user,
          external,
          50,
          null,
          ctx,
        ) catch _ {};
        Runtime.trap("trap in the application");
      };
      case (#allowance) ignore await* handler.depositFromAllowance(
        user,
        external,
        7,
        null,
        ctx,
      );
      case (#fetchFee) ignore await* handler.fetchFee(ctx);
      case (#creditUser) ignore handler.creditUser(user, 1, ctx);
      case (#debitUser) ignore handler.debitUser(user, 1, ctx);
      case (#pause) handler.pauseNotifications();
      case (#unpause) handler.unpauseNotifications();
      case (#retry) ignore await* handler.retryTransfer(handler.unresolvedTransfers()[0].0, ctx);
    };
  };

  /// Returns true if the operation traps or throws an error.
  func traps(op : Operation) : async* Bool {
    try {
      await run(op);
      false;
    } catch _ true;
  };

  /// The same as `traps`, but the log function traps.
  func trapsInLog(op : Operation) : async* Bool {
    trapOnLog := true;
    let r = await* traps(op);
    trapOnLog := false;
    r;
  };

  /// A trap after the response of the ledger does not undo the bookkeeping.
  func testTrapsInLog() : async* () {
    assert await* trapsInLog(#notify);
    assert handler.state().users.locked == 0; // released by `finally`
    await run(#notify);
    assert handler.userCredit(user) == 95;

    assert await* trapsInLog(#trigger);
    let s = handler.state();
    assert (
      s.users.locked,
      s.balance.underway,
      s.balance.deposited,
      s.balance.consolidated,
    ) == (0, 0, 0, 95);

    assert await* trapsInLog(#withdraw);
    assert handler.userCredit(user) == 45;
    assert handler.withdrawalManager.lockedFunds == 0
      and handler.withdrawalManager.totalWithdrawn == 50;

    assert await* trapsInLog(#allowance);
    assert handler.userCredit(user) == 52;

    // the fee lock is released by `finally`, the next call goes to the ledger again
    ledgerFee := 6;
    assert await* trapsInLog(#fetchFee);
    assert (await* handler.fetchFee(ctx)) == ?6;
    assert handler.ledgerFee() == 6;
    assert handler.assertInvariant(ctx);
  };

  /// The outcome is unknown and the #error event is lost: the transfer can still be found and
  /// settled.
  func testUnknownOutcomes() : async* () {
    let credit = handler.userCredit(user);
    rejectTransfer := true;
    assert await* trapsInLog(#withdraw);
    assert handler.unresolvedTransfers().size() == 1;
    let (id, w) = unresolved()[0];
    assert w == #withdrawal {
      p = ?user;
      to = external;
      creditAmount = 50;
      withdrawn = 50;
    };
    assert handler.userCredit(user) == (credit - 50 : Nat);
    assert handler.resolveTransfer(
      id,
      false,
      ctx,
    ) and not handler.resolveTransfer(id, false, ctx);
    assert handler.userCredit(user) == credit;

    // the same if the application catches the error and traps afterwards
    assert await* traps(#withdrawAndTrap);
    assert unresolved() == [(id + 1, w)];
    assert handler.resolveTransfer(id + 1, false, ctx);
    assert handler.userCredit(user) == credit;

    await run(#notify);
    assert await* trapsInLog(#trigger);
    assert unresolved() == [(id + 2, #consolidation {
      p = user;
      deposit = 100;
    })];
    assert handler.trackedDeposit(user) == null;
    assert handler.resolveTransfer(
      id + 2,
      false,
      ctx,
    ) and not handler.resolveTransfer(id + 2, false, ctx);
    assert handler.trackedDeposit(user) == ?100;
    handler.resumeTransfers(); // this was the third unknown outcome

    let creditBefore = handler.userCredit(user);
    assert await* trapsInLog(#allowance);
    assert unresolved() == [(id + 3, #allowanceDeposit {
      p = user;
      source = external;
      creditAmount = 7;
      surcharge = 0;
    })];
    assert handler.userCredit(user) == creditBefore;
    assert handler.resolveTransfer(
      id + 3,
      true,
      ctx,
    ) and not handler.resolveTransfer(id + 3, true, ctx);
    assert handler.userCredit(user) == creditBefore + 7;

    // transfers with a known outcome are not stored
    rejectTransfer := false;
    assert await* trapsInLog(#allowance);
    assert await* trapsInLog(#withdraw);
    assert await* trapsInLog(#trigger);
    assert handler.unresolvedTransfers() == [];
    assert handler.assertInvariant(ctx);
  };

  /// A retry whose call does not reach the ledger proves nothing about the first call: the transfer
  /// stays unresolved and nothing is refunded. A trap after a successful retry does not undo the
  /// bookkeeping.
  func testRetries() : async* () {
    handler.allowRetries(true);
    await run(#notify);
    let #ok _ = await* handler.depositFromAllowance(
      user,
      external,
      100,
      null,
      ctx,
    ) else Runtime.trap("deposit");
    let credit = handler.userCredit(user);
    let withdrawn = handler.withdrawalManager.totalWithdrawn;
    for (op in ([#withdraw, #trigger, #allowance] : [Operation]).values()) {
      rejectTransfer := true;
      ignore await* traps(op);
      let list = handler.unresolvedTransfers();
      assert list.size() == 1;
      let (id, _) = list[0];
      let before = (handler.state(), handler.userCredit(user));

      let request = lastRequest;
      let start = Time.now();

      let ledgerCallsBefore = ledgerCalls;
      for (ledger in ["rrkah-fqaaa-aaaaa-aaaaq-cai", "aaaaa-aa"].values()) {
        let #err(#StillUnknown _) = await* handler.retryTransfer(
          id,
          ctxWithLedger(ledger),
        ) else Runtime.trap("not called");
        assert handler.unresolvedTransfers() == list;
      };
      await runWithFullQueue(#retry);
      assert handler.unresolvedTransfers() == list;
      assert ledgerCalls == ledgerCallsBefore;

      // The clock has advanced, but the request must be the same. The tests with a simulated ledger
      // cannot check this, because their clock stands still.
      while (Time.now() == start) ignore await ic.raw_rand();

      // rejected again, and the event is lost
      assert await* trapsInLog(#retry);
      assert ledgerCalls == ledgerCallsBefore + 1 and lastRequest == request;
      assert handler.unresolvedTransfers() == list;
      assert (handler.state(), handler.userCredit(user)) == before;

      rejectTransfer := false;
      assert await* trapsInLog(#retry);
      assert ledgerCalls == ledgerCallsBefore + 2 and lastRequest == request;
      assert handler.unresolvedTransfers() == [];
      assert handler.assertInvariant(ctx);
    };
    // each of them was booked once
    assert handler.withdrawalManager.totalWithdrawn == withdrawn + 50;
    assert handler.userCredit(user) + 50 == credit + 7;
    assert handler.trackedDeposit(user) == ?0;
    assert handler.state().withdrawalManager.lockedFunds == 0;

    // a retry transfers tokens, hence a frozen handler refuses it. It can still be settled by hand.
    rejectTransfer := true;
    assert await* traps(#withdraw);
    let list = handler.unresolvedTransfers();
    rejectTransfer := false;
    handler.isFrozen_ := true;
    assert await* traps(#retry);
    assert handler.unresolvedTransfers() == list;
    assert handler.resolveTransfer(list[0].0, false, ctx);
    assert handler.unfreeze(ctx);
  };

  /// Unknown outcomes are counted and a success ends the pause, also if the log function or the
  /// application traps. A test that does not reach the ledger does not use up the time for the
  /// test.
  func testPause() : async* () {
    handler.resumeTransfers();
    let credit = handler.userCredit(user);
    rejectTransfer := true;
    let start = Time.now();
    assert await* trapsInLog(#withdraw);
    assert await* traps(#withdrawAndTrap);
    assert not handler.transfersPaused();
    assert await* trapsInLog(#withdraw);
    assert handler.transfersPaused();
    let interval = 300_000_000_000;
    let nextTest = handler.transfers.nextTest;
    assert start + interval <= nextTest and nextTest <= Time.now() + interval;
    rejectTransfer := false;

    let ledgerCallsBefore = ledgerCalls;
    for (op in ([#withdraw, #allowance, #trigger] : [Operation]).values()) await run(op);
    assert ledgerCalls == ledgerCallsBefore;
    assert handler.unresolvedTransfers().size() == 3;

    handler.transfers.nextTest := Time.now();
    for (ledger in ["rrkah-fqaaa-aaaaa-aaaaq-cai", "aaaaa-aa"].values()) {
      assert (await* handler.withdrawFromCredit(
        user,
        external,
        50,
        null,
        ctxWithLedger(ledger),
      )) == #err(#CallIcrc1LedgerError);
    };
    await runWithFullQueue(#withdraw);
    assert handler.transfersPaused();
    assert await* trapsInLog(#withdraw);
    assert ledgerCalls == ledgerCallsBefore + 1;
    assert not handler.transfersPaused();

    for ((id, _) in handler.unresolvedTransfers().values()) assert handler.resolveTransfer(
      id,
      false,
      ctx,
    );
    assert handler.userCredit(user) + 50 == credit;
    assert handler.assertInvariant(ctx);
  };

  /// The call did not reach the ledger: nothing was moved, everything is as before.
  func testCleanRejects(ctxNoLedger : TokenHandler.TokenHandlerContext) : async* () {
    assert (await* handler.withdrawFromCredit(
      user,
      external,
      50,
      null,
      ctxNoLedger,
    )) == #err(#CallIcrc1LedgerError);
    assert lastEvent == ?#locked(-50);
    assert handler.userCredit(user) == 52;
    assert handler.debitUser(user, 20, ctx);
    assert (await* handler.withdrawFromPool(
      external,
      20,
      null,
      ctxNoLedger,
    )) == #err(#CallIcrc1LedgerError);
    assert handler.poolCredit() == 20;
    assert handler.creditUser(user, 20, ctx);
    assert handler.withdrawalManager.lockedFunds == 0;

    assert (await* handler.depositFromAllowance(
      user,
      external,
      7,
      null,
      ctxNoLedger,
    )) == #err(#CallIcrc1LedgerError);
    assert handler.userCredit(user) == 52;

    await run(#notify);
    await* handler.trigger(2, ctxNoLedger);
    assert handler.trackedDeposit(user) == ?100; // not locked, will be tried again
    assert handler.state().balance.underway == 0;
    // stops after the first failed call. The invariant is checked once in each round and once at
    // the end
    var checks = 0;
    await* handler.trigger(5, {
      ctxNoLedger with assertInvariant = func() : Bool {
        checks += 1;
        true;
      };
    });
    assert checks == 2;

    assert (await* handler.notify(user, ctxNoLedger)) == null;
    assert (await* handler.fetchFee(ctxNoLedger)) == null;
    assert handler.trackedDeposit(user) == ?100;

    // the deposit is consolidated when the ledger works again
    await run(#trigger);
    assert handler.trackedDeposit(user) == ?0;
    assert handler.debitUser(user, handler.userCredit(user) - 52, ctx);
    ignore await* handler.withdrawFromPool(
      external,
      handler.poolCredit(),
      null,
      ctx,
    );
    assert handler.assertInvariant(ctx);
  };

  /// The message queue is full, so not even the self-call can be sent: nothing was moved,
  /// everything is as before.
  func testFullQueue() : async* () {
    await run(#notify);
    assert handler.debitUser(user, 10, ctx); // for the withdrawal from the pool
    let before = (handler.state(), handler.userCredit(user), handler.poolCredit(), ledgerCalls);
    for (
    op in ([#withdraw, #withdrawFromPool, #allowance, #trigger] : [Operation]).values()
    ) await runWithFullQueue(op);
    assert (handler.state(), handler.userCredit(user), handler.poolCredit(), ledgerCalls) == before;
    assert handler.creditUser(user, 10, ctx);
    assert handler.unresolvedTransfers() == [];
    await run(#trigger);
    assert handler.trackedDeposit(user) == ?0;
  };

  /// The transfers with an unknown outcome, without the data of the request.
  func unresolved() : [(Nat, TokenHandler.TransferKind)] = handler.unresolvedTransfers().map(
    func(id, { kind }) = (id, kind)
  );

  /// Runs one operation while no more messages can be sent. Traps if a transfer does not return
  /// the error for a ledger that could not be called.
  public func runWithFullQueue(op : Operation) : async () {
    var sent = 0;
    try {
      while (sent < 2000) {
        ignore async ();
        sent += 1;
      };
    } catch _ {};
    assert sent < 2000;
    switch op {
      case (#withdraw) assert (await* handler.withdrawFromCredit(
        user,
        external,
        50,
        null,
        ctx,
      )) == #err(#CallIcrc1LedgerError);
      case (#withdrawFromPool) assert (await* handler.withdrawFromPool(
        external,
        10,
        null,
        ctx,
      )) == #err(#CallIcrc1LedgerError);
      case (#allowance) assert (await* handler.depositFromAllowance(
        user,
        external,
        7,
        null,
        ctx,
      )) == #err(#CallIcrc1LedgerError);
      case (#trigger) await* handler.trigger(1, ctx);
      case (#retry) assert (
        await* handler.retryTransfer(handler.unresolvedTransfers()[0].0, ctx)
      ) == #err(#StillUnknown "the ledger could not be called");
      case _ Runtime.trap("not a transfer");
    };
  };

  /// A frozen handler makes no ledger calls. `notify` and `trigger` return, everything else that
  /// changes funds traps.
  func testFrozen() : async* () {
    await run(#notify); // `trigger` has something to do
    handler.isFrozen_ := true;
    let before = (handler.state(), ledgerCalls);
    for (
    op in (
      [
        #withdraw,
        #withdrawFromPool,
        #allowance,
        #fetchFee,
        #creditUser,
        #debitUser,
        #pause,
        #unpause,
      ] : [Operation]
    ).values()
    ) {
      if (not (await* traps(op))) Runtime.trap("must trap when frozen: " # debug_show op);
    };
    await run(#notify);
    await run(#trigger);
    assert (handler.state(), ledgerCalls) == before;

    assert handler.unfreeze(ctx);
    await run(#trigger);
    assert handler.trackedDeposit(user) == ?0;
  };

  /// Called by `mops test`. Traps if a check fails.
  public func runTests() : async () {
    await* testTrapsInLog();
    await* testCleanRejects(
      ctxWithLedger("rrkah-fqaaa-aaaaa-aaaaq-cai")
    ); // the canister does not exist
    await* testCleanRejects(ctxWithLedger("aaaaa-aa")); // the canister does not have the method
    await* testFullQueue();
    await* testFrozen();
    await* testUnknownOutcomes();
    await* testRetries();
    await* testPause();
  };
};
