import Error "mo:core/Error";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import R "mo:core/Result";

import {
  Data;
  Entry;
} "Data";
import FeeManager "FeeManager";
import Transfer "Transfer";
import ICRC1Agent "icrc1-agent";
import ICRC1 "icrc1-api";
import ICRC84Helper "icrc84-helper";
import Types "types";

/// Deposits that the service draws from an allowance (ICRC-2).
module {
  /// Reasons why nothing was drawn.
  public type DepositFromAllowanceError = ICRC1.TransferFromError or {
    /// The ledger could not be called.
    #CallIcrc1LedgerError;
  };

  /// Response of `depositFromAllowance`.
  public type DepositFromAllowanceResponse = R.Result<(
    credited : Nat,
    txid : Nat,
  ), DepositFromAllowanceError>;

  /// Events of this module.
  public type LogEvent = Types.AllowanceManagerLogEvent;

  /// Totals returned by `state`.
  public type State = {
    /// Sum of all amounts that arrived in the main account: credits plus surcharges.
    totalCredited : Nat;
  };

  /// The state of this module.
  public type AllowanceManager = Types.AllowanceManager;

  /// Creates the state of the manager. Nothing was drawn yet.
  public func new() : AllowanceManager {
    {
      var totalCredited = 0;
    };
  };

  /// Transfers the specified amount from the user's allowance to the service, crediting the user
  /// accordingly. Before the call, the owner of `source` must approve an allowance. The spender is
  /// not the main account of the service, it is the account with the principal of the service and
  /// the subaccount `toSubaccount(p)`. `creditAmount` is the credit that `p` receives. `source`
  /// pays this amount plus the fee.
  ///
  /// #err means that nothing was drawn. #TemporarilyUnavailable can come from the ledger, or it
  /// means that transfers are paused, see `Transfer.isPaused`. Throws if the outcome is unknown. In
  /// that case nothing is credited, the deposit is stored in `transfers` and an #error event is
  /// logged. See the module `Unresolved`.
  public func depositFromAllowance(
    self : AllowanceManager,
    transfers : Transfer.Transfers,
    icrc84 : ICRC84Helper.Ledger,
    data : Data.Data<Principal>,
    feeManager : FeeManager.FeeManager,
    p : Principal,
    source : ICRC1.Account,
    creditAmount : Nat,
    expectedFee : ?Nat,
    ctx : Types.TokenHandlerContext,
  ) : async* DepositFromAllowanceResponse {
    // The source must be an external account, never an account of the service.
    if (source.owner == ctx.ownPrincipal) return #err(#GenericError {
      error_code = 0;
      message = "source account is owned by the service";
    });
    if (not ICRC84Helper.isValidAccount(source)) return #err(#GenericError {
      error_code = 0;
      message = "invalid subaccount";
    });

    let surcharge_ = feeManager.surcharge;
    let fee = feeManager.fee(icrc84);

    switch (expectedFee) {
      case null {};
      case (?f) if (f != fee) return #err(#BadFee { expected_fee = fee });
    };

    if (not transfers.mayStart()) return #err(#TemporarilyUnavailable);

    let ledgerFee = icrc84.fee();
    ignore ctx.assertInvariant();

    let deposit : Types.AllowanceDeposit = {
      p;
      source;
      creditAmount;
      surcharge = surcharge_;
    };
    let (id, transfer) = transfers.create(#allowanceDeposit deposit, ledgerFee);

    // Nothing is booked before the call: if the outcome is unknown then the books do not contain
    // the transfer.
    await* transfers.run<ICRC1.TransferFromError, DepositFromAllowanceResponse>(
      id,
      transfer,
      false,
      func(tag) : async* ICRC1Agent.TransferFromResult {
        await* draw(
          deposit,
          ledgerFee,
          tag,
          ctx,
        );
      },
      func(outcome) = book(
        self,
        data,
        deposit,
        outcome == #executed,
      ),
      func(outcome) : async* DepositFromAllowanceResponse {
        switch outcome {
          case (#unknown message) {
            let text = "Allowance deposit outcome unknown: " # debug_show {
              id;
              p;
              source;
              creditAmount;
              surcharge = surcharge_;
              message;
            };
            ctx.log(p, #error text);
            throw Error.reject(text);
          };
          case (#executed txid) {
            log(deposit, true, ctx);
            #ok(creditAmount, txid);
          };
          case (#notCalled) #err(#CallIcrc1LedgerError);
          // the ledger reports its own fee, translate it to the allowance fee
          case (#refused(#BadFee { expected_fee })) {
            if (await* icrc84.refreshFee(ledgerFee, ctx)) {
              return #err(#GenericError {
                error_code = 0;
                message = "the ledger requires fee " # debug_show expected_fee # " for this source";
              });
            };
            #err(#BadFee { expected_fee = feeManager.fee(icrc84) });
          };
          case (#refused error) #err(error);
        };
      },
      ctx,
    );
  };

  /// Makes the ledger call of a deposit.
  public func draw(
    d : Types.AllowanceDeposit,
    fee : Nat,
    tag : Transfer.Tag,
    ctx : Types.TokenHandlerContext,
  ) : async* ICRC1Agent.TransferFromResult {
    await* ICRC84Helper.draw(
      d.p,
      d.source,
      d.creditAmount + d.surcharge + fee,
      fee,
      tag,
      ctx,
    );
  };

  /// Bookkeeping for a deposit with a known outcome. If it was not executed then there is nothing
  /// to do. Otherwise `creditAmount + surcharge` arrived in the main account, the ledger fee was
  /// paid by `source`. Must not trap.
  public func book(
    self : AllowanceManager,
    data : Data.Data<Principal>,
    d : Types.AllowanceDeposit,
    executed : Bool,
  ) {
    if (not executed) return;
    self.totalCredited += d.creditAmount + d.surcharge;
    ignore data.entry(d.p).changeCredit(d.creditAmount);
    data.changeHandlerPool(d.surcharge);
  };

  /// Logs the end of a deposit. There is no event if it was not executed.
  public func log({
    p;
    creditAmount;
    surcharge;
  } : Types.AllowanceDeposit, executed : Bool, ctx : Types.TokenHandlerContext) {
    if (executed) ctx.log(p, #allowanceDrawn {
      amount = creditAmount + surcharge;
      credited = creditAmount;
      surcharge;
    });
  };

  /// Returns the total amount that was drawn from allowances (credited amounts plus surcharges,
  /// without ledger fees).
  public func state(self : AllowanceManager) : State = {
    totalCredited = self.totalCredited;
  };
};
