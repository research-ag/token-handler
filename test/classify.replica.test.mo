// The system messages that classifyCallError depends on. They are not specified. If this test fails
// after an update of PocketIC then the messages have changed, and `classify` must be adapted.
import Error "mo:core/Error";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Text "mo:core/Text";

import TokenHandler "../src";
import Callee "util/callee";

/// Calls another canister in all states in which a call can fail.
actor Test {
  /// The functions of the management canister that this test needs.
  transient let management = actor "aaaaa-aa" : actor {
    stop_canister : { canister_id : Principal } -> async ();
    raw_rand : () -> async Blob;
  };
  /// True while `hold` shall not return.
  var held = false;

  /// Keeps its caller waiting, so that the caller cannot stop.
  public func hold() : async () {
    // takes a round, a call to this canister would block the others
    while (held) ignore await management.raw_rand();
  };

  /// Returns how `classifyCallError` sees the error of `f`, and its message. Traps if there is no
  /// error. Makes several attempts, one per round, because a canister does not stop immediately.
  func failure(f : () -> async* ()) : async* ({
    #notCalled;
    #unknown : Text;
  }, Text) {
    for (_ in Nat.range(0, 20)) {
      try { await* f() } catch e return (TokenHandler.classifyCallError(e), e.message());
      ignore await management.raw_rand(); // takes a round
    };
    Runtime.trap("the call must fail");
  };

  /// The callee did not run: a refund is right.
  func assertNotCalled((result, message) : ({
    #notCalled;
    #unknown : Text;
  }, Text), hasText : Text -> Bool) {
    if (result != #notCalled or not hasText(message)) Runtime.trap("not recognized: " # message);
  };

  /// The callee ran: a refund would be wrong, even if its text looks like a message of the system.
  func assertUnknown(f : () -> async* ()) : async* () {
    let (result, message) = await* failure(f);
    if (result != #unknown message) Runtime.trap("must be unknown: " # message);
  };

  /// Called by `mops test`. Traps if a check fails.
  public func runTests() : async () {
    let callee = await (with cycles = 2_000_000_000_000) Callee.Callee();
    let id = Principal.fromActor(callee);
    let prefix = "Canister " # id.toText();
    await callee.ok();

    // The canister does not have the method.
    let other = actor (id.toText()) : actor { missing : () -> async () };
    assertNotCalled(
      await* failure(func() : async* () { await other.missing() }),
      func(m) = m.startsWith(#text "IC0536: "),
    );

    // The callee chooses the text.
    for (
    text in [prefix # " is stopped", prefix # " is stopping", "IC0536: no such method", ""].values()
    ) {
      await* assertUnknown(func() : async* () { await callee.trap(text) });
      await* assertUnknown(func() : async* () { await callee.reject(text) });
    };

    // The canister is stopping: it still waits for `hold`.
    held := true;
    let waiting = callee.waitFor(hold);
    let stopped = management.stop_canister({ canister_id = id });
    let stopping = await* failure(func() : async* () { await callee.ok() });

    held := false; // before the check, otherwise a failed check would never return
    await waiting;
    await stopped;
    assertNotCalled(stopping, func(m) = m == prefix # " is stopping");

    // The canister is stopped.
    assertNotCalled(
      await* failure(func() : async* () { await callee.ok() }),
      func(m) = m == prefix # " is stopped",
    );
  };
};
