import Error "mo:core/Error";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Nat64 "mo:core/Nat64";
import Text "mo:core/Text";
import Time "mo:core/Time";

import Types "types";

/// Runs one ledger transfer so that its bookkeeping cannot get lost, and keeps the transfers whose
/// outcome is unknown.
module {
  /// Identifies a transfer. A ledger that detects duplicates executes two requests with the same
  /// tag and the same arguments only once.
  public type Tag = {
    memo : ?Blob;
    created_at_time : ?Nat64;
  };

  /// Outcome of a transfer. `E` is the error type of the ledger.
  public type Outcome<E> = {
    /// The value is the transaction index.
    #executed : Nat;
    /// The ledger returned an error, nothing was transferred.
    #refused : E;
    /// The ledger did not execute the call, nothing was transferred.
    #notCalled;
    /// The ledger may have executed the transfer. The value is the error message.
    #unknown : Text;
  };

  /// The state of this module.
  public type Transfers = Types.Transfers;

  /// Creates the state of the module. Retries are not allowed.
  public func new() : Transfers = {
    var nextId = 0;
    unresolved = Map.empty<Nat, Types.Transfer>();
    var retriesAllowed = false;
    var unknownInRow = 0;
    var nextTest = 0;
  };

  /// New transfers are paused after this number of unknown outcomes in a row. A lower number would
  /// react to a single short failure, a higher one lets more transfers get stuck.
  let maxUnknownInRow = 3;

  /// Nanoseconds until the first test transfer when transfers are paused: 5 minutes.
  let testInterval = 300_000_000_000;

  /// The time between two test transfers doubles with each failed test, up to `testInterval` times
  /// 2 to the power of this number: 5 hours and 20 minutes. Each failed test leaves a transfer to
  /// settle, so a ledger that stays broken must not be tested too often.
  let maxDoublings = 6;

  /// The time until the next test. The first `maxUnknownInRow` failures started the pause, all
  /// further ones are failed tests.
  func timeToTest(self : Transfers) : Nat = testInterval * 2 ** Nat.min(
    self.unknownInRow - maxUnknownInRow,
    maxDoublings,
  );

  /// Returns true if new transfers are paused because the ledger has failed repeatedly. Each
  /// failure leaves a transfer that an administrator may have to settle, and can lock a user. The
  /// pause keeps their number small. It ends when the ledger executes a transfer.
  public func isPaused(self : Transfers) : Bool = self.unknownInRow >= maxUnknownInRow;

  /// Returns true if a new transfer can be started: transfers are not paused, or it is time for a
  /// test. Must be checked in the same message that calls `run`.
  public func mayStart(
    self : Transfers
  ) : Bool = not self.isPaused() or Time.now() >= self.nextTest;

  /// Ends the pause.
  public func resume(self : Transfers) {
    self.unknownInRow := 0;
  };

  /// Assigns an id to a new transfer and sets its time.
  public func create(
    self : Transfers,
    kind : Types.TransferKind,
    fee : Nat,
  ) : (id : Nat, Types.Transfer) {
    let id = self.nextId;
    self.nextId += 1;
    (
      id,
      {
        kind;
        fee;
        createdAt = ?Nat64.fromIntWrap(Time.now());
      },
    );
  };

  /// The tag depends only on the stored data, so a repeated request has the same one. The memo
  /// makes two transfers different that are otherwise equal, also on a ledger that ignores the
  /// exact time. It is readable, so that an administrator can find the transfer on the ledger. It
  /// has up to 32 bytes, which every ICRC-1 ledger accepts, for all ids up to 10^18.
  public func tag(id : Nat, transfer : Types.Transfer) : Tag = {
    memo = ?("token-handler:" # id.toText()).encodeUtf8();
    created_at_time = transfer.createdAt;
  };

  /// Classifies an error thrown by an update call. In doubt the answer is #unknown.
  ///
  /// Decision: we read the text of the message, although the system does not guarantee it.
  ///
  /// - Why: the error code #canister_error does not tell whether the callee ran. A stopped canister
  ///   and a missing method have this code, and also a trap, which can happen after the transfer
  ///   was committed.
  /// - If a text changes: the answer becomes #unknown. Then nothing is refunded and an
  ///   administrator has to settle the transfer. This costs work, but no funds.
  /// - If a ledger imitates a text: it cannot do this with a reject, which has the code
  ///   #canister_reject. The text of a trap is only a part of the message, which starts with
  ///   "IC0503: ".
  /// - Without the text: each withdrawal while the ledger is stopped for an upgrade, and each
  ///   allowance deposit on a ledger without ICRC-2, would need an administrator.
  ///
  /// `classify.replica.test.mo` fails if one of these messages changes in PocketIC.
  public func classify(e : Error) : {
    #notCalled;
    #unknown : Text;
  } {
    // the call could not be sent, or the system rejected it before the callee ran
    if (e.isCleanReject()) return #notCalled;
    let m = e.message();
    if (e.code() == #canister_error) {
      // the callee is stopped or stopping, or it does not have the method (IC0536)
      let stopped = m.startsWith(#text "Canister ") and (
        m.endsWith(#text " is stopped") or m.endsWith(#text " is stopping")
      );
      if (stopped or m.startsWith(#text "IC0536: ")) return #notCalled;
    };
    // the callee ran: it may have rejected or trapped after it committed the transfer
    #unknown(m);
  };

  /// Runs the transfer `transfer` with the id `id`. `call` makes the ledger call and nothing else.
  /// `book` does the bookkeeping for a known outcome and must not trap. A transfer with an unknown
  /// outcome is added to `unresolved`. `finish` may trap or throw, this has no consequences for the
  /// books.
  ///
  /// `repeated` is true if the same request was sent before and its outcome is unknown. Then only
  /// #executed is a known outcome. If this call has moved nothing then the earlier one still can
  /// have, so the transfer is stored again.
  ///
  /// A new transfer also decides about the pause, see `isPaused`:
  /// - executed: the ledger works, the pause ends
  /// - unknown: it is counted, and the time until the next test starts again. During a pause only
  ///   tests are counted, and not the transfers that were in flight when the pause began.
  /// - certainly not executed: this says nothing about the next transfer. If it was a test then
  ///   another one is allowed at once, it left nothing behind.
  /// A repeated transfer is not counted, it was already unknown before.
  public func run<E, T>(
    self : Transfers,
    id : Nat,
    transfer : Types.Transfer,
    repeated : Bool,
    call : Tag -> async* Outcome<E>,
    book : {
      #executed;
      #failed;
    } -> (),
    finish : Outcome<E> -> async* T,
    ctx : Types.TokenHandlerContext,
  ) : async* T {
    // only one test at a time
    let isTest = not repeated and self.isPaused();
    if (isTest) self.nextTest := Time.now() + timeToTest(self);
    var pauseStarted = false;
    // unknown until a message that has booked the outcome is committed
    var outcome : Outcome<E> = #unknown "";
    var booked = false;
    func set(o : Outcome<E>) {
      switch o {
        case (#executed _) {
          book(#executed);
          booked := true;
          if (not repeated) self.resume();
        };
        case (#unknown _) if (not repeated and (isTest or not self.isPaused())) {
          self.unknownInRow += 1;
          if (self.isPaused()) self.nextTest := Time.now() + timeToTest(self);
          pauseStarted := self.unknownInRow == maxUnknownInRow;
        };
        case _ if (not repeated) {
          book(#failed);
          booked := true;
          if (isTest) self.nextTest := Time.now();
        };
      };
      outcome := o;
    };
    // `finally` also runs if `finish` or the code of the caller traps
    try {
      // The effects of the self-call are committed when it returns, traps in later code cannot undo
      // them.
      try { await async { set(await* call(tag(id, transfer))) } } catch (e) { set(classify(e)) };
      if (pauseStarted) ctx.log(
        Types.noUser(),
        #error(
          "Transfers are paused: " # maxUnknownInRow.toText()
          # " transfers have an unknown outcome and none was executed in between"
        ),
      );
      await* finish(outcome);
    } finally if (not booked) self.unresolved.add(id, transfer);
  };
};
