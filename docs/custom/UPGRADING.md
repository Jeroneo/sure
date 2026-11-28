# Upgrading the fork

The starting point is Sure `v0.7.6-hotfix.1`, upstream commit `4b549c6e72c98d76352cd0645bca585e012ce424`. Establish exact commit identities before any merge; do not assume a newer release contains equivalent financial behavior.

## Maintain a reviewable series

Keep feature commits cohesive: provider compatibility and discovery; Coinbase activity/economics/history; Trade Republic authentication/valuation/protected replay; shared account lifecycle and UI; migrations and their focused tests; documentation. Overlapping files may require dependent commits: each commit should explain its dependencies, preserve required behavior and remain reviewable. Never commit secrets, financial source material, private receipts or runtime state. Do not claim a feature commit exists until the actual history confirms it.

## Upgrade checklist

1. Fetch upstream, choose and record the exact release and commit, inspect release notes and migration changes, and create a dedicated upgrade branch from the custom branch. Record the fork parent and candidate tree.
2. Compare upstream implementation against [customizations](CUSTOMIZATIONS.md); identify behavior already upstream and retain any stricter occurrence, fee, unknown-basis, FX, close-price, lineage, protected-record and atomic-publication contracts. Avoid blindly duplicating an equivalent fix or replacing a richer path with a partial one.
3. Merge or rebase deliberately. Inspect every conflict and non-conflicting upstream change affecting providers, authentication, models, shared route/lock ordering, chart/UI/JavaScript, locales, tests, schema and migrations. Preserve attribution and licenses. Review dependent commits together; no assertion weakening or fixture-only production exceptions.
4. Run isolated native model/controller/provider and JavaScript regressions, lint, system/browser tests, migration and rollback tests, and a normal Docker build as in [setup](SETUP.md). Record exact source tree, image digest, command results, failures and skips. Run financial replay/rollback and concurrent protected-record tests with synthetic fixtures on the exact candidate image. A prior image or mock-only pass cannot clear new bytes.
5. Review deployment-specific secrets, volumes, existing encryption keys, migration compatibility and operational recovery policy separately. Stop on uncertain writes or unknown commit outcome; independently reconcile before retry. Never assume image rollback reverses database writes.
6. Review the optional external gold adapter separately; its source is included under `contrib/physical-gold`, but it is not installed or activated automatically. Preserve the incumbent lock identity independently of its notes marker. Verify scheduler drain and account/quantity assumptions before any relevant change.

Check deleted files as well as modified files: the old Trade Republic expiry-triggered callback/job must not return during a merge. For a layered hotfix image, omitting a deleted file from `COPY` does not remove its inherited copy; explicitly remove it and verify absence in the final image. Prefer a normal full-source build for future releases. Qualify the real container startup and stop contract, not only a shell-launched server; preserve nonzero or uncertain lifecycle outcomes and never repeat completed migrations to repair deployment metadata.

Keep operational data admission separate from code upgrades. Validate the actual current holding slots, source cohort, forward-basis origin and protected manual records before a legacy-data migration. Do not force an older empty-slot migration onto an installation with newer current holdings. Preserve fail-closed behavior until the correct migration is qualified.

Deployment, migrations and any separate one-off financial application each need their own authorization and verification. An application release does not imply that external repair tools have run or that a historical import has completed.
