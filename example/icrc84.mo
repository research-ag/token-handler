/// The deposit and withdrawal part of a service for several tokens, for example a DEX.
///
/// It implements the ICRC-84 standard with one TokenHandler per ledger. See `shop.mo` for how a
/// service uses the credit of its users.
import Error "mo:core/Error";
import Iter "mo:core/Iter";
import List "mo:core/List";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import Time "mo:core/Time";
import Timer "mo:core/Timer";
import ICRC84 "mo:icrc-84";
import TokenHandler "mo:token-handler";
import TokenHandlerContext "mo:token-handler/TokenHandlerContext";

/// The principal that deploys the canister becomes the admin.
shared ({ caller = deployer }) actor class Example() = self {
  // The actor does not compile if it does not match the ICRC-84 standard.
  transient let _ : ICRC84.ICRC84 = self;

  /// A token, identified by its ledger.
  type Token = Principal;
  /// An entry of the journal.
  type Event = (Time.Time, Token, user : Principal, TokenHandler.LogEvent);

  /// May add tokens and settle transfers with an unknown outcome.
  let admin = deployer;

  // ---------------------------------------------------------------- Tokens

  /// One handler per token. They are stable: credits survive an upgrade.
  let handlers = Map.empty<Token, TokenHandler.TokenHandler>();

  /// All events of all handlers.
  // A service with many users should limit or archive its events.
  let journal = List.empty<Event>();

  /// Connects a handler with its ledger and with the journal.
  func newContext(
    token : Token,
    handler : TokenHandler.TokenHandler,
  ) : TokenHandler.TokenHandlerContext {
    TokenHandlerContext.new(
      handler,
      TokenHandler.buildLedgerApi(token),
      func(user, event) = journal.add((Time.now(), token, user, event)),
    );
  };

  /// One context per token. They contain functions, so they are created again after each upgrade.
  transient let contexts = Map.empty<Token, TokenHandler.TokenHandlerContext>();
  for ((token, handler) in handlers.entries()) contexts.add(token, newContext(token, handler));

  /// Returns the context of a token that has a handler.
  func context(token : Token) : TokenHandler.TokenHandlerContext {
    let ?ctx = contexts.get(token) else Runtime.trap("There is a context for each handler");
    ctx;
  };

  /// Adds a token. Only the admin can do this, because the service has to trust the ledger.
  public shared ({ caller }) func registerToken(token : Token) : async {
    #Ok;
    #Err : {
      #AlreadyRegistered;
      #CallLedgerError;
    };
  } {
    checkAdmin(caller);
    let handler = TokenHandler.new({
      ownPrincipal = Principal.fromActor(self);
      initialFee = 0; // replaced below
      triggerOnNotifications = true;
    });
    let ctx = newContext(token, handler);

    // The fee must be known before the first deposit. This also checks that there is a ledger.
    if ((await* handler.fetchFee(ctx)) == null) return #Err(#CallLedgerError);

    // Never replace a handler, it holds the credits. Check this after the ledger call, because
    // another call can have registered the same token in the meantime.
    if (handlers.containsKey(token)) return #Err(#AlreadyRegistered);
    handlers.add(token, handler);
    contexts.add(token, ctx);
    #Ok;
  };

  // Deposits are consolidated right after the notification. The timer tries again if that failed.
  ignore Timer.recurringTimer<system>(
    #seconds 60,
    func() : async () {
      for ((token, handler) in handlers.entries().toArray().values()) {
        // One self-call per token: a trap for one token does not affect the others.
        try await async {
          await* handler.trigger(10, context(token));
        } catch _ {};
      };
    },
  );

  // ---------------------------------------------------------------- ICRC-84

  /// Returns the ledgers of all registered tokens.
  public query func icrc84_supported_tokens() : async [Token] {
    handlers.keys().toArray();
  };

  /// Returns the fees that users pay. All three are currently the same, see `TokenHandler.fee`.
  public query func icrc84_token_info(token : Token) : async ICRC84.TokenInfo {
    let ?handler = handlers.get(token) else throw Error.reject("UnknownToken");
    {
      deposit_fee = handler.fee(#deposit);
      withdrawal_fee = handler.fee(#withdrawal);
      allowance_fee = handler.fee(#allowance);
    };
  };

  /// An empty list stands for all tokens.
  public query ({ caller }) func icrc84_query(tokens : [Token]) : async [(Token, {
    credit : Int;
    tracked_deposit : ?Nat;
  })] {
    let result = List.empty<(Token, {
      credit : Int;
      tracked_deposit : ?Nat;
    })>();
    let selected = if (tokens.size() == 0) handlers.keys() else tokens.values();
    for (token in selected) {
      let ?handler = handlers.get(token) else throw Error.reject("UnknownToken");
      result.add((
        token,
        {
          credit = handler.userCredit(caller);
          // `null` while the deposit account can change
          tracked_deposit = handler.trackedDeposit(caller);
        },
      ));
    };
    result.toArray();
  };

  /// Deposit via direct transfer. Before this call the user has sent tokens to the account of this
  /// canister with the subaccount `toSubaccount(user)`.
  public shared ({ caller }) func icrc84_notify(
    { token } : ICRC84.NotifyArgs
  ) : async ICRC84.NotifyResponse {
    checkUser(caller);
    let ?handler = handlers.get(token) else throw Error.reject("UnknownToken");
    switch (await* handler.notify(caller, context(token))) {
      case (?(deposit_inc, credit_inc)) #Ok({
        deposit_inc;
        credit_inc;
        credit = handler.userCredit(caller);
      });
      case null #Err(#NotAvailable({
        message = "Another notification or a consolidation is underway, "
        # "or the ledger did not respond. Try again later";
      }));
    };
  };

  /// Deposit via an allowance. Before this call the owner of `from` has approved the allowance. The
  /// spender is the account of this canister with the subaccount `toSubaccount(user)`.
  public shared ({ caller }) func icrc84_deposit(
    args : ICRC84.DepositArgs
  ) : async ICRC84.DepositResponse {
    checkUser(caller);
    let ?handler = handlers.get(args.token) else throw Error.reject("UnknownToken");
    if (args.amount == 0) return #Err(#AmountBelowMinimum({}));
    // This throws if the outcome of the transfer is unknown.
    switch (await* handler.depositFromAllowance(
      caller,
      args.from,
      args.amount,
      args.expected_fee,
      context(args.token),
    )) {
      case (#ok(credit_inc, txid)) #Ok({
        txid;
        credit_inc;
        credit = handler.userCredit(caller);
      });
      case (#err(#BadFee { expected_fee })) #Err(#BadFee({ expected_fee }));
      case (#err(#CallIcrc1LedgerError)) #Err(
        #CallLedgerError({ message = "The ledger is not available" })
      );
      case (#err e) #Err(#TransferError({ message = debug_show e }));
    };
  };

  /// Sends tokens to `args.to` and deducts `args.amount` from the credit of the caller. The
  /// recipient gets this amount minus the fee.
  public shared ({ caller }) func icrc84_withdraw(
    args : ICRC84.WithdrawArgs
  ) : async ICRC84.WithdrawResponse {
    checkUser(caller);
    let ?handler = handlers.get(args.token) else throw Error.reject("UnknownToken");
    switch (args.to.subaccount) {
      case (?s) if (s.size() != 32) throw Error.reject("InvalidSubaccount");
      case null {};
    };
    // `#err` means that no tokens were moved and the credit was returned. If the outcome of the
    // transfer is unknown then this throws. Do not catch that error to refund the user, the tokens
    // may have been sent. The admin settles it with `resolveWithdrawal`.
    switch (await* handler.withdrawFromCredit(
      caller,
      args.to,
      args.amount,
      args.expected_fee,
      context(args.token),
    )) {
      case (#ok(txid, amount)) #Ok({
        txid;
        amount;
      });
      case (#err(#InsufficientCredit)) #Err(#InsufficientCredit({}));
      case (#err(#TooLowQuantity)) #Err(#AmountBelowMinimum({}));
      case (#err(#BadFee { expected_fee })) #Err(#BadFee({ expected_fee }));
      case (#err(#CallIcrc1LedgerError)) #Err(
        #CallLedgerError({ message = "The ledger is not available" })
      );
      case (#err e) #Err(#CallLedgerError({ message = debug_show e }));
    };
  };

  // ---------------------------------------------------------------- Administration

  /// Returns the tokens whose handler is frozen. The reason is in an `#error` event.
  public query ({ caller }) func frozenTokens() : async [Token] {
    checkAdmin(caller);
    handlers.entries().filter(
      func(_, handler) = handler.isFrozen()
    ).map(func(token, _) = token).toArray();
  };

  /// Up to 100 events, starting with the event number `from`.
  public query ({ caller }) func events(from : Nat) : async [Event] {
    checkAdmin(caller);
    let to = Nat.min(from + 100, journal.size());
    Nat.range(from, to).map(func(i) = journal.at(i)).toArray();
  };

  /// Transfers with an unknown outcome. The admin has to look them up on the ledger and settle
  /// them.
  public query ({ caller }) func unresolved(token : Token) : async {
    withdrawals : [(id : Nat, TokenHandler.Withdrawal)];
    consolidations : [(user : Principal, deposit : Nat)];
    allowanceDeposits : [(id : Nat, TokenHandler.AllowanceDeposit)];
  } {
    checkAdmin(caller);
    let ?handler = handlers.get(token) else throw Error.reject("UnknownToken");
    {
      withdrawals = handler.unresolvedWithdrawals();
      consolidations = handler.unresolvedConsolidations();
      allowanceDeposits = handler.unresolvedAllowanceDeposits();
    };
  };

  /// Settles a consolidation with an unknown outcome, see "Unknown outcomes" in the README of the
  /// package. `executed` is the fee that was paid if the admin has found the transfer on the
  /// ledger, and `null` if not.
  public shared ({ caller }) func resolveConsolidation(
    token : Token,
    user : Principal,
    executed : ?Nat,
  ) : async Bool {
    checkAdmin(caller);
    let ?handler = handlers.get(token) else throw Error.reject("UnknownToken");
    handler.resolveConsolidation(user, executed, context(token));
  };

  /// Settles a withdrawal with an unknown outcome. `id` is in `unresolved`.
  public shared ({ caller }) func resolveWithdrawal(
    token : Token,
    id : Nat,
    executed : Bool,
  ) : async Bool {
    checkAdmin(caller);
    let ?handler = handlers.get(token) else throw Error.reject("UnknownToken");
    handler.resolveWithdrawal(id, executed, context(token));
  };

  /// Settles a deposit from an allowance with an unknown outcome. `id` is in `unresolved`.
  public shared ({ caller }) func resolveAllowanceDeposit(
    token : Token,
    id : Nat,
    executed : Bool,
  ) : async Bool {
    checkAdmin(caller);
    let ?handler = handlers.get(token) else throw Error.reject("UnknownToken");
    handler.resolveAllowanceDeposit(id, executed, context(token));
  };

  /// Returns `false` if the books still do not match.
  public shared ({ caller }) func unfreeze(token : Token) : async Bool {
    checkAdmin(caller);
    let ?handler = handlers.get(token) else throw Error.reject("UnknownToken");
    handler.unfreeze(context(token));
  };

  // ---------------------------------------------------------------- Helpers

  /// Traps if the caller is not the admin.
  func checkAdmin(caller : Principal) {
    if (caller != admin) Runtime.trap("Only the admin can do this");
  };

  /// Traps for the anonymous principal. Everybody can use it, so its credit would belong to
  /// everybody.
  func checkUser(caller : Principal) {
    if (caller.isAnonymous()) Runtime.trap("The anonymous principal cannot have credit");
  };
};
