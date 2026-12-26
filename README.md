[![mops](https://oknww-riaaa-aaaam-qaf6a-cai.raw.ic0.app/badge/mops/token-handler)](https://mops.one/token-handler)
[![documentation](https://oknww-riaaa-aaaam-qaf6a-cai.raw.ic0.app/badge/documentation/token-handler)](https://mops.one/token-handler/docs)

# TokenHandler

## Overview

TokenHandler manages deposits and withdrawals of users on an ICRC-1 ledger. It is made for canisters that hold funds for many users, for example a DEX. It tracks the credit of each user and checks that its books are consistent.

## Features

- Deposit via direct transfer
- Deposit via an allowance (ICRC-2)
- Withdrawal from the credit of a user or from a shared pool
- Credit tracking per user
- Bookkeeping that survives traps in later code

## Links

The package is published on [MOPS](https://mops.one/token-handler) and [GitHub](https://github.com/research-ag/token-handler).

The API documentation can be found [here](https://mops.one/token-handler/docs/lib) on Mops.

For updates, help, questions, feedback and other requests related to this package join us on:

- [OpenChat group](https://oc.app/2zyqk-iqaaa-aaaar-anmra-cai)
- [Twitter](https://twitter.com/mr_research_ag)
- [Dfinity forum](https://forum.dfinity.org/)

## Build & test

You need an up-to-date version of `mops`. Then run:

```
git clone git@github.com:research-ag/token-handler.git
cd token-handler
mops install
mops test
```

### Formatting

To format the code, run:

```bash
npm install prettier prettier-plugin-motoko --no-save
npx prettier --plugin prettier-plugin-motoko --write '**/*.{mo,json,md}'
```

## Installation

In your project directory run:

```
mops add token-handler
```

The package requires moc 2.2.0 or newer.

## Usage

```motoko
import Principal "mo:core/Principal";
import TokenHandler "mo:token-handler";
import TokenHandlerContext "mo:token-handler/TokenHandlerContext";

persistent actor class Service(ledger : Principal) = self {
  // stable, one handler per ledger
  let handler = TokenHandler.new({
    ownPrincipal = Principal.fromActor(self);
    initialFee = 0;
    triggerOnNotifications = true;
  });

  // not stable, created again after each upgrade
  transient let ctx = TokenHandlerContext.new(
    handler,
    TokenHandler.buildLedgerApi(ledger),
    func(p : Principal, event : TokenHandler.LogEvent) {
      // store the event, #error events need the attention of an administrator
    },
  );

  // call this before the first deposit
  public func fetchFee() : async ?Nat {
    await* handler.fetchFee(ctx);
  };

  public shared ({ caller }) func notify() : async ?(Nat, Nat) {
    await* handler.notify(caller, ctx);
  };

  public query ({ caller }) func credit() : async Nat {
    handler.userCredit(caller);
  };
};

```

There are two complete [examples](https://github.com/research-ag/token-handler/tree/main/example) with tests and a walkthrough for a local network:

- [shop.mo](https://github.com/research-ag/token-handler/blob/main/example/shop.mo): users make deposits, pay with their credit and withdraw the rest. Start here.
- [icrc84.mo](https://github.com/research-ag/token-handler/blob/main/example/icrc84.mo): the [ICRC-84](https://github.com/research-ag/icrc-84) standard for several ledgers.

## Documentation

### Requirements

The ledger must support ICRC-1. Deposits via an allowance also need ICRC-2.

The ledger does not have to provide an indexer, a transaction history or an archive, because deposits are detected by balance. In particular, ICRC-3 is not required.

A service that supports several tokens needs one TokenHandler for each ledger.

### Options

| Property name          | Type      | Description                                                              |
| ---------------------- | --------- | ------------------------------------------------------------------------ |
| ownPrincipal           | Principal | Principal of the service.                                                |
| initialFee             | Nat       | Ledger fee until `fetchFee` is called.                                   |
| triggerOnNotifications | Bool      | If `true` then each new deposit schedules a consolidation automatically. |

Most functions also take a `TokenHandlerContext`. Always create it with `TokenHandlerContext.new`. Do not build the record by hand: the fee accounting depends on its callbacks.

### Credit

| Function        | Meaning                                                                                                        |
| --------------- | -------------------------------------------------------------------------------------------------------------- |
| `userCredit`    | Credit of one user. It changes with deposits, withdrawals, `creditUser` and `debitUser`.                       |
| `poolCredit`    | Credit of the service. `debitUser` moves credit from a user to the pool, `creditUser` from the pool to a user. |
| `handlerCredit` | Collected surcharges minus corrections for changed ledger fees. It can be negative.                            |

### Calling rules

- Do not hold several futures of the functions in this package and await them later. Await them one after the other, or place each one in its own self-call.
- `#err` from `withdrawFromCredit`, `withdrawFromPool` or `depositFromAllowance` means that no tokens were moved. A withdrawal has returned the credit.
- If one of these functions **throws** then the outcome of the transfer is unknown. **Do not refund the user.** An `#error` event with the details was logged.
- Events are logged after the operation was booked. Events of operations that run at the same time can therefore be logged in another order than they were booked, for example a withdrawal before the deposit that it was paid from. The sums are right once no operation is underway.

### Unknown outcomes

A ledger call can fail after the ledger has executed the transfer. Then TokenHandler keeps the amount reserved:

| Operation         | State after an unknown outcome                     | Settle with            |
| ----------------- | -------------------------------------------------- | ---------------------- |
| Withdrawal        | The amount stays in `lockedFunds`.                 | `resolveWithdrawal`    |
| Consolidation     | The user stays locked, `trackedDeposit` is `null`. | `resolveConsolidation` |
| Allowance deposit | Nothing is credited.                               | not available yet      |

To settle it, an administrator:

1. stops the canister and starts it again, so that no call is in flight,
2. looks the transfer up on the ledger,
3. calls the function with the values from the `#error` event.

### Frozen handler

The handler freezes itself if its books do not match or if a deposit account has lost tokens. Then `notify` returns `null`, `trigger` does nothing, and functions that transfer tokens or change credit trap. It stays frozen across upgrades. Investigate the reason, then call `unfreeze`.

Only administrators may be able to call `unfreeze`, `resolveWithdrawal` and `resolveConsolidation`.

### Fees

A fee consists of the ledger fee and a surcharge, which the service sets with `setSurcharge`.

| Operation                   | Fee                    | Who pays                                                  |
| --------------------------- | ---------------------- | --------------------------------------------------------- |
| Deposit via direct transfer | surcharge + ledger fee | Deducted from the credit when a new deposit is detected.  |
| Deposit via an allowance    | surcharge + ledger fee | The source account pays it on top of the credited amount. |
| Withdrawal from credit      | surcharge + ledger fee | Deducted from the amount, the recipient gets the rest.    |
| Withdrawal from pool        | ledger fee             | Deducted from the amount, the recipient gets the rest.    |

If a user adds tokens to a deposit that is not consolidated yet then no further fee is charged. The surcharges are added to the handler credit.

### Deposit via direct transfer

Each user has an individual deposit account. It is a subaccount of the service that is derived from the principal of the user in a publicly known way (`toSubaccount`).

1. The user transfers tokens to the deposit account.
2. The user notifies the service, which calls `notify`. TokenHandler reads the balance of the deposit account and credits the user.

Later the tokens are transferred from the deposit account to the main account of the service. This is called consolidation. It is scheduled by `notify` if `triggerOnNotifications` is set. The service should also call `trigger` regularly, for example with a timer, because a consolidation can fail.

🔗 [Structure visualization](https://github.com/research-ag/token-handler/assets/154005444/9e3c81db-2671-44ab-ba10-9c37febdaed9)

🔗 [Sequence diagram](https://github.com/research-ag/token-handler/assets/154005444/6c165fda-ac79-440d-8460-7dfdd114f15f)

### Deposit via an allowance

1. The user approves an allowance on the ledger. The spender is the service principal with the subaccount `toSubaccount(user)`, not the main account of the service.
2. The user asks the service to make the deposit, which calls `depositFromAllowance`.

The tokens go directly to the main account, so no consolidation is needed. The source account can belong to somebody else than the credited user, but not to the service.

An allowance cannot be used if:

- the ledger or the wallet of the user does not support ICRC-2
- the user wants to deposit directly from an exchange

🔗 [Structure visualization](https://github.com/research-ag/token-handler/assets/154005444/34ab07eb-6594-4cd5-82c0-e14b9d41bebe)

🔗 [Sequence diagram](https://github.com/research-ag/token-handler/assets/154005444/584600ec-b35d-464d-b731-4d6b0825ec52)

### Withdrawal

Tokens are transferred from the main account of the service to any account.

- `withdrawFromCredit` uses the credit of a user.
- `withdrawFromPool` uses the pool.

🔗 [Sequence diagram](https://github.com/research-ag/token-handler/assets/154005444/b6f3d737-4635-46bf-b667-509cf228cd3a)

### API documentation

Full API documentation can be found [here](https://mops.one/token-handler/docs/lib).

## Migration guide

### Upgrading from 0.0.4

Version 0.0.4 stored the result of `share()`. The current `TokenHandler` is a record that can be stored directly. Convert the old data with `Migration.migrateStableDataV1`:

```motoko
import Migration "mo:token-handler/Migration";

let handler = Migration.migrateStableDataV1(
  oldStableData, // : Migration.StableDataV1
  { ownPrincipal; triggerOnNotifications = true },
);

```

The function needs the principal of the canister, which is not available inside a `with migration` expression. Keep the old variable during the first upgrade and convert it in the actor body. Drop the variable in the next upgrade. Like an upgrade within version 0.0.4, the migration unfreezes a frozen handler.

## Implementation

| Module              | Description                                                                                           |
| ------------------- | ----------------------------------------------------------------------------------------------------- |
| lib                 | Public functions, invariant check, freezing                                                           |
| TokenHandlerContext | Connects a handler with its ledger and the log of the application                                     |
| Migration           | Converts stable data of version 0.0.4                                                                 |
| types               | State and event types                                                                                 |
| DepositManager      | Notifications and consolidation                                                                       |
| AllowanceManager    | Deposits via an allowance                                                                             |
| WithdrawalManager   | Withdrawals                                                                                           |
| CreditManager       | Pool and credit changes                                                                               |
| FeeManager          | Surcharge and the ledger fees reserved for queued deposits                                            |
| Data                | Registry with credit, deposit and lock of each user                                                   |
| icrc84-helper       | Tracks the ledger fee, amounts include the fee, deposit accounts are given by principal               |
| icrc1-agent         | Ledger calls that never throw, separates calls that were not executed from calls with unknown outcome |
| icrc1-api           | Types of an ICRC-1 and ICRC-2 ledger                                                                  |

Main dependencies (`types` and `icrc1-api` are used by most modules and left out):

```mermaid
flowchart TD
  X[TokenHandlerContext] --> L[lib]
  L --> D[DepositManager]
  L --> AM[AllowanceManager]
  L --> W[WithdrawalManager]
  L --> CM[CreditManager]
  L --> FM[FeeManager]
  D --> FM
  AM --> FM
  W --> FM
  W --> CM
  D --> A[icrc84-helper]
  AM --> A
  W --> A
  FM --> A
  CM --> DA[Data]
  FM --> DA
  D --> DA
  AM --> DA
  W --> DA
  A --> B[icrc1-agent]
  D --> B
  AM --> B
  W --> B
```

## Copyright

MR Research AG, 2023 - 2025

## Authors

Timo Hanke (timohanke), Andrii Stepanov (AStepanov25), Denys Kushnarov (reginleif888), Andy Gura (AndyGura)

## License

Apache-2.0
