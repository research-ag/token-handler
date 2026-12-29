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
mops format
npx prettier --write '**/*.{json,md}'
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
- An application that calls other canisters to move funds can use `classifyCallError` for errors of these calls. It tells whether a refund is safe.
- Events are logged after the operation was booked. Events of operations that run at the same time can therefore be logged in another order than they were booked, for example a withdrawal before the deposit that it was paid from. The sums are right once no operation is underway.

### Unknown outcomes

A ledger call can fail after the ledger has executed the transfer. Then TokenHandler stores the transfer until an administrator settles it. All such transfers are in `unresolvedTransfers`:

| Operation         | State until it is settled                          |
| ----------------- | -------------------------------------------------- |
| Withdrawal        | The amount stays in `lockedFunds`.                 |
| Consolidation     | The user stays locked, `trackedDeposit` is `null`. |
| Allowance deposit | Nothing is credited.                               |

There are two ways to settle a transfer:

- **Send it again** with `retryTransfer`. The request is exactly the same, with the same `created_at_time` and memo. A ledger that has executed it before answers that it is a duplicate, otherwise the ledger executes it now. In both cases the transfer is settled as executed, and the result tells which one it was: `#executedBefore` or `#executedNow`. Any other answer proves nothing, and the transfer stays in the list.
- **Look it up** on the ledger, then call `resolveTransfer` and tell whether the ledger has executed it. The memo of the transfer is `token-handler:` followed by its id.

|                                        | `retryTransfer`                               | `resolveTransfer` |
| -------------------------------------- | --------------------------------------------- | ----------------- |
| Ledger                                 | must detect duplicates                        | any               |
| Time limit                             | the time window of the ledger, often 24 hours | none              |
| The first request was not executed     | the transfer is executed now                  | it is cancelled   |
| Works after the ledger fee has changed | no                                            | yes               |
| Works while the handler is frozen      | no                                            | yes               |

`retryTransfer` must be allowed first with `allowRetries(true)`. **Do this only if the ledger detects duplicates as described in ICRC-1.** The DFINITY ledgers do. Some ledgers ignore `created_at_time`: there a retry can pay a second time. Others check the balance before they look for duplicates: there a consolidation that was executed stays in the list, because the deposit account is empty, and only `resolveTransfer` can settle it. TokenHandler never sends a transfer again by itself.

Each settled transfer is logged with a `#transferSettled` event. It tells whether the transfer was executed, and whether an administrator or a retry has settled it. An application that keeps its own records can correct them with this event.

Transfers that are still in flight are not in the list, and settled transfers are removed. The functions refuse both, so the canister does not have to be stopped and nothing can be settled twice.

### Pause after repeated failures

If a ledger fails for each transfer then every attempt leaves one more transfer to settle. Therefore TokenHandler pauses new transfers when three transfers have an unknown outcome and none was executed in between. It logs an `#error` event.

During the pause `withdrawFromCredit`, `withdrawFromPool` and `depositFromAllowance` return `#TemporarilyUnavailable`, and `trigger` does nothing. Nothing is sent, and credits do not change. Deposits by direct transfer are still detected and credited.

After 5 minutes one transfer is let through as a test. If its outcome is unknown too then the waiting time doubles, up to 5 hours and 20 minutes. The pause ends:

- when the ledger has executed a transfer, for example the test
- when `retryTransfer` returns `#executedNow`
- when an administrator calls `resumeTransfers`

`transfersPaused` tells whether transfers are paused. Transfers that are already in flight when the pause begins are not stopped, so more than three can have an unknown outcome.

### Frozen handler

The handler freezes itself if its books do not match or if a deposit account has lost tokens. It notices lost tokens when it reads the balance, or when the ledger refuses a consolidation with `#InsufficientFunds`. Then `notify` returns `null`, `trigger` does nothing, and functions that transfer tokens or change credit trap. It stays frozen across upgrades. Investigate the reason, then call `unfreeze`. If tokens are missing in a deposit account then it freezes again until the missing amount is sent to that account. The `#error` event contains the user and both amounts.

Only administrators may be able to call `unfreeze`, `resumeTransfers`, `allowRetries`, `retryTransfer` and `resolveTransfer`.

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

Thick arrows move tokens, thin arrows are calls:

```mermaid
flowchart LR
  U([User])
  subgraph C[Service canister]
    S[Service] --> T[TokenHandler]
  end
  subgraph L[Ledger]
    D[Deposit account of the user]
    M[Main account of the service]
  end
  U ==>|1. transfer| D
  U -->|2. notify| S
  T -->|3. read balance, 4. start consolidation| D
  D ==>|consolidation| M
```

