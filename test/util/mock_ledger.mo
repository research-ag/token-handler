import AsyncTester "mo:async-test";
import List "mo:core/List";

import ICRC1 "../../src/internal/icrc1-api";

/// A ledger for tests of single calls.
module {
  /// Ledger whose responses are staged by the test. `null` stands for a reject. A call without a
  /// staged response traps, hence a test that stages nothing asserts that no call is made. The
  /// arguments of all calls are recorded.
  public class MockLedger(key : Text) {
    /// Responses of `fee`.
    public let fee_ = AsyncTester.SimpleStageTester<Nat>(false, key # " fee", null);
    /// Responses of `balance_of`.
    public let balance_ = AsyncTester.SimpleStageTester<Nat>(false, key # " balance", null);
    /// Responses of `transfer`.
    public let transfer_ = AsyncTester.SimpleStageTester<ICRC1.TransferResult>(
      false,
      key # " transfer",
      null,
    );
    /// Responses of `transfer_from`.
    public let transfer_from_ = AsyncTester.SimpleStageTester<ICRC1.TransferFromResult>(
      false,
      key # " transfer_from",
      null,
    );

    /// Arguments of all calls of `balance_of`.
    let balanceArgs = List.empty<ICRC1.Account>();
    /// Arguments of all calls of `transfer`.
    let transferArgs = List.empty<ICRC1.TransferArgs>();
    /// Arguments of all calls of `transfer_from`.
    let transferFromArgs = List.empty<ICRC1.TransferFromArgs>();

    /// Arguments of the latest call.
    public func lastBalanceOf() : ?ICRC1.Account = balanceArgs.last();
    /// Arguments of the latest call.
    public func lastTransfer() : ?ICRC1.TransferArgs = transferArgs.last();
    /// Arguments of the latest call.
    public func lastTransferFrom() : ?ICRC1.TransferFromArgs = transferFromArgs.last();

    /// Returns the next staged response of `fee_`.
    public shared func fee() : async Nat {
      fee_.call_result(await* fee_.call());
    };

    /// Returns the next staged response of `balance_`.
    public shared func balance_of(args : ICRC1.Account) : async Nat {
      balanceArgs.add(args);
      balance_.call_result(await* balance_.call());
    };

    /// Returns the next staged response of `transfer_`.
    public shared func transfer(args : ICRC1.TransferArgs) : async ICRC1.TransferResult {
      transferArgs.add(args);
      transfer_.call_result(await* transfer_.call());
    };

    /// Returns the next staged response of `transfer_from_`.
    public shared func transfer_from(
      args : ICRC1.TransferFromArgs
    ) : async ICRC1.TransferFromResult {
      transferFromArgs.add(args);
      transfer_from_.call_result(await* transfer_from_.call());
    };

    /// Traps if a staged response was not used.
    public func dispose() {
      fee_.dispose();
      balance_.dispose();
      transfer_.dispose();
      transfer_from_.dispose();
    };
  };
};
