import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import TokenHandler "../src";
import TokenHandlerContext "../src/TokenHandlerContext";
import ICRC1 "../src/icrc1-api";

// Needs real Wasm: the interpreter stops at the first trap and never runs `finally`.
// The ledger functions are methods of this actor, `run` is called through a message so that its traps are contained.
persistent actor Test {
  let user = Principal.fromBlob("\01");
  let to : ICRC1.Account = {
    owner = Principal.fromBlob("\02");
    subaccount = null;
  };
  var trapOnLog = false;

  public func fee() : async Nat { 5 };
  public func balance_of(_ : ICRC1.Account) : async Nat { 100 };
  public func transfer(_ : ICRC1.TransferArgs) : async ICRC1.TransferResult {
    #Ok 1;
  };
  public func transfer_from(_ : ICRC1.TransferFromArgs) : async ICRC1.TransferFromResult {
    #Ok 1;
  };

  let handler = TokenHandler.new({
    ownPrincipal = Principal.fromActor(Test);
    initialFee = 5;
    triggerOnNotifications = false;
  });
  transient let ctx = TokenHandlerContext.new(
    handler,
    { fee; balance_of; transfer; transfer_from },
    func(_, e) {
      switch e {
        case (#locked _) {};
        case _ if (trapOnLog) Runtime.trap("trap in log");
      };
    },
  );

  public func run(op : { #notify; #trigger; #withdraw; #allowance }) : async () {
    switch op {
      case (#notify) ignore await* handler.notify(user, ctx);
      case (#trigger) await* handler.trigger(1, ctx);
      case (#withdraw) ignore await* handler.withdrawFromCredit(user, to, 50, null, ctx);
      case (#allowance) ignore await* handler.depositFromAllowance(user, to, 7, null, ctx);
    };
  };

  func trapped(op : { #notify; #trigger; #withdraw; #allowance }) : async* Bool {
    trapOnLog := true;
    let r = try { await run(op); false } catch _ true;
    trapOnLog := false;
    r;
  };

  public func runTests() : async () {
    assert await* trapped(#notify);
    assert handler.state().users.locked == 0; // released by `finally`
    await run(#notify);
    assert handler.userCredit(user) == 95;

    assert await* trapped(#trigger);
    let s = handler.state();
    assert (s.users.locked, s.balance.underway, s.balance.deposited, s.balance.consolidated) == (0, 0, 0, 95);

    assert await* trapped(#withdraw);
    assert handler.userCredit(user) == 45;
    assert handler.withdrawalManager.lockedFunds == 0 and handler.withdrawalManager.totalWithdrawn == 50;

    assert await* trapped(#allowance);
    assert handler.userCredit(user) == 52;
    assert handler.assertInvariant(ctx);
  };
};
