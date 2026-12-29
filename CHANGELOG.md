# Token-handler changelog

## 0.1.0

- Breaking: `TokenHandler` is a stable record with module functions. Use `Migration.migrateStableDataV1` for data from 0.0.4, and `migrateStableDataV2` for the record of a development version
- Breaking: the public modules are `lib`, `TokenHandlerContext` and `Migration`. All others are in `src/internal/`. The response and error types of withdrawals and allowance deposits are now exported by `lib`
- Require moc 2.2.0, which fixes `finally` clauses that did not run
- Each transfer runs in its own self-call together with its bookkeeping. A trap in later code cannot undo it
- Withdrawals and allowance deposits throw if the outcome of the transfer is unknown. The credit is not returned in this case
- Store transfers with an unknown outcome. Add `unresolvedTransfers` to find them and `resolveTransfer` to settle each of them once
- Add `retryTransfer`, which sends such a transfer again. It is off until the application calls `allowRetries`, because it is safe only with a ledger that detects duplicates. The result tells whether the tokens were moved by the retry or before
- Breaking: add the event `#transferSettled` for each transfer that was settled with `resolveTransfer` or `retryTransfer`. An application that stores events in mutable data has to copy them once, see the migration guide
- Add `classifyCallError`, which tells whether a failed call of the application can have had an effect
- All transfers have a `created_at_time` and a unique memo, `token-handler:` followed by a number
- Add the missing error `#TooOld` to the response of `depositFromAllowance`
- Pause new transfers after three unknown outcomes without a success in between. The pause ends when a test transfer is executed. Add `transfersPaused` and `resumeTransfers`
- Freeze the handler if the ledger refuses a consolidation because tokens are missing in the deposit account
- `trigger` stops if the handler is frozen in the meantime
- Add `unfreeze`
- Do not accept accounts of the service as source of an allowance deposit, reject malformed subaccounts
- User transfers do not change the tracked ledger fee directly, the fee is read from the ledger
- A deposit that cannot be consolidated does not block other deposits
- `notify` detects all decreased deposits and always releases its lock
- `trackedDeposit` returns `null` only while the principal is locked
- `depositFromAllowance` returns the allowance fee (including surcharge) in `#BadFee`
- `state()` includes allowance deposits in the consolidated balance
- Rewrite the README and complete the API comments
- Fix traps in `state()`, in the invariant check and after a fee change during a consolidation
- Bump `core` to `2.6.2` and `icrc-84` to `0.1.4`; dev-dependency `async-test` to `0.1.0`
- Rewrite the ICRC-84 example: follow the standard for empty token lists, tokens without credit and error messages; only the admin can register tokens; refuse the anonymous principal; add functions to settle unknown outcomes and to unfreeze
- Add an example of a shop, tests for the examples, and a README with a walkthrough
- Replace dfx with mops and icp-cli
- Remove the dev container
- README: replace the outdated diagram images with Mermaid diagrams

## 0.0.4

- Fix missing data in upgrade persistence (bugfix)

## 0.0.3

- Update the example to updated icrc-84 package

## 0.0.2

- Use new async-test 0.0.1 from mops

## 0.0.1

- Initial version
