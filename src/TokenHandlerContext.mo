import ICRC1 "internal/icrc1-api";
import Types "internal/types";
import TokenHandler "lib";

/// The context connects a `TokenHandler` with its ledger and with the log of the application.
/// It contains functions, hence it is not stable and must be created again after an upgrade.
module {
  /// Creates the context for `handler`. `log` is called for every event. `log` should not trap. The
  /// books stay correct if it does, but the caller gets an error and the event is lost.
  public func new(
    handler : TokenHandler.TokenHandler,
    ledgerApi : ICRC1.API,
    log : (Principal, Types.LogEvent) -> (),
  ) : Types.TokenHandlerContext {
    let ctx = {
      ownPrincipal = handler.ownPrincipal;
      api = ledgerApi;
      assertInvariant = func() : Bool = handler.assertInvariant(ctx) and not handler.isFrozen();
      onFeeChanged = func(oldFee : Nat, newFee : Nat) = handler.onFeeChanged(
        oldFee : Nat,
        newFee : Nat,
        ctx,
      );
      log = log;
    };
    return ctx;
  };
};
