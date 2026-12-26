import Principal "mo:core/Principal";

import { Data; Entry } "Data";
import Types "types";

module {
  public type LogEvent = Types.CreditManagerLogEvent;

  public type CreditManager = Types.CreditManager;

  public func new() : CreditManager {
    {
      var pool = 0;
    };
  };

  public func poolBalance(self : CreditManager) : Nat = self.pool;

  /// Moves credit from the pool to the user. Returns false if the pool is too small.
  public func creditUser(
    self : CreditManager,
    data : Data.Data<Principal>,
    p : Principal,
    amount : Nat,
    ctx : Types.TokenHandlerContext,
  ) : Bool {
    if (amount > self.pool) return false;
    self.pool -= amount;

    let entry = data.entry(p);
    assert entry.changeCredit(amount);
    ctx.log(p, #credited(amount));
    true;
  };

  /// Moves credit from the user to the pool. Returns false if the user's credit is too small.
  public func debitUser(
    self : CreditManager,
    data : Data.Data<Principal>,
    p : Principal,
    amount : Nat,
    ctx : Types.TokenHandlerContext,
  ) : Bool {
    let entry = data.entry(p);
    if (not entry.changeCredit(-amount)) return false;

    self.pool += amount;
    ctx.log(p, #debited(amount));
    true;
  };

  /// Removes credit from a user for a withdrawal. Returns false if the credit is too small.
  public func burn(self : CreditManager, data : Data.Data<Principal>, p : Principal, amount : Nat) : Bool {
    ignore self;
    if (not data.entry(p).changeCredit(-amount)) return false;
    true;
  };

  /// Returns credit to the pool after a withdrawal that was not executed.
  public func changePool(self : CreditManager, amount : Nat) {
    self.pool += amount;
  };

  /// Removes credit from the pool for a withdrawal. Returns false if the pool is too small.
  public func burnPool(self : CreditManager, amount : Nat) : Bool {
    if (amount > self.pool) return false;
    self.pool -= amount;
    true;
  };
};
