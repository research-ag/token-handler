/// A shop that sells one product for one token.
///
/// It shows the whole life of a payment with TokenHandler:
/// a user makes a deposit, pays with the credit, and withdraws the rest.
/// The payments collect in the pool, from which the owner can withdraw them.
import Error "mo:core/Error";
import List "mo:core/List";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Time "mo:core/Time";
import Timer "mo:core/Timer";
import TokenHandler "mo:token-handler";
import TokenHandlerContext "mo:token-handler/TokenHandlerContext";

/// `ledger` is the token that the shop accepts, `price` the price of one product in its smallest
/// unit. The principal that deploys the canister becomes the owner.
shared ({ caller = deployer }) actor class Shop(ledger : Principal, price : Nat) = self {
  /// An account on the ledger. A missing subaccount is the same as 32 zero bytes.
  type Account = {
    owner : Principal;
    subaccount : ?Blob;
  };

  /// May withdraw the payments and settle transfers with an unknown outcome.
  let owner = deployer;
  /// Number of products that each customer has bought.
  let purchases = Map.empty<Principal, Nat>();
  /// Error events of the handler: time, user and text.
  let errors = List.empty<(Time.Time, Principal, Text)>();

  // ---------------------------------------------------------------- Setup

  /// Keeps the books of the shop. It is stable: credits survive an upgrade.
  let handler = TokenHandler.new({
    ownPrincipal = Principal.fromActor(self);
    initialFee = 0; // replaced by `init`
    triggerOnNotifications = true;
  });

  /// Connects the handler with the ledger. It contains functions, so it is created again after each
  /// upgrade.
  transient let ctx = TokenHandlerContext.new(
    handler,
    TokenHandler.buildLedgerApi(ledger),
    func(p, event) = switch event {
      // Errors need the attention of the owner. This example ignores all other events.
      case (#error text) errors.add((Time.now(), p, text));
      case _ {};
    },
  );

  /// True when the ledger fee is known.
  var initialized = false;

  /// Reads the ledger fee. Nobody can make a deposit before this has worked.
  public shared func init() : async () {
    if (initialized) return;
    if ((await* handler.fetchFee(ctx)) == null) throw Error.reject(
      "The ledger did not return its fee, try again"
    );
    initialized := true;
  };

  // Deposits are moved to the main account right after the notification. The timer tries again if
  // that failed.
  ignore Timer.recurringTimer<system>(
    #seconds 60,
    func() : async () { await* handler.trigger(10, ctx) },
  );

  // ---------------------------------------------------------------- Deposit

  /// Way 1, step 1: the user transfers tokens to this account.
  /// Way 2, step 1: the user approves an allowance with this account as the spender.
  public query ({ caller }) func depositAccount() : async Account {
    checkUser(caller);
    {
      owner = Principal.fromActor(self);
      subaccount = ?TokenHandler.toSubaccount(caller);
    };
  };

  /// Way 1, step 2: the user tells the shop about the transfer. Returns the new credit.
  public shared ({ caller }) func notify() : async Nat {
    checkUser(caller);
    if (
      (await* handler.notify(caller, ctx)) == null
    ) throw Error.reject("Not available, try again later");
    handler.userCredit(caller);
  };

  /// Way 2, step 2: the shop draws the tokens from the main account of the user. Returns the new
  /// credit.
  public shared ({ caller }) func deposit(amount : Nat) : async Nat {
    checkUser(caller);
    let source = {
      owner = caller;
      subaccount = null;
    };
    switch (await* handler.depositFromAllowance(
      caller,
      source,
      amount,
      null,
      ctx,
    )) {
      case (#ok _) handler.userCredit(caller);
      case (#err e) throw Error.reject("Deposit failed: " # debug_show e);
    };
  };

  // ---------------------------------------------------------------- Use of the credit

  /// Credit and number of purchases of the caller.
  public query ({ caller }) func account() : async {
    credit : Nat;
    purchases : Nat;
  } {
    {
      credit = handler.userCredit(caller);
      purchases = purchased(caller);
    };
  };

  /// Buys one product. The price moves from the credit of the user to the pool.
  /// No ledger call is needed, so this is fast, free of ledger fees, and cannot be interrupted.
  public shared ({ caller }) func buy() : async () {
    if (not handler.debitUser(caller, price, ctx)) throw Error.reject("Insufficient credit");
    purchases.add(caller, purchased(caller) + 1);
  };

  /// Takes one product back. Only for the owner. The price moves from the pool to the credit of the
  /// user.
  public shared ({ caller }) func refund(user : Principal) : async () {
    checkOwner(caller);
    let n = purchased(user);
    if (n == 0) throw Error.reject("Nothing to refund");
    if (
      not handler.creditUser(user, price, ctx)
    ) throw Error.reject("The revenue was already withdrawn");
    purchases.add(user, n - 1 : Nat);
  };

  // ---------------------------------------------------------------- Withdrawal

  // `#err` means that no tokens were moved and the credit was returned. If the outcome of the
  // transfer is unknown then the handler throws. Do not catch that error to refund the user, the
  // tokens may have been sent. The owner settles it with `resolveWithdrawal`.

  /// Withdraws credit of the caller. Returns the amount that has arrived at `to`.
  public shared ({ caller }) func withdraw(to : Account, amount : Nat) : async Nat {
    checkUser(caller);
    switch (await* handler.withdrawFromCredit(
      caller,
      to,
      amount,
      null,
      ctx,
    )) {
      case (#ok(_, received)) received;
      case (#err e) throw Error.reject("Withdrawal failed: " # debug_show e);
    };
  };

  /// Withdraws revenue. Returns the amount that has arrived at `to`.
  public shared ({ caller }) func withdrawRevenue(to : Account, amount : Nat) : async Nat {
    checkOwner(caller);
    switch (await* handler.withdrawFromPool(
      to,
      amount,
      null,
      ctx,
    )) {
      case (#ok(_, received)) received;
      case (#err e) throw Error.reject("Withdrawal failed: " # debug_show e);
    };
  };

  // ---------------------------------------------------------------- Administration

  /// Revenue that can be withdrawn, whether the handler is frozen, all errors so far, and the
  /// transfers that the owner has to settle. Only for the owner.
  public query ({ caller }) func status() : async {
    revenue : Nat;
    frozen : Bool;
    errors : [(Time.Time, Principal, Text)];
    unresolved : {
      withdrawals : [(id : Nat, TokenHandler.Withdrawal)];
      consolidations : [(user : Principal, deposit : Nat)];
      allowanceDeposits : [(id : Nat, TokenHandler.AllowanceDeposit)];
    };
  } {
    checkOwner(caller);
    {
      revenue = handler.poolCredit();
      frozen = handler.isFrozen();
      errors = errors.toArray();
      unresolved = {
        withdrawals = handler.unresolvedWithdrawals();
        consolidations = handler.unresolvedConsolidations();
        allowanceDeposits = handler.unresolvedAllowanceDeposits();
      };
    };
  };

  /// Settles a consolidation with an unknown outcome, see "Unknown outcomes" in the README of the
  /// package. `executed` is the fee that was paid if the owner has found the transfer on the
  /// ledger, and `null` if not.
  public shared ({ caller }) func resolveConsolidation(
    user : Principal,
    executed : ?Nat,
  ) : async Bool {
    checkOwner(caller);
    handler.resolveConsolidation(user, executed, ctx);
  };

  /// Settles a withdrawal with an unknown outcome. `id` is in `unresolved` of `status`.
  public shared ({ caller }) func resolveWithdrawal(id : Nat, executed : Bool) : async Bool {
    checkOwner(caller);
    handler.resolveWithdrawal(id, executed, ctx);
  };

  /// Settles a deposit from an allowance with an unknown outcome. `id` is in `unresolved` of
  /// `status`.
  public shared ({ caller }) func resolveAllowanceDeposit(id : Nat, executed : Bool) : async Bool {
    checkOwner(caller);
    handler.resolveAllowanceDeposit(id, executed, ctx);
  };

  /// Returns `false` if the books still do not match.
  public shared ({ caller }) func unfreeze() : async Bool {
    checkOwner(caller);
    handler.unfreeze(ctx);
  };

  // ---------------------------------------------------------------- Helpers

  /// Number of products that the user has bought and not returned.
  func purchased(user : Principal) : Nat = switch (purchases.get(user)) {
    case (?n) n;
    case null 0;
  };

  /// Traps if the caller is not the owner.
  func checkOwner(caller : Principal) {
    if (caller != owner) Runtime.trap("Only the owner can do this");
  };

  /// Traps before `init`, and for the anonymous principal. Everybody can use it, so its credit
  /// would belong to everybody.
  func checkUser(caller : Principal) {
    if (caller.isAnonymous()) Runtime.trap("Log in first");
    if (not initialized) Runtime.trap("The shop is not open yet, call `init`");
  };
};
