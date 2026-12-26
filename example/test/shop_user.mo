import Principal "mo:core/Principal";
import Runtime "mo:core/Runtime";

import Shop "../shop";
import Ledger "ledger";

/// Calls the shop and the ledger with its own principal.
actor class User(shop : Shop.Shop, ledger : Ledger.Ledger) = self {
  /// An account on the ledger. A missing subaccount is the same as 32 zero bytes.
  type Account = {
    owner : Principal;
    subaccount : ?Blob;
  };

  /// Calls the shop, see `Shop.depositAccount`.
  public func depositAccount() : async Account { await shop.depositAccount() };
  /// Calls the shop, see `Shop.notify`.
  public func notify() : async Nat { await shop.notify() };
  /// Calls the shop, see `Shop.deposit`.
  public func deposit(amount : Nat) : async Nat { await shop.deposit(amount) };
  /// Calls the shop, see `Shop.buy`.
  public func buy() : async () { await shop.buy() };
  /// Calls the shop, see `Shop.account`.
  public func account() : async {
    credit : Nat;
    purchases : Nat;
  } {
    await shop.account();
  };
  /// Withdraws credit to the main account of this user.
  public func withdraw(amount : Nat) : async Nat {
    await shop.withdraw({
      owner = Principal.fromActor(self);
      subaccount = null;
    }, amount);
  };
  /// Tries to withdraw revenue to the main account of this user. Only the owner may do that.
  public func withdrawRevenue(amount : Nat) : async Nat {
    await shop.withdrawRevenue({
      owner = Principal.fromActor(self);
      subaccount = null;
    }, amount);
  };
  /// Transfers tokens of this user on the ledger. Traps if the ledger refuses.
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
  /// Gives `spender` an allowance for the tokens of this user.
  public func approve(spender : Account, amount : Nat) : async () {
    ignore await ledger.icrc2_approve({
      from_subaccount = null;
      spender;
      amount;
    });
  };
};
