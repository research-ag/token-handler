import Principal "mo:core/Principal";

import TokenHandler "../../src";
import ICRC1 "../../src/internal/icrc1-api";
import Util "common";
import Sim "sim_ledger";

/// Transfers of all kinds, for tests that treat them alike.
module {
  /// A user.
  public func user() : Principal = Principal.fromBlob("1");
  /// Source of allowance deposits and destination of withdrawals.
  public func external() : ICRC1.Account = Util.external();

  /// The kinds of transfers.
  public type Kind = {
    #withdraw;
    #withdrawFromPool;
    #consolidate;
    #allowance;
  };
  /// All kinds.
  public let kinds : [Kind] = [#withdraw, #withdrawFromPool, #consolidate, #allowance];

  /// Starts a transfer of `kind`. Returns true if it throws. Consolidations never throw.
  public func start(kind : Kind, {
    handler;
    ctx;
  } : Util.Handler) : async* Bool {
    try {
      switch kind {
        case (#withdraw) ignore await* handler.withdrawFromCredit(
          user(),
          external(),
          100,
          null,
          ctx,
        );
        case (#withdrawFromPool) ignore await* handler.withdrawFromPool(
          external(),
          100,
          null,
          ctx,
        );
        case (#consolidate) await* handler.trigger(1, ctx);
        case (#allowance) ignore await* handler.depositFromAllowance(
          user(),
          external(),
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
  public func funded() : async* (Sim.Sim, Util.Handler) {
    let ledger = Sim.Sim(Util.own(), 5);
    ledger.openAllowance := true;
    ledger.mint(external(), 10_000);
    let h = Util.createHandler(ledger, false);
    let {
      handler;
      ctx;
    } = h;
    ignore await* handler.fetchFee(ctx);
    handler.setSurcharge(2, ctx);
    assert (await* handler.depositFromAllowance(
      user(),
      external(),
      1_000,
      null,
      ctx,
    )) == #ok(1_000, 7);
    assert handler.debitUser(user(), 300, ctx);
    ledger.mint(ledger.dep(user()), 200);
    assert (await* handler.notify(user(), ctx)) == ?(200, 193);
    assert h.journal.matchesBooks();
    (ledger, h);
  };

  /// The balances of all accounts, and the books.
  public func snapshot(ledger : Sim.Sim, { handler } : Util.Handler) : Text = debug_show (
    ledger.get(ledger.main()),
    ledger.get(ledger.dep(user())),
    ledger.get(external()),
    handler.state(),
    handler.userCredit(user()),
    handler.poolCredit(),
  );

  /// Tokens in the main account must match the books.
  public func isConsistent(ledger : Sim.Sim, {
    handler;
    ctx;
    journal;
  } : Util.Handler) : Bool =
    ledger.get(ledger.main()) == handler.state().balance.consolidated
    and handler.assertInvariant(ctx)
    and journal.matchesBooks();
};
