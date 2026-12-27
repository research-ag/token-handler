import R "mo:core/Result";

import Transfer "Transfer";
import ICRC1 "icrc1-api";

/// This module is built on top of icrc1-api.
/// It wraps the ICRC1 ledger API calls in try-catch blocks
/// and translates all async call errors into variants.
/// The purpose is that higher level code does not have to deal with try-catch blocks.
/// Higher level code can make calls to `async*` functions that are guaranteed to never throw.
///
/// The module also tries to simplify making the calls.
/// It reduces generality: `fee`, `memo` and `created_at_time` are always required and passed on to
/// the ledger. The last two are the `Transfer.Tag`.
///
/// Errors returned by the ledger are passed on unchanged. If the call itself fails then
/// `Transfer.classify` decides whether the ledger can have executed the transfer. This module does
/// not try to be smart about fees and does not try to auto-detect the ledger fee. It does not deal
/// with race conditions and concurrency issues between ledger calls.
///
/// This module is general-purpose. It is not specific to the TokenHandler.
module {
  /// Outcome of an `icrc1_transfer` call.
  public type TransferResult = Transfer.Outcome<ICRC1.TransferError>;

  /// Outcome of an `icrc2_transfer_from` call.
  public type TransferFromResult = Transfer.Outcome<ICRC1.TransferFromError>;

  /// Result of `balance_of`.
  public type BalanceResult = R.Result<Nat, { #CallIcrc1LedgerError }>;

  /// Result of `fetchFee`.
  public type FeeResult = R.Result<Nat, { #CallIcrc1LedgerError }>;

  /// Reads the fee from the ledger.
  public func fetchFee(api : ICRC1.API) : async* FeeResult {
    try {
      #ok(await api.fee());
    } catch (_) {
      #err(#CallIcrc1LedgerError);
    };
  };

  /// Reads the balance of an account.
  public func balance_of(api : ICRC1.API, a : ICRC1.Account) : async* BalanceResult {
    try {
      #ok(await api.balance_of(a));
    } catch (_) {
      #err(#CallIcrc1LedgerError);
    };
  };

  /// Transfers `amount` from a subaccount of the canister. `to` receives `amount`, the fee is
  /// charged on top.
  public func transfer(
    api : ICRC1.API,
    from_subaccount : ?ICRC1.Subaccount,
    to : ICRC1.Account,
    amount : Nat,
    fee : Nat,
    tag : Transfer.Tag,
  ) : async* TransferResult {
    let args = {
      from_subaccount;
      to;
      amount;
      fee = ?fee;
      memo = tag.memo;
      created_at_time = tag.created_at_time;
    };
    try {
      switch (await api.transfer(args)) {
        case (#Ok txid) #executed txid;
        case (#Err e) #refused e;
      };
    } catch (e) {
      Transfer.classify(e);
    };
  };

  /// Transfers `amount` with an allowance. `to` receives `amount`, the fee is charged on top.
  /// `spender` is the subaccount of the canister that the allowance was given to.
  public func transfer_from(
    api : ICRC1.API,
    from : ICRC1.Account,
    to : ICRC1.Account,
    amount : Nat,
    spender : ?ICRC1.Subaccount,
    fee : Nat,
    tag : Transfer.Tag,
  ) : async* TransferFromResult {
    let args = {
      spender_subaccount = spender;
      from;
      to;
      amount;
      fee = ?fee;
      memo = tag.memo;
      created_at_time = tag.created_at_time;
    };
    try {
      switch (await api.transfer_from(args)) {
        case (#Ok txid) #executed txid;
        case (#Err e) #refused e;
      };
    } catch (e) {
      Transfer.classify(e);
    };
  };
};
