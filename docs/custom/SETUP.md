# Setup and tests

Use an isolated development environment and synthetic data. Follow the repository's [development instructions](../../README.md) and [Docker hosting guide](../hosting/docker.md) for prerequisites, configuration and secrets management. Never publish configuration containing credentials or reuse live data for tests. Preserve existing encryption keys when operating an existing installation.

## Development

From the repository root, install the Ruby version specified in `.ruby-version`, PostgreSQL and Redis, configure a private local environment using the supplied example, then run the documented setup:

```sh
cp .env.local.example .env.local
bin/setup
bin/dev
```

`bin/setup` changes the local development database; use only an isolated target and inspect the script first. Configure provider integrations using the upstream guide. Trade Republic authentication expires normally and requires manual reauthentication; do not persist a PIN or configure unattended re-login. The expiry-triggered sync job is removed; normal short-lived session-cookie refresh is unchanged.

Governed Coinbase publication requires explicit source-cohort admission and, where necessary, a verified forward-basis migration. Discovery is not automatic authority to publish. Validate legacy records against the installation's current holdings before enabling refresh; deployment-specific repair tools/private inputs are not shipped here. See [Coinbase initialization and economics](COINBASE.md) and [customizations](CUSTOMIZATIONS.md). After initialization, verify an ordinary API/current-position refresh with unchanged source-entry IDs, not just a successful one-off import.

## Normal image build

From the repository root, using its Dockerfile and an appropriately configured Docker builder:

```sh
docker build -t sure-custom:local .
```

Record the resulting image digest and source commit/tree. A successful build is not financial or production acceptance; follow the hosting guide for separately configured services and secrets. Do not substitute a public image for a qualified custom image.

## Tests

Run against dedicated test services and synthetic fixtures, with the same dependencies and runtime as the candidate. From the repository root:

```sh
bin/rubocop
bin/rails test
DISABLE_PARALLELIZATION=true bin/rails test:system
```

Run the JavaScript tests recursively where Node is available:

```sh
python3 -c 'from pathlib import Path; import subprocess; files=sorted(Path("test/javascript").rglob("*_test.mjs")); assert files; subprocess.run(["node", "--test", *map(str, files)], check=True)'
```

Some tests require browser tooling, network access or specific services; inspect and report prerequisites, skips and failures. Run focused provider, authentication, account-lifecycle, financial-history and migration/rollback tests as well. Final-image synthetic financial tests and independent fixture cleanup are separate gates; never treat these commands alone as live authorization.

## Optional gold

The [optional gold adapter](../../contrib/physical-gold/README.md) includes reusable source, synthetic tests and placeholder-only configuration/units. A normal image build neither installs nor schedules it. Integrate, test and operate it separately; verify its fixed-quantity assumptions and drain its scheduler before changing its account, quantity or performing a restore/upgrade. Preserve any existing installation's lock and marker compatibility. Keep purchase cost, current spot and historical reference prices distinct.
