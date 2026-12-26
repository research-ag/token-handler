import ICRC84 "mo:icrc-84";

import ICRC1 "icrc1-api";
import ICRC1Agent "icrc1-agent";
import Types "types";

/// This module wraps around the icrc1-agent and further simplifies the arguments
/// for all calls required for ICRC-84 support.
/// For example, deposit subaccounts are accessed simply by principal.
/// The same is true for the beneficiaries of allowances.
/// Furthermore the meaning of amount is changed to be "inclusive" of fees,
/// which better maps to ICRC-84 behaviour.
/// The `Ledger` type in this module also tracks the fee of the underlying ledger.
/// The tracked value is updated by `loadFee` and after a #BadFee error (`checkFee`, `refreshFee`).
/// The functions in this module do not retry any ledger calls if they fail.
module {

  /// Balance of a deposit account.
  type BalanceResult = ICRC1Agent.BalanceResult;

  /// Result of a consolidation or withdrawal.
  type TransferResult = ICRC1Agent.TransferResult;

  /// Result of a transfer from an allowance.
  type DrawResult = ICRC1Agent.TransferFromResult;

  /// The tracked fee of one ledger.
  public type Ledger = Types.Ledger;

  /// Creates the state for one ledger. `initial_fee` is used until the fee is updated.
  public func Ledger(initial_fee : Nat) : Ledger {
    {
      var fee = initial_fee;
      var feeLock = false;
    };
  };

  /// Returns the tracked fee of the ledger.
  public func fee(self : Ledger) : Nat = self.fee;

  /// Sets the tracked ledger fee and corrects the fees that were reserved with the old value.
  public func setFee(self : Ledger, newFee : Nat, ctx : Types.TokenHandlerContext) {
    ignore ctx.assertInvariant();
    let oldFee = self.fee;
    if (newFee != oldFee) {
      self.fee := newFee;
      ctx.onFeeChanged(oldFee, newFee);
    };
    ignore ctx.assertInvariant();
  };

  /// Reads the fee from the ledger and updates the tracked value. Only one call runs at a time (`feeLock`).
  /// Returns null if another `loadFee` is underway or the call failed.
  public func loadFee(self : Ledger, ctx : Types.TokenHandlerContext) : async* ?Nat {
    ignore ctx.assertInvariant();
    if (self.feeLock) return null;
    self.feeLock := true;
    try {
      let ret = switch (await* ICRC1Agent.fetchFee(ctx.api)) {
        case (#ok(fee)) {
          setFee(self, fee, ctx);
          ?fee;
        };
        case _ null;
      };
      ignore ctx.assertInvariant();
      ret;
    } finally self.feeLock := false; // also runs if the log function of the application traps
  };

  /// Handles a #BadFee error for a transfer whose source or destination was chosen by a user.
  /// The reported fee is not necessarily the ledger fee. For example, a transfer to the minting account
  /// has fee 0. Hence we ask the ledger for its fee. Same precondition as `checkFee`.
  /// Returns true if the tracked fee was right, i.e. the ledger wants a special fee for this transfer.
  public func refreshFee(self : Ledger, res : TransferResult or DrawResult, usedFee : Nat, ctx : Types.TokenHandlerContext) : async* Bool {
    switch (res) {
      case (#err(#BadFee _)) {
        if (self.fee != usedFee) return false; // was updated in the meantime
        (await* loadFee(self, ctx)) == ?usedFee;
      };
      case _ false;
    };
  };

  /// A subaccount that is not 32 bytes long makes the ledger trap when it decodes the call.
  public func isValidAccount(a : ICRC1.Account) : Bool = switch (a.subaccount) {
    case (?s) s.size() == 32;
    case null true;
  };

  /// Applies the fee reported in a #BadFee error. Only for transfers between accounts of the service.
  /// Calls ctx.log and ctx.assertInvariant, hence must only be called after the bookkeeping of the transfer
  /// has been committed.
  public func checkFee(self : Ledger, res : TransferResult or DrawResult, ctx : Types.TokenHandlerContext) : () {
    switch (res) {
      case (#err(#BadFee { expected_fee })) {
        setFee(self, expected_fee, ctx);
      };
      case _ {};
    };
  };

  /// Fetches actual deposit for a principal from the ICRC1 ledger.
  public func loadDeposit(_self : Ledger, p : Principal, ctx : Types.TokenHandlerContext) : async* BalanceResult {
    ignore ctx.assertInvariant();
    await* ICRC1Agent.balance_of(
      ctx.api,
      {
        owner = ctx.ownPrincipal;
        subaccount = ?ICRC84.toSubaccount(p);
      },
    );
  };

  // The three functions below only make the ledger call. They do not touch any state and do not call
  // back into the application. They must run inside a self-call which also does the bookkeeping, see the
  // callers in the managers. `fee` is passed explicitly because the tracked fee can change before the self-call runs.
  // They never throw.

  /// Consolidate funds into the main account. `amount - fee` is received.
  public func consolidate(self : Ledger, p : Principal, amount : Nat, fee : Nat, ctx : Types.TokenHandlerContext) : async* TransferResult {
    ignore self;
    await* ICRC1Agent.transfer(ctx.api, ?ICRC84.toSubaccount(p), { owner = ctx.ownPrincipal; subaccount = null }, amount - fee, fee);
  };

  /// Send `amount` out from the main account. `amount - fee` is received.
  public func send(self : Ledger, to : ICRC1.Account, amount : Nat, fee : Nat, ctx : Types.TokenHandlerContext) : async* TransferResult {
    ignore self;
    await* ICRC1Agent.transfer(ctx.api, null, to, amount - fee, fee);
  };

  /// Draw `amount` from an allowance into the main account. `amount - fee` is received.
  public func draw(self : Ledger, p : Principal, from : ICRC1.Account, amount : Nat, fee : Nat, ctx : Types.TokenHandlerContext) : async* DrawResult {
    ignore self;
    await* ICRC1Agent.transfer_from(ctx.api, from, { owner = ctx.ownPrincipal; subaccount = null }, amount - fee, ?ICRC84.toSubaccount(p), fee);
  };
};
