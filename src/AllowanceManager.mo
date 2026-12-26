import Error "mo:core/Error";
import Map "mo:core/Map";
import Nat "mo:core/Nat";
import Principal "mo:core/Principal";
import R "mo:core/Result";

import ICRC1 "icrc1-api";
import ICRC1Agent "icrc1-agent";
import ICRC84Helper "icrc84-helper";

import { Data; Entry } "Data";
import FeeManager "FeeManager";
import Types "types";

/// Deposits that the service draws from an allowance (ICRC-2).
module {
  /// Reasons why nothing was drawn.
  public type DepositFromAllowanceError = ICRC1.TransferFromError or {
    /// The ledger could not be called.
    #CallIcrc1LedgerError;
  };

  /// Response of `depositFromAllowance`.
  public type DepositFromAllowanceResponse = R.Result<(credited : Nat, txid : Nat), DepositFromAllowanceError>;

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
      var nextId = 0;
      unresolved = Map.empty<Nat, Types.AllowanceDeposit>();
    };
  };

  /// Transfers the specified amount from the user's allowance to the service, crediting the user accordingly.
  /// Before the call, the owner of `source` must approve an allowance. The spender is not the main account of the
  /// service, it is the account with the principal of the service and the subaccount `toSubaccount(p)`.
  /// `creditAmount` is the credit that `p` receives. `source` pays this amount plus the fee.
  ///
  /// #err means that nothing was drawn.
  /// Throws if the outcome is unknown. In that case nothing is credited, the deposit is added to `unresolved` and an
  /// #error event is logged. See `resolve`.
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

    let id = self.nextId;
    self.nextId += 1;
    let deposit : Types.AllowanceDeposit = {
      p;
      source;
      creditAmount;
      surcharge = surcharge_;
    };
    // true until the deposit is booked or known to have failed
    var open = true;

    // `finally` also runs if the code after the self-call traps, see WithdrawalManager.withdraw.
    try {
      // The self-call makes the ledger call and books its response, see WithdrawalManager.withdraw.
      // Nothing is booked before the call: if the outcome is unknown then the books do not contain the transfer.
      let res : ICRC1Agent.TransferFromResult = try {
        await async {
          let res = await* icrc84.draw(p, source, creditAmount + fee, ledgerFee, ctx);
          switch (res) {
            case (#ok _) { settle(self, data, deposit); open := false };
            case (#err(#CallOutcomeUnknown _)) {};
            case (#err _) open := false;
          };
          res;
        };
      } catch (e) {
        let failure = ICRC1Agent.classify(e);
        // the self-call did not run
        if (failure == #CallIcrc1LedgerError) open := false;
        #err(failure);
      };

      switch (res) {
        case (#ok txid) {
          logDrawn(deposit, ctx);
          #ok(creditAmount, txid);
        };
        case (#err(#CallOutcomeUnknown message)) {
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
    } finally if (open) self.unresolved.add(id, deposit);
  };

  /// Bookkeeping for an executed deposit. Must not trap.
  /// `creditAmount + surcharge` arrived in the main account, the ledger fee was paid by `source`.
  func settle(self : AllowanceManager, data : Data.Data<Principal>, d : Types.AllowanceDeposit) {
    self.totalCredited += d.creditAmount + d.surcharge;
    ignore data.entry(d.p).changeCredit(d.creditAmount);
    data.changeHandlerPool(d.surcharge);
  };

  /// Logs an executed deposit.
  func logDrawn({ p; creditAmount; surcharge } : Types.AllowanceDeposit, ctx : Types.TokenHandlerContext) {
    ctx.log(p, #allowanceDrawn { amount = creditAmount + surcharge; credited = creditAmount; surcharge });
  };

  /// Settles a deposit whose outcome was unknown, after an operator looked it up on the ledger.
  /// If it was executed then the user gets the credit, otherwise it is only forgotten.
  /// Returns false if `id` is not in `unresolved`, i.e. if the deposit is still in flight or was already settled.
  public func resolve(
    self : AllowanceManager,
    data : Data.Data<Principal>,
    id : Nat,
    executed : Bool,
    ctx : Types.TokenHandlerContext,
  ) : Bool {
    let ?deposit = self.unresolved.take(id) else return false;
    if (executed) {
      settle(self, data, deposit);
      logDrawn(deposit, ctx);
    };
    true;
  };

  /// Returns the total amount that was drawn from allowances (credited amounts plus surcharges, without ledger fees).
  public func state(self : AllowanceManager) : State = {
    totalCredited = self.totalCredited;
  };
};