The calls in detail:

```mermaid
sequenceDiagram
  actor U as User
  participant S as Service
  participant T as TokenHandler
  participant L as Ledger

  U->>L: transfer to the deposit account
  L-->>U: ok
  U->>S: notify
  S->>T: notify
  T->>T: lock the user
  T->>L: read balance of the deposit account
  L-->>T: balance
  opt new deposit, larger than the fee
    T->>T: record the deposit, credit the user
    T->>T: schedule the consolidation, if enabled
  end
  T->>T: unlock the user
  T-->>S: increase of deposit and credit
  S-->>U: increase of deposit and credit

  Note over T,L: Consolidation, scheduled by notify or started by trigger
  T->>T: lock the user
  T->>L: transfer from the deposit account to the main account
  alt executed
    L-->>T: ok
    T->>T: set the deposit to 0, unlock the user
  else not executed
    L-->>T: error
    T->>T: unlock the user, the deposit is tried again later
  else outcome unknown
    L--xT: call failed
    Note over T: the user stays locked until the transfer is settled
  end
```

### Deposit via an allowance

1. The user approves an allowance on the ledger. The spender is the service principal with the subaccount `toSubaccount(user)`, not the main account of the service.
2. The user asks the service to make the deposit, which calls `depositFromAllowance`.

The tokens go directly to the main account, so no consolidation is needed. The source account can belong to somebody else than the credited user, but not to the service.

An allowance cannot be used if:

- the ledger or the wallet of the user does not support ICRC-2
- the user wants to deposit directly from an exchange

Thick arrows move tokens, thin arrows are calls:

```mermaid
flowchart LR
  U([User])
  subgraph C[Service canister]
    S[Service] --> T[TokenHandler]
  end
  subgraph L[Ledger]
    A[Source account]
    M[Main account of the service]
  end
  U -->|1. approve| A
  U -->|2. request deposit| S
  T -->|3. start transfer from allowance| A
  A ==>|transfer| M
```

The calls in detail:

```mermaid
sequenceDiagram
  actor U as User
  participant S as Service
  participant T as TokenHandler
  participant L as Ledger

  U->>L: approve, the spender has the subaccount of the user
  L-->>U: ok
  U->>S: request deposit
  S->>T: depositFromAllowance
  T->>L: transfer from the source account to the main account
  alt executed
    L-->>T: ok
    T->>T: credit the user
    T-->>S: ok, credited amount and transaction index
  else not executed
    L-->>T: error
    T-->>S: err, nothing is credited
  else outcome unknown
    L--xT: call failed
    Note over T: nothing is credited until the transfer is settled
    T--xS: throws
  end
```

### Withdrawal

Tokens are transferred from the main account of the service to any account.

- `withdrawFromCredit` uses the credit of a user.
- `withdrawFromPool` uses the pool.

`withdrawFromCredit` in detail. `withdrawFromPool` works in the same way, but with the pool instead of the credit of the user:

```mermaid
sequenceDiagram
  actor U as User
  participant S as Service
  participant T as TokenHandler
  participant L as Ledger

  U->>S: request withdrawal
  S->>T: withdrawFromCredit
  T->>T: deduct the credit, add it to lockedFunds
  T->>L: transfer from the main account to the recipient
  alt executed
    L-->>T: ok
    T->>T: remove it from lockedFunds
    T-->>S: ok, transaction index and received amount
  else not executed
    L-->>T: error
    T->>T: remove it from lockedFunds, return the credit
    T-->>S: err, the user can try again
  else outcome unknown
    L--xT: call failed
    Note over T: the amount stays in lockedFunds until the transfer is settled
    T--xS: throws, do not refund the user
  end
```

### API documentation

