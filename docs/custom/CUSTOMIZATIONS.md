# Customizations

This fork starts from Sure `v0.7.6-hotfix.1`, upstream commit `4b549c6e72c98d76352cd0645bca585e012ce424`. Changes in a working tree are candidates until committed, built and tested; these descriptions are contracts to verify, not claims that a deployment has occurred.

## Coinbase

- Paginate wallet discovery. Preserve complete governed wallet membership, including zero-balance and legacy sources, and retain wallet-scoped activity occurrences and native identities. Refuse missing, incomplete or materially changed accepted evidence rather than silently publishing partial history.
- Account for fees once, paired internal transfers and cashless crypto subledgers. Reward receipts increase quantity without treating their receipt market value as contributed capital. Original cost and realized gains remain unknown when evidence is incomplete; forward-only baselines are explicit policy, not historical or tax basis.
- Bind settlement to verified exact-date FX. Reacquire genuine UTC closing marks with bounded requests and revalidate them at publication; cached provisional status is not authority for a close. Missing evidence must not become zero or an assumed exchange rate.
- Preserve manual valuation and ownership boundaries. Bind closed history and gain displays to activity/publication lineage; withhold stale gains after changed source facts until the current processor and history publication establish a coherent generation.
- Serialize or reject stale links, relinks, unlinks, remapping and concurrent publication; preserve unrelated accounts and concurrent manual-basis edits.

Governed Coinbase accounts require explicit source-cohort admission and, where applicable, a verified forward-basis migration. Wallet discovery alone does not grant publication authority. For an existing installation, qualify against its actual current holdings and source generation before enabling ordinary refresh; never erase a holding or overwrite a current mark to fit an older migration. Deployment-specific data migration tools and private account inputs are not included in this fork. [Fee evidence, staking economics and existing-wallet initialization](COINBASE.md) describe the native contracts and verification path.

## Trade Republic

- Respect server-issued authentication expiry and require normal reauthentication. No PIN persistence, unattended re-login or expiry-triggered sync jobs. Ordinary short-lived broker session refresh remains part of the connector. Fence stale login generations and bind QR polling/cancellation to the actual challenge.
- Prefer standard market prices; accept broker fallback only with valid positive finite price, actual currency/date and eligible prior-only FX. Current repricing is not fresh broker activity or historical portfolio reconstruction.
- Capture and route the whole position group and cash before atomic current-position/balance publication. Refuse stale routes, partial groups and failed first-buy empties. Preserve edited, excluded, locked and reconciled records; equivalent replay retains protected native fields and conflicting replay rolls back siblings. Legacy ISIN rematching checks protected entries and trades before updates.
- The additive position-snapshot migration requires explicit migration and rollback tests on isolated data before any deployment.

## Shared providers and account lifecycle

Yahoo uses a truthful Sure client identity, query2, no retries and instance pacing. Missing provider data remains unavailable, not a guessed substitute. Persisted account routes are checked before destructive link operations; holding publication preserves concurrent manual basis and treats a supported zero differently from unknown. Review all related UI, JavaScript, locales, schema, migrations and tests together.

## Scope limits

The shared account chart keeps upstream layout, tooltip positioning, ordinary drag selection and the noninteractive no-data state. Do not add chart layout, styling or empty-history interaction features as part of connector work. Its remaining custom rendering guards only handle genuinely unavailable financial values without inventing zero or crashing. Trade Republic's login JavaScript/template changes implement its challenge-bound authentication protocol; they are not a visual redesign.

External one-off financial-operation dispatchers and deployment-specific custody are not part of this fork's application feature set. Installing the application does not execute a separate historical import or repair. Validate those operations independently on their exact inputs and implementation.

The optional gold updater is included as a separate external adapter under [contrib/physical-gold](../../contrib/physical-gold/README.md), with placeholder-only configuration and synthetic tests. Inclusion does not install or enable it. See [setup](SETUP.md) and [upgrading](UPGRADING.md).
