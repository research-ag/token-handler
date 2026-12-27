# TokenHandler examples

| Example                | Shows                                                                                                                                                     |
| ---------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [shop.mo](shop.mo)     | A shop with one product and one token. **Start here.** Users make deposits, pay with their credit and withdraw the rest, the owner withdraws the revenue. |
| [icrc84.mo](icrc84.mo) | The [ICRC-84](https://github.com/research-ag/icrc-84) standard for several tokens, with one TokenHandler per ledger. The basis for a DEX or a wallet.     |

Both examples also show:

- how the handler is stored, so that credits survive an upgrade
- that the ledger fee is read before the first deposit
- a timer that repeats failed consolidations
- what happens if the outcome of a transfer is unknown, and how an administrator sends it again or settles it
- why the anonymous principal must not have credit

## How the shop uses TokenHandler

| Step                        | Function of the shop        | Function of TokenHandler | Credit of the user | Pool     |
| --------------------------- | --------------------------- | ------------------------ | ------------------ | -------- |
| Deposit via direct transfer | `depositAccount`, `notify`  | `notify`                 | + amount - fee     |          |
| Deposit via an allowance    | `depositAccount`, `deposit` | `depositFromAllowance`   | + amount           |          |
| Purchase                    | `buy`                       | `debitUser`              | - price            | + price  |
| Refund                      | `refund`                    | `creditUser`             | + price            | - price  |
| Withdrawal by the user      | `withdraw`                  | `withdrawFromCredit`     | - amount           |          |
| Withdrawal by the owner     | `withdrawRevenue`           | `withdrawFromPool`       |                    | - amount |

Only deposits and withdrawals call the ledger. A purchase only moves credit inside the canister: it is fast, costs no ledger fee, and cannot fail halfway.

## Run the tests

You need `mops`. The [tests](test) deploy the examples together with a small test ledger on PocketIC. They are named `*.replica.mo`, not `*.test.mo`, so that `mops test` in the root directory does not pick them up.

```bash
cd example
mops install
mops test replica
```

## Try it locally

You need `mops` and [icp-cli](https://www.npmjs.com/package/@icp-sdk/icp-cli) with `ic-wasm`:

```
npm install -g @icp-sdk/icp-cli @icp-sdk/ic-wasm
```

The local network has an ICP ledger, and each identity that exists when the network starts gets ICP. All amounts are in units of 0.00000001 ICP. The commands are run in the directory `example`.

### 1. Deploy

Create two identities for testing, start the network and deploy. `owner` becomes the owner of the shop.

```bash
icp identity new owner --storage plaintext
icp identity new alice --storage plaintext
icp network start -d
icp deploy --identity owner
icp canister call shop init '()' --identity owner
```

A product costs 1 ICP. The price and the ledger are set in [icp.yaml](icp.yaml).

### 2. Make a deposit

Alice asks for her deposit account and transfers 2 ICP to it. She adds the ledger fee of 0.0001 ICP, which the shop pays later to move the deposit to its main account. Then she notifies the shop. The result is her credit.

```bash
LEDGER=ryjl3-tyaaa-aaaaa-aaaba-cai
ACCOUNT=$(icp canister call shop depositAccount '()' --identity alice | tr -d '(),')
icp canister call $LEDGER icrc1_transfer "(record { to = $ACCOUNT; amount = 200_010_000 })" --identity alice
icp canister call shop notify '()' --identity alice
```

The other way is an allowance. The spender is the same account. Alice approves 1 ICP and the ledger fee, and the shop draws it.

```bash
icp canister call $LEDGER icrc2_approve "(record { spender = $ACCOUNT; amount = 100_010_000 })" --identity alice
icp canister call shop deposit '(100_000_000)' --identity alice
```

### 3. Buy and refund

Alice has a credit of 3 ICP and buys two products. The owner takes one back.

```bash
ALICE=$(icp identity principal --identity alice)
icp canister call shop buy '()' --identity alice
icp canister call shop buy '()' --identity alice
icp canister call shop refund "(principal \"$ALICE\")" --identity owner
icp canister call shop account '()' --identity alice
```

### 4. Withdraw

Alice withdraws her credit of 2 ICP and the owner withdraws the revenue of 1 ICP. Both receive the amount minus the ledger fee.

```bash
OWNER=$(icp identity principal --identity owner)
icp canister call shop withdraw "(record { owner = principal \"$ALICE\" }, 200_000_000)" --identity alice
icp canister call shop withdrawRevenue "(record { owner = principal \"$OWNER\" }, 100_000_000)" --identity owner
icp canister call shop status '()' --identity owner
```

### 5. The ICRC-84 example

The admin registers the ICP ledger. After that, deposits and withdrawals work like above. The deposit account has the same subaccount as in the shop, because it only depends on the principal of Alice, but another owner.

`tracked_deposit` is `null` while the deposit is moved to the main account.

```bash
icp canister call icrc84 registerToken "(principal \"$LEDGER\")" --identity owner
icp canister call icrc84 icrc84_token_info "(principal \"$LEDGER\")"
ACCOUNT="record { owner = principal \"$(icp canister status icrc84 --id-only)\"; ${ACCOUNT#*;}"
icp canister call $LEDGER icrc1_transfer "(record { to = $ACCOUNT; amount = 100_010_000 })" --identity alice
icp canister call icrc84 icrc84_notify "(record { token = principal \"$LEDGER\" })" --identity alice
icp canister call icrc84 icrc84_query '(vec {})' --identity alice
```

### 6. Clean up

```bash
icp network stop
icp identity delete alice
icp identity delete owner
```

## Before you use this in production

- The deployer is the only administrator. Use your own access control.
- `icrc84.mo` stores all events forever. Limit or archive them.
- Every user can cause ledger calls, which cost cycles. Consider a rate limit or a minimum deposit.
- `shop.mo` allows retries because the ICP ledger detects duplicates. Check this before you use another ledger.
- Watch the `#error` events, and read "Unknown outcomes" and "Frozen handler" in the [README of the package](../README.md).

In your own project, install the package with `mops add token-handler` instead of the path in [mops.toml](mops.toml).
