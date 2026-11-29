# Coinbase transaction and economic-cost handling

## Source data

For linked BTC, ETH and SOL, fetch the complete reviewed source cohort rather than just the visible staking wallet. The supported cohort includes the primary wallets, ETH funding/legacy ETH2 sources and the SOL funding source. A zero-balance legacy wallet can still contain purchases or staking movements needed for history. Retain each wallet-scoped transaction identity and the genuine capture timestamp.

## Fees and average cost

- An explicit buy fee is evidence. A documented buy total minus subtotal also establishes the fee exactly; a missing fee field does not necessarily mean that the fee amount is unknowable.
- Never estimate an unavailable fee from other transactions, an average fee rate, a market quote or the position's average cost. If the evidence cannot establish it, retain unknown status; the database's numeric zero sentinel does not establish a verified zero fee.
- The purchase total already includes its fee. Include that total once in paid capital; do not add the fee again.
- Paid acquisitions add capital and units. Sales remove units at the moving average cost. Verified internal staking/unstaking or ETH/ETH2 movements retain both source legs but do not add capital.
- Staking rewards and interest add net units without paid capital. Their receipt market value can be retained as a reference, but must not be added to economic invested principal. This naturally lowers the economic average cost. It does not establish a tax basis of zero.

## Existing-wallet initialization

Application installation is not a data import. Existing wallets need explicit source-cohort admission and, where original incoming acquisition costs are unavailable, a reviewed economic opening.

Use the actual current native holding, not an older initializer's assumed empty slot. Under one outer transaction and the native item/account/link locks, stage the complete cohort and validate it with `CoinbaseItem::Importer.require_admitted_history!`. `CoinbaseAccount::Processor#process(current_holding_id:)` can reconcile transactions and current basis without changing the existing holding's quantity, security, valuation or the account balance.

For an incomplete acquisition history, `preview_manual_basis_anchor(current_holding_id:)` and the matching explicit `manual_basis_anchor:` activation require a trusted, positive locked manual basis and a genuine source capture dated to that holding. A reconciliation to a later existing observation must independently account for intervening source activity and preserve the historical origin. Do not retimestamp evidence, erase a later holding, add old fees on top of an opening without knowing whether they are already included, or relabel this opening as a reconstructed original/tax basis.

Legacy date/currency corrections require their own exact source-to-native prestate check and retained audit, not a relaxed normal writer. Keep existing IDs, protected edits and unrelated wallets. Qualify the real operation through rollback, commit once and verify in a fresh process. Then exercise an ordinary API/current-position refresh and prove that source entries are not duplicated or replaced.

The admitted cohort and opening metadata are persistent financial lineage. Preserve them during upgrades. Routine refresh may append new rewards and transactions; it must not silently replace accepted facts, overwrite a later user lock or turn unknown gains into zero. Historical daily balance/price reconstruction is a separate operation from importing the transaction ledger/current basis.

Private captures, account IDs, one-off operators, receipts and host configuration are intentionally not published in this fork. See [setup](SETUP.md), [customizations](CUSTOMIZATIONS.md) and [upgrading](UPGRADING.md).
