import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import TokenHandler "../../src";
import TokenHandlerContext "../../src/TokenHandlerContext";
import ICRC1 "../../src/icrc1-api";
import MockLedger "mock_ledger";
import TestJournal "test_journal";

module {
  /// Principal of the canister that owns the handler.
  public func own() : Principal = Principal.fromBlob("\AA");

  /// Main account of that canister.
  public func main() : ICRC1.Account = { owner = own(); subaccount = null };

  /// External account, with a subaccount so that a lost subaccount is noticed.
  public func external() : ICRC1.Account = {
    owner = Principal.fromBlob("o");
    subaccount = ?"\00\01\02\03\04\05\06\07\08\09\0a\0b\0c\0d\0e\0f\10\11\12\13\14\15\16\17\18\19\1a\1b\1c\1d\1e\1f";
  };

  public type Options = {
    name : Text;
    fee : Nat;
    surcharge : Nat;
    triggerOnNotifications : Bool;
  };

  public let defaults : Options = {
    name = "";
    fee = 0;
    surcharge = 0;
    triggerOnNotifications = false;
  };

  public type Handler = {
    handler : TokenHandler.TokenHandler;
    ctx : TokenHandler.TokenHandlerContext;
    journal : TestJournal.TestJournal;
  };

  /// Handler for the ledger `api`, with a journal. Its ledger fee is 0 until it is fetched.
  public func createHandler(api : TokenHandler.LedgerAPI, triggerOnNotifications : Bool) : Handler {
    let handler = TokenHandler.new({
      ownPrincipal = own();
      initialFee = 0;
      triggerOnNotifications;
    });
    let journal = TestJournal.TestJournal(handler);
    let ctx = TokenHandlerContext.new(handler, api, journal.log);
    { handler; ctx; journal };
  };

  public type Setup = Handler and {
    ledger : MockLedger.MockLedger;
    /// (deposited, consolidated, number of queued deposits)
    state : () -> (Nat, Nat, Nat);
    /// To be called at the end of a test. Traps if the handler is frozen, or if there are
    /// unexpected events or unused ledger responses.
    done : () -> ();
  };

  /// Handler with a mock ledger. `fee` is fetched from it and `surcharge` is set.
  public func setup(options : Options) : async* Setup {
    let { name; fee; surcharge } = options;
    let ledger = MockLedger.MockLedger(name);
    let { handler; ctx; journal } = createHandler(ledger, options.triggerOnNotifications);

    if (fee > 0) {
      ignore ledger.fee_.stage_unlocked(?fee);
      assert (await* handler.fetchFee(ctx)) == ?fee;
      assert journal.hasEvents([#feeUpdated({ new = fee; old = 0; delta = 0 })]);
    };
    if (surcharge > 0) {
      handler.setSurcharge(surcharge, ctx);
      assert journal.hasEvents([#surchargeUpdated({ new = surcharge; old = 0 })]);
    };

    {
      handler;
      ctx;
      journal;
      ledger;
      state = func() : (Nat, Nat, Nat) {
        let s = handler.state();
        (s.balance.deposited, s.balance.consolidated, s.users.queued);
      };
      done = func() {
        if (handler.isFrozen()) Runtime.trap(name # ": the handler is frozen");
        if (not journal.hasEvents([])) Runtime.trap(name # ": unexpected events");
        ledger.dispose();
      };
    };
  };

  /// Lets self-calls that were started without waiting for them run to the end.
  public func settle() : async* () {
    for (_ in Nat.range(0, 12)) await async {};
  };
};
