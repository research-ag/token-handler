import Error "mo:core/Error";
import Principal "mo:core/Principal";
import R "mo:core/Result";

import ICRC1 "icrc1-api";
import ICRC1Agent "icrc1-agent";
import ICRC84Helper "icrc84-helper";

import { Data; Entry } "Data";
import FeeManager "FeeManager";
import Types "types";

module {
  public type DepositFromAllowanceError = ICRC1.TransferFromError or {
    #CallIcrc1LedgerError;
  };

  public type DepositFromAllowanceResponse = R.Result<(credited : Nat, txid : Nat), DepositFromAllowanceError>;

  public type LogEvent = Types.AllowanceManagerLogEvent;

  public type State = {
    totalCredited : Nat;
  };

  public type AllowanceManager = Types.AllowanceManager;

  /// Creates the state of the manager. Nothing was drawn yet.
  public func new() : AllowanceManager {
    {
      var totalCredited = 0;
    };
  };

  /// Transfers the specified amount from the user's allowance to the service, crediting the user accordingly.
  /// Before the call, the owner of `source` must approve an allowance. The spender is not the main account of the
  /// service, it is the account with the principal of the service and the subaccount `toSubaccount(p)`.
  /// `creditAmount` is the credit that `p` receives. `source` pays this amount plus the fee.
  ///
  /// #err means that nothing was drawn.
  /// Throws if the outcome is unknown. In that case nothing is credited and an #error event is logged.
  public func depositFromAllowance(
    self : AllowanceManager,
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
    if (source.owner == ctx.ownPrincipal) return #err(#GenericError { error_code = 0; message = "source account is owned by the service" });
    if (not ICRC84Helper.isValidAccount(source)) return #err(#GenericError { error_code = 0; message = "invalid subaccount" });

    let surcharge_ = feeManager.surcharge;
    let fee = feeManager.fee(icrc84);

    switch (expectedFee) {
      case null {};
      case (?f) if (f != fee) return #err(#BadFee { expected_fee = fee });
    };

    let ledgerFee = feeManager.ledgerFee(icrc84);
    ignore ctx.assertInvariant();

    // The self-call makes the ledger call and books its response, see WithdrawalManager.withdraw.
    // Nothing is booked before the call: if the outcome is unknown then the books do not contain the transfer.
    let res : ICRC1Agent.TransferFromResult = try {
      await async {
        let res = await* icrc84.draw(p, source, creditAmount + fee, ledgerFee, ctx);
        if (res.isOk()) {
          // `creditAmount + surcharge_` arrived in the main account, the ledger fee was paid by `source`
          self.totalCredited += creditAmount + surcharge_;
          ignore data.entry(p).changeCredit(creditAmount);
          data.changeHandlerPool(surcharge_);
        };
        res;
      };
    } catch (e) #err(ICRC1Agent.classify(e));

    switch (res) {
      case (#ok txid) {
        ctx.log(
          p,
          #allowanceDrawn {
            amount = creditAmount + surcharge_;
            credited = creditAmount;
            surcharge = surcharge_;
          },
        );
        #ok(creditAmount, txid);
      };
      case (#err(#CallOutcomeUnknown message)) {
        let text = "Allowance deposit outcome unknown: " # debug_show {
          p;
          source;
          creditAmount;
          surcharge = surcharge_;
          message;
        };
        ctx.log(p, #error text);
        throw Error.reject(text);
      };
      // the ledger reports its own fee, translate it to the allowance fee
      case (#err(#BadFee { expected_fee })) {
        if (await* icrc84.refreshFee(res, ledgerFee, ctx)) {
          return #err(#GenericError { error_code = 0; message = "the ledger requires fee " # debug_show expected_fee # " for this source" });
        };
        #err(#BadFee { expected_fee = feeManager.fee(icrc84) });
      };
      case (#err(#BadBurn x)) #err(#BadBurn x);
      case (#err(#InsufficientFunds x)) #err(#InsufficientFunds x);
      case (#err(#InsufficientAllowance x)) #err(#InsufficientAllowance x);
      case (#err(#CreatedInFuture x)) #err(#CreatedInFuture x);
      case (#err(#Duplicate x)) #err(#Duplicate x);
      case (#err(#TemporarilyUnavailable)) #err(#TemporarilyUnavailable);
      case (#err(#GenericError x)) #err(#GenericError x);
      case (#err(#CallIcrc1LedgerError)) #err(#CallIcrc1LedgerError);
    };
  };

  /// Returns the total amount that was drawn from allowances (credited amounts plus surcharges, without ledger fees).
  public func state(self : AllowanceManager) : State = {
    totalCredited = self.totalCredited;
  };
};
