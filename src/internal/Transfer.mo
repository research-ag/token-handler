import Error "mo:core/Error";
import Text "mo:core/Text";

/// Runs one ledger transfer so that its bookkeeping cannot get lost.
module {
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

  /// `call` makes the ledger call and nothing else. `book` does the bookkeeping for a known
  /// outcome, `store` keeps a transfer with an unknown one. Neither must trap. `finish` may trap or
  /// throw, this has no consequences for the books.
  public func run<E, T>(
    call : () -> async* Outcome<E>,
    book : {
      #executed;
      #failed;
    } -> (),
    store : () -> (),
    finish : Outcome<E> -> async* T,
  ) : async* T {
    // unknown until a message that has booked the outcome is committed
    var outcome : Outcome<E> = #unknown "";
    func set(o : Outcome<E>) {
      switch o {
        case (#executed _) book(#executed);
        case (#unknown _) {};
        case _ book(#failed);
      };
      outcome := o;
    };
    // `finally` also runs if `finish` or the code of the caller traps
    try {
      // The effects of the self-call are committed when it returns, traps in later code cannot undo
      // them.
      try { await async { set(await* call()) } } catch (e) { set(classify(e)) };
      await* finish(outcome);
    } finally switch outcome {
      case (#unknown _) store();
      case _ {};
    };
  };
};
