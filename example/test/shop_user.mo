import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import Shop "../shop";
import Ledger "ledger";

/// Calls the shop and the ledger with its own principal.
actor class User(shop : Shop.Shop, ledger : Ledger.Ledger) = self {
  type Account = { owner : Principal; subaccount : ?Blob };

  public func depositAccount() : async Account { await shop.depositAccount() };
  public func notify() : async Nat { await shop.notify() };
  public func deposit(amount : Nat) : async Nat { await shop.deposit(amount) };
  public func buy() : async () { await shop.buy() };
  public func account() : async { credit : Nat; purchases : Nat } {
    await shop.account();
  };
  public func withdraw(amount : Nat) : async Nat {
    await shop.withdraw({ owner = Principal.fromActor(self); subaccount = null }, amount);
  };
  public func withdrawRevenue(amount : Nat) : async Nat {
    await shop.withdrawRevenue({ owner = Principal.fromActor(self); subaccount = null }, amount);
  };
  public func transfer(to : Account, amount : Nat) : async () {
    let #Ok _ = await ledger.icrc1_transfer({
      from_subaccount = null;
      to;
      amount;
      fee = null;
      memo = null;
      created_at_time = null;
    }) else Runtime.trap("transfer failed");
  };
  public func approve(spender : Account, amount : Nat) : async () {
    ignore await ledger.icrc2_approve({
      from_subaccount = null;
      spender;
      amount;
    });
  };
};
