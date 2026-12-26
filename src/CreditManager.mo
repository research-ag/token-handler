import Principal "mo:core/Principal";

import { Data; Entry } "Data";
import Types "types";

/// Credit of the pool, and changes of credit without a ledger call.
module {
  /// Events of this module.
  public type LogEvent = Types.CreditManagerLogEvent;

  /// The state of this module.
  public type CreditManager = Types.CreditManager;

  /// Creates the state of the manager. The pool is empty.
  public func new() : CreditManager {
    {
      var pool = 0;
    };
  };

  /// Returns the credit in the pool.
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
    assert entry.changeCredit(amount); // cannot fail, the credit increases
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
  /// It does not go to the pool, the caller must book it in `lockedFunds`.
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
  /// The caller must book it in `lockedFunds`.
  public func burnPool(self : CreditManager, amount : Nat) : Bool {
    if (amount > self.pool) return false;
    self.pool -= amount;
    true;
  };
};
