import Principal "mo:core/Principal";

import Shop "../shop";
import Ledger "ledger";
import User "shop_user";

/// The deployer and therefore the owner of the shop.
actor Test {
  /// Returns true if `f` throws an error.
  func fails(f : () -> async* ()) : async* Bool {
    try {
      await* f();
      false;
    } catch _ true;
  };

  /// Called by `mops test`. Traps if a check fails.
  public func runTests() : async () {
    let ledger = await (with cycles = 1_000_000_000_000) Ledger.Ledger(10);
    let shop = await (with cycles = 1_000_000_000_000) Shop.Shop(
      Principal.fromActor(ledger),
      1_000,
    );
    let user = await (with cycles = 1_000_000_000_000) User.User(shop, ledger);
    let shopOwner = {
      owner = Principal.fromActor(Test);
      subaccount = null;
    }; // it has deployed the shop
    let wallet = {
      owner = Principal.fromActor(user);
      subaccount = null;
    };
    let main = {
      owner = Principal.fromActor(shop);
      subaccount = null;
    };
    await ledger.mint(wallet, 10_000);

    // nobody can make a deposit before the ledger fee is known
    assert await* fails(func() : async* () { ignore await user.notify() });
    await shop.init();

    // way 1: transfer and notify
    let depositAccount = await user.depositAccount();
    await user.transfer(depositAccount, 2_010);
    assert (await user.notify()) == 2_000; // the deposit pays the ledger fee of the consolidation

    // way 2: approve and deposit
    await user.approve(depositAccount, 1_010);
    assert (await user.deposit(1_000)) == 3_000;
    assert (
      await ledger.icrc1_balance_of(wallet)
    ) == 6_970; // 10_000 - (2_010 + ledger fee) - (1_000 + ledger fee)
    assert await* fails(
      func() : async* () { ignore await user.deposit(1_000) }
    ); // the allowance is used up

    // buy
    await user.buy();
    await user.buy();
    await user.buy();
    assert await* fails(func() : async* () { await user.buy() });
    assert (await user.account()) == {
      credit = 0;
      purchases = 3;
    };
    assert (await shop.status()).revenue == 3_000;

    // refund, only by the owner
    await shop.refund(Principal.fromActor(user));
    assert (await user.account()) == {
      credit = 1_000;
      purchases = 2;
    };

    // the deposit has been consolidated in the meantime, all funds are in the main account
    assert (await ledger.icrc1_balance_of(depositAccount)) == 0;
    assert (await ledger.icrc1_balance_of(main)) == 3_000;

    // withdrawal by the user and by the owner
    let before = await ledger.icrc1_balance_of(wallet);
    assert (await user.withdraw(600)) == 590;
    assert (await ledger.icrc1_balance_of(wallet)) == before + 590;
    assert await* fails(func() : async* () { ignore await user.withdraw(401) });
    assert await* fails(func() : async* () { ignore await user.withdrawRevenue(100) });
    assert (await shop.withdrawRevenue(shopOwner, 2_000)) == 1_990;
    assert (await ledger.icrc1_balance_of(shopOwner)) == 1_990;

    // The ledger executes a transfer but returns an error: the user is not refunded, the owner
    // settles it.
    await ledger.failAfterNextTransfer();
    assert await* fails(func() : async* () { ignore await user.withdraw(400) });
    assert (await user.account()).credit == 0;
    assert (await shop.status()).errors.size() == 1;
    let withdrawal = {
      p = ?Principal.fromActor(user);
      to = wallet;
      creditAmount = 400;
      withdrawn = 400;
    };
    let {
      withdrawals;
      consolidations;
    } = (await shop.status()).unresolved;
    let (id, _) = withdrawals[0];
    assert withdrawals == [(id, withdrawal)] and consolidations == [];
    assert await shop.resolveWithdrawal(id, true);
    assert not (await shop.resolveWithdrawal(id, true)); // only once
    assert (await user.account()).credit == 0;

    // The same for a deposit: the user gets the credit when the owner settles it.
    await user.approve(depositAccount, 510);
    await ledger.failAfterNextTransfer();
    assert await* fails(func() : async* () { ignore await user.deposit(500) });
    assert (await user.account()).credit == 0;
    let { allowanceDeposits } = (await shop.status()).unresolved;
    let (depositId, _) = allowanceDeposits[0];
    assert allowanceDeposits == [(depositId, {
      p = Principal.fromActor(user);
      source = wallet;
      creditAmount = 500;
      surcharge = 0;
    })];
    assert await shop.resolveAllowanceDeposit(depositId, true);
    assert not (await shop.resolveAllowanceDeposit(depositId, true)); // only once
    assert (await user.account()).credit == 500;
    assert (await user.withdraw(500)) == 490;

    let {
      revenue;
      frozen;
    } = await shop.status();
    assert revenue == 0 and not frozen;
    assert (await ledger.icrc1_balance_of(main)) == 0; // all tokens are accounted for
  };
};
