import Error "mo:core/Error";
import R "mo:core/Result";
import Text "mo:core/Text";

import ICRC1 "icrc1-api";

/// This module is built on top of icrc1-api.
/// It wraps the ICRC1 ledger API calls in try-catch blocks
/// and translates all async call errors into Error variants.
/// The purpose is that higher level code does not have to deal with try-catch blocks.
/// Higher level code can make calls to `async*` functions that are guaranteed to never throw.
///
/// The module also tries to simplify making the calls.
/// It reduces generality by not allowing `memo` and `created_at_time` to be set.
/// They are always set to `null`.
/// The `fee` argument is always required and passed on to the ledger.
///
/// Errors returned by the ledger are passed on unchanged.
/// If the call itself fails then `classify` decides whether the ledger can have executed the transfer.
/// This module does not try to be smart about fees and does not try to auto-detect the ledger fee.
/// It does not deal with race conditions and concurrency issues between ledger calls.
///
/// This module is general-purpose. It is not specific to the TokenHandler.
module {
  /// Error of a transfer that has no response from the ledger, see `classify`.
  public type CallFailure = {
    /// The call was not executed by the ledger, nothing was transferred.
    #CallIcrc1LedgerError;
    /// The call failed but the ledger may have executed the transfer. The value is the error message.
    #CallOutcomeUnknown : Text;
  };

  /// Classifies an error thrown by an update call. In doubt the answer is #CallOutcomeUnknown.
  public func classify(e : Error) : CallFailure {
    // the call could not be sent, or the system rejected it before the callee ran
    if (e.isCleanReject()) return #CallIcrc1LedgerError;
    let m = e.message();
    if (e.code() == #canister_error) {
      // System messages for a callee that is stopped, stopping or lacks the method. They are not specified, if they
      // change then we fall through to the safe side. A trap text cannot imitate them, it is prefixed with "IC0503: ".
      let stopped = m.startsWith(#text "Canister ") and (m.endsWith(#text " is stopped") or m.endsWith(#text " is stopping"));
      if (stopped or m.startsWith(#text "IC0536: ")) return #CallIcrc1LedgerError;
    };
    // the callee ran: it may have rejected or trapped after it committed the transfer
    #CallOutcomeUnknown(m);
  };

  /// Error of an `icrc1_transfer` call.
  public type TransferError = ICRC1.TransferError or CallFailure;

  /// Error of an `icrc2_transfer_from` call.
  public type TransferFromError = ICRC1.TransferFromError or CallFailure;

  /// Result of `transfer`. `#ok` contains the transaction index.
  public type TransferResult = R.Result<Nat, TransferError>;

  /// Result of `transfer_from`. `#ok` contains the transaction index.
  public type TransferFromResult = R.Result<Nat, TransferFromError>;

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

  /// Transfers `amount` from a subaccount of the canister. `to` receives `amount`, the fee is charged on top.
  public func transfer(
    api : ICRC1.API,
    from_subaccount : ?ICRC1.Subaccount,
    to : ICRC1.Account,
    amount : Nat,
    fee : Nat,
  ) : async* TransferResult {
    let args = {
      from_subaccount;
      to;
      amount;
      fee = ?fee;
      memo = null;
      created_at_time = null;
    };
    try {
      R.fromUpper(await api.transfer(args));
    } catch (e) {
      #err(classify(e));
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
  ) : async* TransferFromResult {
    let args = {
      spender_subaccount = spender;
      from;
      to;
      amount;
      fee = ?fee;
      memo = null;
      created_at_time = null;
    };
    try {
      R.fromUpper(await api.transfer_from(args));
    } catch (e) {
      #err(classify(e));
    };
  };
};
