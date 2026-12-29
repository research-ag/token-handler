import Error "mo:core/Error";
import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";
import ICRC84 "mo:icrc-84";

import Example "../icrc84";
import Ledger "ledger";
import Stranger "stranger";

/// The deployer of the service. It is both the admin and a user.
actor Test {
  /// Error message of `f`, `null` if it does not fail.
  func failure(f : () -> async* ()) : async* ?Text {
    try {
      await* f();
      null;
    } catch e ?e.message();
  };

  /// Called by `mops test`. Traps if a check fails.
  public func runTests() : async () {
    let ledgerA = await (with cycles = 1_000_000_000_000) Ledger.Ledger(10);
    let ledgerB = await (with cycles = 1_000_000_000_000) Ledger.Ledger(3);
    let service = await (with cycles = 1_000_000_000_000) Example.Example();
    let stranger = await (with cycles = 1_000_000_000_000) Stranger.Stranger(service);
    let a = Principal.fromActor(ledgerA);
    let b = Principal.fromActor(ledgerB);
    let user = Principal.fromActor(Test);
    let wallet = {
      owner = user;
      subaccount = null;
    };
    let depositAccount = {
      owner = Principal.fromActor(service);
      subaccount = ?ICRC84.toSubaccount(user);
    };

    // tokens
    assert (await service.registerToken(a)) == #Ok;
    assert (await service.registerToken(b)) == #Ok;
    assert (await service.registerToken(a)) == #Err(#AlreadyRegistered);
    assert (await service.registerToken(user)) == #Err(#CallLedgerError); // not a ledger
    assert (await service.icrc84_supported_tokens()).size() == 2;
    assert (await service.icrc84_token_info(a)) == {
      deposit_fee = 10;
      withdrawal_fee = 10;
      allowance_fee = 10;
    };
    assert (await service.icrc84_token_info(b)).deposit_fee == 3;

    // an empty list stands for all tokens, tokens without credit are included
    let all = await service.icrc84_query([]);
    assert all.size() == 2 and all[0].1 == {
      credit = 0;
      tracked_deposit = ?0;
    };

    // errors of the standard
    let invalid = {
      owner = user;
      subaccount = ?("short" : Blob);
    };
    assert (
      await* failure(func() : async* () { ignore await service.icrc84_token_info(user) })
    ) == ?"UnknownToken";
    assert (
      await* failure(func() : async* () { ignore await service.icrc84_query([a, user]) })
    ) == ?"UnknownToken";
    assert (
      await* failure(func() : async* () { ignore await service.icrc84_notify({ token = user }) })
    ) == ?"UnknownToken";
    assert (await* failure(func() : async* () {
      ignore await service.icrc84_withdraw({
        to = invalid;
        amount = 100;
        token = a;
        expected_fee = null;
      });
    })) == ?"InvalidSubaccount";

    // deposit via direct transfer
    await ledgerA.mint(depositAccount, 1_010);
    assert (await service.icrc84_notify({ token = a })) == #Ok({
      deposit_inc = 1_010;
      credit_inc = 1_000;
      credit = 1_000;
    });
    assert (await service.icrc84_notify({ token = b })) == #Ok({
      deposit_inc = 0;
      credit_inc = 0;
      credit = 0;
    });

    // deposit via an allowance
    await ledgerA.mint(wallet, 5_000);
    ignore await ledgerA.icrc2_approve({
      from_subaccount = null;
      spender = depositAccount;
      amount = 510;
    });
    let deposit = {
      token = a;
      amount = 500;
      from = wallet;
      expected_fee = null;
    };
    assert (
      await service.icrc84_deposit({ deposit with expected_fee = ?1 })
    ) == #Err(#BadFee({ expected_fee = 10 }));
    assert (
      await service.icrc84_deposit({ deposit with amount = 0 })
    ) == #Err(#AmountBelowMinimum({}));
    let #Ok({
      credit_inc = 500;
      credit = 1_500;
    }) = await service.icrc84_deposit({
      deposit with expected_fee = ?10;
    }) else Runtime.trap("deposit");
    let #Err(#TransferError _) = await service.icrc84_deposit(deposit) else Runtime.trap(
      "the allowance is used up"
    );

    // withdrawal
    let withdrawal = {
      to = {
        owner = user;
        subaccount = ?ICRC84.toSubaccount(user);
      };
      amount = 1_500;
      token = a;
      expected_fee = null;
    };
    assert (
      await service.icrc84_withdraw({ withdrawal with amount = 10 })
    ) == #Err(#AmountBelowMinimum({}));
    assert (
      await service.icrc84_withdraw({ withdrawal with amount = 1_501 })
    ) == #Err(#InsufficientCredit({}));
    assert (
      await service.icrc84_withdraw({ withdrawal with expected_fee = ?1 })
    ) == #Err(#BadFee({ expected_fee = 10 }));
    let #Ok(
      { amount = 1_490 }
    ) = await service.icrc84_withdraw(withdrawal) else Runtime.trap("withdrawal");
    assert (await ledgerA.icrc1_balance_of(withdrawal.to)) == 1_490;
    assert (await service.icrc84_query([a])) == [(a, {
      credit = 0;
      tracked_deposit = ?0;
    })];
    assert (await ledgerA.icrc1_balance_of({
      owner = Principal.fromActor(service);
      subaccount = null;
    })) == 0;

    // The ledger executes a transfer but returns an error: the user is not refunded, the admin
    // settles it.
    await ledgerB.mint(depositAccount, 103);
    ignore await service.icrc84_notify({ token = b });
    while ((await ledgerB.icrc1_balance_of(depositAccount)) > 0) {}; // consolidated
    await ledgerB.failAfterNextTransfer();
    let ?_ = await* failure(func() : async* () {
      ignore await service.icrc84_withdraw({
        withdrawal with amount = 100;
        token = b;
      });
    }) else Runtime.trap("must throw");
    assert (await service.icrc84_query([b]))[0].1.credit == 0;
    let events = await service.events(0);
    let (_, _, _, #error _) = events[events.size() - 1] else Runtime.trap("#error event expected");
    let (id, { kind }) = (await service.unresolved(b))[0];
    let #withdrawal { p } = kind else Runtime.trap("withdrawal expected");
    assert p == ?user;
    assert (await service.retryTransfer(b, id)) == #err(#RetriesNotAllowed);
    assert await service.resolveTransfer(b, id, true);
    assert not (await service.resolveTransfer(b, id, true)); // only once
    assert (await service.unresolved(b)) == [];

    // The same with a retry. The ledger does not execute the transfer a second time.
    await ledgerB.mint(depositAccount, 103);
    ignore await service.icrc84_notify({ token = b });
    while ((await ledgerB.icrc1_balance_of(depositAccount)) > 0) {}; // consolidated
    await ledgerB.failAfterNextTransfer();
    let ?_ = await* failure(func() : async* () {
      ignore await service.icrc84_withdraw({
        withdrawal with amount = 100;
        token = b;
      });
    }) else Runtime.trap("must throw");
    let received = await ledgerB.icrc1_balance_of(withdrawal.to);
    await service.allowRetries(b, true);
    let (id2, _) = (await service.unresolved(b))[0];
    let #ok(#executedBefore _) = await service.retryTransfer(b, id2) else Runtime.trap("retry");
    assert (await service.unresolved(b)) == [];
    assert (await ledgerB.icrc1_balance_of(withdrawal.to)) == received;

    // only the admin
    assert (await* failure(func() : async* () { await stranger.registerToken(a) })) != null;
    assert (await* failure(func() : async* () { await stranger.unfreeze(a) })) != null;
    assert (await* failure(func() : async* () { await stranger.events() })) != null;
    assert (await service.frozenTokens()) == [];
  };
};