Full API documentation can be found [here](https://mops.one/token-handler/docs/lib).

## Migration guide

### Upgrading from 0.0.4

Version 0.0.4 stored the result of `share()`. The current `TokenHandler` is a record that can be stored directly. Convert the old data with `Migration.migrateStableDataV1`:

```motoko
import Migration "mo:token-handler/Migration";

let handler = Migration.migrateStableDataV1(
  oldStableData, // : Migration.StableDataV1
  {
    ownPrincipal;
    triggerOnNotifications = true;
  },
);
```

The function needs the principal of the canister, which is not available inside a `with migration` expression. Keep the old variable during the first upgrade and convert it in the actor body. Drop the variable in the next upgrade. Like an upgrade within version 0.0.4, the migration unfreezes a frozen handler.

Transfers that were not finished in the old data are in `unresolvedTransfers` afterwards. They can be settled only with `resolveTransfer`:

- Each user that was locked has a consolidation there. If the ledger has no consolidation that is missing in the books then settle it as not executed, this only unlocks the user. The old data does not have the fee of the transfer, the migration takes the ledger fee that was known at that time.
- The old data has only the sum of the locked withdrawals. It is there as one withdrawal from the pool.

### Upgrading from a development version

Canisters that store the `TokenHandler` record of a commit from `04fedae` to `864b4c6` need `Migration.migrateStableDataV2`, because the record has new fields. The function can be called in a `with migration` expression:

```motoko
import Principal "mo:core/Principal";
import TokenHandler "mo:token-handler";
import Migration "mo:token-handler/Migration";

(
  with migration = func(old : { handler : Migration.StableDataV2 }) : {
    handler : TokenHandler.TokenHandler;
  } = { handler = Migration.migrateStableDataV2(old.handler) }
)
persistent actor class Service() = self {
  // the initial value is only used for a new canister
  let handler = TokenHandler.new({
    ownPrincipal = Principal.fromActor(self);
    initialFee = 0;
    triggerOnNotifications = true;
  });
};
```

Locked users and withdrawals are taken over in the same way as from version 0.0.4. A frozen handler stays frozen. The migration works only once. Remove the expression right after the upgrade, otherwise the next upgrade is refused. The data stays unchanged in that case.

If your application stores the events of the handler then the upgrade can be refused although the handler is migrated. `LogEvent` has the new case `#transferSettled`, and Motoko does not accept a new case in stored data that is mutable, for example in a `[var LogEvent]` or a `List`. Copy the events once in the same migration. The old type is `Migration.LogEventV2`, and each old event can be used as a `LogEvent`:

```motoko
import VarArray "mo:core/VarArray";
import TokenHandler "mo:token-handler";
import Migration "mo:token-handler/Migration";

func migrateEvents(old : [var Migration.LogEventV2]) : [var TokenHandler.LogEvent] {
  old.map<Migration.LogEventV2, TokenHandler.LogEvent>(func(event) = event);
};
```

## Implementation

Apps import only the modules in `src/`:

| Module              | Description                                                       |
| ------------------- | ----------------------------------------------------------------- |
| lib                 | Public functions, invariant check, freezing                       |
| TokenHandlerContext | Connects a handler with its ledger and the log of the application |
| Migration           | Converts stable data of older versions                            |

The modules in `src/internal/` are not part of the public interface and can change in any version:

| Module            | Description                                                                                          |
| ----------------- | ---------------------------------------------------------------------------------------------------- |
| types             | State and event types                                                                                |
| DepositManager    | Notifications and consolidation                                                                      |
| AllowanceManager  | Deposits via an allowance                                                                            |
| WithdrawalManager | Withdrawals                                                                                          |
| CreditManager     | Pool and credit changes                                                                              |
| FeeManager        | Surcharge and the ledger fees reserved for queued deposits                                           |
| Data              | Registry with credit, deposit and lock of each user                                                  |
| icrc84-helper     | Tracks the ledger fee, amounts include the fee, deposit accounts are given by principal              |
| Transfer          | Runs one transfer so that its bookkeeping cannot get lost, classifies failed calls, pauses transfers |
| Unresolved        | Settles transfers with an unknown outcome                                                            |
| icrc1-agent       | Ledger calls that never throw                                                                        |
| icrc1-api         | Types of an ICRC-1 and ICRC-2 ledger                                                                 |

Main dependencies (`types` and `icrc1-api` are used by most modules and left out):

```mermaid
flowchart TD
  X[TokenHandlerContext] --> L[lib]
  L --> D[DepositManager]
  L --> AM[AllowanceManager]
  L --> W[WithdrawalManager]
  L --> CM[CreditManager]
  L --> FM[FeeManager]
  L --> A[icrc84-helper]
  L --> DA[Data]
  L --> UN[Unresolved]
  UN --> D
  UN --> AM
  UN --> W
  UN --> T
  D --> FM
  AM --> FM
  W --> FM
  W --> CM
  D --> A
  AM --> A
  W --> A
  FM --> A
  CM --> DA
  FM --> DA
  D --> DA
  AM --> DA
  W --> DA
  A --> B[icrc1-agent]
  D --> B
  AM --> B
  W --> B
  D --> T[Transfer]
  AM --> T
  W --> T
  B --> T
```

## Copyright

MR Research AG, 2023 - 2026

## Authors

Timo Hanke (timohanke), Andrii Stepanov (AStepanov25), Denys Kushnarov (reginleif888), Andy Gura (AndyGura)

## License

Apache-2.0
