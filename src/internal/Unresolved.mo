import Map "mo:core/Map";
import Nat "mo:core/Nat";
import { type Result } "mo:core/Types";

import AllowanceManager "AllowanceManager";
import DepositManager "DepositManager";
import Transfer "Transfer";
import WithdrawalManager "WithdrawalManager";
import ICRC1 "icrc1-api";
import Types "types";

/// Settles transfers whose outcome is unknown: by the decision of an administrator, or by sending
/// the same request to the ledger again.
module {
  /// Reasons why `retry` did not settle a transfer.
  public type RetryError = {
    /// The application has not allowed retries, see `allowRetries`. Nothing was sent.
    #RetriesNotAllowed;
    /// There is no unresolved transfer with this id. It is in flight, settled or never existed.
    #NotFound;
    /// The transfer comes from migrated data, its request is not known. Nothing was sent.
    #NotRepeatable;
    /// The outcome is still unknown. The value is the answer of the ledger or the error of the
    /// call. The transfer stays unresolved.
    #StillUnknown : Text;
  };

  /// How a retry settled a transfer. The values are transaction indices.
  public type RetrySuccess = {
    /// The ledger had not executed the transfer before. The tokens were moved by this retry.
    #executedNow : Nat;
    /// The ledger had executed the transfer before. This retry moved nothing.
    #executedBefore : Nat;
  };

  /// Response of `retry`.
  public type RetryResponse = Result<RetrySuccess, RetryError>;

  /// Bookkeeping for a transfer with a known outcome. Must not trap.
  func book(self : Types.TokenHandler, transfer : Types.Transfer, executed : Bool) {
    switch (transfer.kind) {
      case (#withdrawal w) self.withdrawalManager.book(
        self.data,
        self.creditManager,
        w,
        executed,
      );
      case (#consolidation c) self.depositManager.book(
        self.ledger,
        self.data,
        self.feeManager,
        c,
        transfer.fee,
        executed,
      );
      case (#allowanceDeposit d) self.allowanceManager.book(self.data, d, executed);
    };
  };

  /// Logs the change of the books, if there is one, and that the transfer is settled.
  func log(
    id : Nat,
    transfer : Types.Transfer,
    executed : Bool,
    by : {
      #administrator;
      #retry;
    },
    ctx : Types.TokenHandlerContext,
  ) {
    let kind = transfer.kind;
    switch kind {
      case (#withdrawal w) WithdrawalManager.log(w, executed, ctx);
      case (#consolidation c) DepositManager.log(
        c,
        transfer.fee,
        executed,
        ctx,
      );
      case (#allowanceDeposit d) AllowanceManager.log(d, executed, ctx);
    };
    let user = switch kind {
      case (#withdrawal { p = ?p } or #consolidation { p } or #allowanceDeposit { p }) p;
      case (#withdrawal { p = null }) Types.noUser();
    };
    ctx.log(user, #transferSettled {
      id;
      kind;
      executed;
      by;
    });
  };

  /// Settles a transfer after an administrator looked it up on the ledger. Returns false if `id` is
  /// not unresolved, i.e. if the transfer is still in flight or was already settled. Returns false
  /// also for a consolidation that cannot have been executed because the deposit is smaller than
  /// the fee. This happens only with migrated data.
  public func resolve(
    self : Types.TokenHandler,
    id : Nat,
    executed : Bool,
    ctx : Types.TokenHandlerContext,
  ) : Bool {
    let ?transfer = self.transfers.unresolved.get(id) else return false;
    switch (transfer.kind) {
      case (#consolidation { deposit }) if (executed and transfer.fee > deposit) return false;
      case _ {};
    };
    self.transfers.unresolved.remove(id);
    book(self, transfer, executed);
    log(
      id,
      transfer,
      executed,
      #administrator,
      ctx,
    );
    true;
  };

  /// Sends the request of an unresolved transfer to the ledger again.
  ///
  /// Only two answers settle the transfer: the ledger has executed it now, or it reports a
  /// duplicate, so it executed the earlier request. All other answers prove nothing. Ledgers check
  /// the fee or the balance before they look for duplicates, hence they can refuse the request with
  /// another error although they have executed the earlier one.
  ///
  /// During the call the transfer is in flight: it is not in `unresolved`, so it cannot be settled
  /// or sent a second time.
  public func retry(
    self : Types.TokenHandler,
    id : Nat,
    ctx : Types.TokenHandlerContext,
  ) : async* RetryResponse {
    if (not self.transfers.retriesAllowed) return #err(#RetriesNotAllowed);
    let ?transfer = self.transfers.unresolved.get(id) else return #err(#NotFound);
    if (transfer.createdAt == null) return #err(#NotRepeatable);
    self.transfers.unresolved.remove(id);
    var duplicate = false;

    await* self.transfers.run<ICRC1.TransferFromError, RetryResponse>(
      id,
      transfer,
      true,
      func(tag) : async* Transfer.Outcome<ICRC1.TransferFromError> {
        // the errors of `icrc1_transfer` are a subset of the errors of `icrc2_transfer_from`
        let outcome : Transfer.Outcome<ICRC1.TransferFromError> = switch (transfer.kind) {
          case (#withdrawal w) await* WithdrawalManager.send(
            w,
            transfer.fee,
            tag,
            ctx,
          );
          case (#consolidation c) await* DepositManager.send(
            c,
            transfer.fee,
            tag,
            ctx,
          );
          case (#allowanceDeposit d) await* AllowanceManager.draw(
            d,
            transfer.fee,
            tag,
            ctx,
          );
        };
        switch outcome {
          case (#refused(#Duplicate { duplicate_of })) {
            duplicate := true;
            #executed duplicate_of;
          };
          case _ outcome;
        };
      },
      func(outcome) {
        book(self, transfer, outcome == #executed);
        // A duplicate does not show that the ledger can execute transfers again.
        if (outcome == #executed and not duplicate) self.transfers.resume();
      },
      func(outcome) : async* RetryResponse {
        let text = switch outcome {
          case (#executed txid) {
            log(
              id,
              transfer,
              true,
              #retry,
              ctx,
            );
            return #ok(if duplicate #executedBefore txid else #executedNow txid);
          };
          case (#refused error) debug_show error;
          case (#notCalled) "the ledger could not be called";
          case (#unknown message) message;
        };
        ctx.log(
          Types.noUser(),
          #error("Outcome still unknown after a retry: " # debug_show {
            id;
            message = text;
          }),
        );
        #err(#StillUnknown text);
      },
      ctx,
    );
  };
};
