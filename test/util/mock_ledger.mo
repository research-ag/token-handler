import List "mo:core/List";

import AsyncTester "mo:async-test";

import ICRC1 "../../src/icrc1-api";

module {
  /// Ledger whose responses are staged by the test. `null` stands for a reject.
  /// A call without a staged response traps, hence a test that stages nothing asserts that no call is made.
  /// The arguments of all calls are recorded.
  public class MockLedger(key : Text) {
    public let fee_ = AsyncTester.SimpleStageTester<Nat>(false, key # " fee", null);
    public let balance_ = AsyncTester.SimpleStageTester<Nat>(false, key # " balance", null);
    public let transfer_ = AsyncTester.SimpleStageTester<ICRC1.TransferResult>(false, key # " transfer", null);
    public let transfer_from_ = AsyncTester.SimpleStageTester<ICRC1.TransferFromResult>(false, key # " transfer_from", null);

    let balanceArgs = List.empty<ICRC1.Account>();
    let transferArgs = List.empty<ICRC1.TransferArgs>();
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
    public shared func transfer_from(args : ICRC1.TransferFromArgs) : async ICRC1.TransferFromResult {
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
