import Blob "mo:core/Blob";
import Error "mo:core/Error";
import Map "mo:core/Map";
import Principal "mo:core/Principal";
import Text "mo:core/Text";
import VarArray "mo:core/VarArray";
import ICRC84 "mo:icrc-84";

import ICRC1 "../../src/internal/icrc1-api";

/// A ledger for tests of many calls in random order.
module {
  /// Ledger with real balances. Its only caller is the canister `own`.
  /// `transfer_from` applies the rule of the DFINITY ledger: from == spender needs no allowance.
  public class Sim(own : Principal, initialFee : Nat) = self {
    /// The current fee.
    public var feeNow = initialFee;
    /// All other accounts have given an allowance.
    public var openAllowance = false;
    /// Tells for each transfer whether its answer is lost, i.e. the caller gets an error.
    public var loseAnswer : () -> Bool = func() = false;
    /// Whether transfers are executed if their answer is lost.
    public var executeLost = false;
    /// See `receivedLost`.
    let lost = Map.empty<Blob, Nat>();
    /// See `latestFee`.
    let fees = Map.empty<Blob, Nat>();
    /// Transfers to this account are burns, their fee is 0.
    public let minting : ICRC1.Account = {
      owner = Principal.fromBlob("mint");
      subaccount = null;
    };
    /// Balance of each account. The key is `k` of the account.
    public let bal = Map.empty<Blob, Nat>();
    /// The default subaccount.
    let zero = VarArray.repeat<Nat8>(0, 32).toBlob();
    /// Key of an account in `bal`. A missing subaccount equals 32 zero bytes.
    func k(a : ICRC1.Account) : Blob {
      let s = switch (a.subaccount) {
        case (?s) s;
        case null zero;
      };
      (debug_show (a.owner, s)).encodeUtf8();
    };
    /// Balance of an account.
    public func get(a : ICRC1.Account) : Nat = switch (bal.get(k(a))) {
      case (?x) x;
      case null 0;
    };
    /// Sets the balance of an account.
    public func set(a : ICRC1.Account, n : Nat) { bal.add(k(a), n) };
    /// Creates tokens.
    public func mint(a : ICRC1.Account, n : Nat) = set(a, get(a) + n);
    /// Deposit account of the user `p`.
    public func dep(p : Principal) : ICRC1.Account = {
      owner = own;
      subaccount = ?ICRC84.toSubaccount(p);
    };
    /// Main account of the service.
    public func main() : ICRC1.Account = {
      owner = own;
      subaccount = null;
    };
    /// Executes a transfer. `from` pays `n` plus the fee. A fee `f` that is not null must be right.
    func move(
      from : ICRC1.Account,
      to : ICRC1.Account,
      n : Nat,
      f : ?Nat,
    ) : {
      #Ok : Nat;
      #Err : {
        #BadFee : { expected_fee : Nat };
        #InsufficientFunds : { balance : Nat };
      };
    } {
      let feeNow = if (k(to) == k(minting)) 0 else self.feeNow;
      if (f != ?feeNow and f != null) return #Err(#BadFee { expected_fee = feeNow });
      let b = get(from);
      if (b < n + feeNow) return #Err(#InsufficientFunds { balance = b });
      set(from, b - n - feeNow);
      mint(to, n);
      fees.add(k(from), feeNow);
      #Ok 7;
    };
    /// The same as `move`. Returns null if the answer is lost, then `executeLost` decides whether
    /// it was executed.
    func moveOrLose(
      from : ICRC1.Account,
      to : ICRC1.Account,
      n : Nat,
      f : ?Nat,
    ) : ?{
      #Ok : Nat;
      #Err : {
        #BadFee : { expected_fee : Nat };
        #InsufficientFunds : { balance : Nat };
      };
    } {
      let isLost = loseAnswer();
      if (isLost and not executeLost) return null;
      let res = move(
        from,
        to,
        n,
        f,
      );
      switch res {
        case (#Ok _) if (isLost) {
          lost.add(k(to), receivedLost(to) + n);
          return null;
        };
        case (#Err _) {};
      };
      ?res;
    };
    /// Fee of the latest transfer from an account.
    public func latestFee(a : ICRC1.Account) : ?Nat = fees.get(k(a));
    /// Sum of all amounts that an account received by transfers with a lost answer.
    public func receivedLost(a : ICRC1.Account) : Nat = switch (lost.get(k(a))) {
      case (?x) x;
      case null 0;
    };
    /// Ledger function, see ICRC-1.
    public shared func fee() : async Nat { feeNow };
    /// Ledger function, see ICRC-1.
    public shared func balance_of(a : ICRC1.Account) : async Nat { get(a) };
    /// Ledger function, see ICRC-1.
    public shared func transfer(a : ICRC1.TransferArgs) : async ICRC1.TransferResult {
      let ?res = moveOrLose(
        {
          owner = own;
          subaccount = a.from_subaccount;
        },
        a.to,
        a.amount,
        a.fee,
      ) else throw Error.reject("answer lost");
      res;
    };
    /// Ledger function, see ICRC-2.
    public shared func transfer_from(a : ICRC1.TransferFromArgs) : async ICRC1.TransferFromResult {
      if (not openAllowance and k(a.from) != k({
        owner = own;
        subaccount = a.spender_subaccount;
      })) return #Err(#InsufficientAllowance { allowance = 0 });
      let ?res = moveOrLose(
        a.from,
        a.to,
        a.amount,
        a.fee,
      ) else throw Error.reject("answer lost");
      res;
    };
  };
};
