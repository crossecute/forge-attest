# Several transactions from one producer

Ops repos often build one transaction per chain. Some run the script once per
chain with `--rpc-url`; others fork every chain inside one run and write a file for
each. Both go in one config, with the producer keys at the top, a `[[run]]` per
`forge script` call, and a `[[run.claim]]` per output file:

```toml
producer_repo   = "https://github.com/you/your-ops-repo"
producer_commit = "<40-hex commit sha>"

[[run]]
script  = "script/Upgrade.s.sol:Upgrade"
rpc_env = "BASE_RPC_URL"            # passed as --rpc-url; the URL is never printed

[[run.claim]]
output_path  = "txs/Upgrade-8453.json"
safe_network = "base"
safe_address = "0x<safe>"
safe_nonce   = "23"
expected_canonical_sha256 = "<sha256 of the canonical form>"
expected_safe_tx_hash     = "0x<safeTxHash>"
```

A claim takes the same keys as a
[flat claim](../README.md#pointing-it-at-your-own-repo), plus `live`, `safe_ui_prefix` and
`safe_tx_service_url`. A run takes `script`, `rpc_env`, `fork_block`, `senders` and
`unclaimed`.
[`attest.runs.example.toml`](../attest.runs.example.toml) is a commented example of
each kind of run.

Use `[run.env]` for non-secret producer inputs. Values are literal strings, with
no shell expansion. They override the inherited environment only for that run's
`forge config` and `forge script` calls. Each run's verdict records them, so keep
credentials in the external environment. `SAFE_API_KEY` is refused here and is
removed from producer setup and execution. Command lookup, shell startup and
loader settings (`PATH`, `IFS`, `BASH_ENV`, `ENV`, `SHELLOPTS`, `BASHOPTS`,
`CDPATH`, `GLOBIGNORE`, `LD_*`, `DYLD_*`, `GLIBC_TUNABLES`, `GCONV_PATH`,
`LIBPATH` and `SHLIB_PATH`) are reserved. Forge is resolved from the verifier's
environment before producer setup and invoked by that absolute path throughout.

```toml
[[run]]
script = "script/Upgrade.s.sol:Upgrade"

[run.env]
FOUNDRY_PROFILE = "ops"             # a profile defined in the producer's foundry.toml
UPGRADE_MODE = "implementation"

[[run.claim]]
output_path = "txs/Upgrade-8453.json"
# Safe identity and expected hashes belong to this claim, as above.
```

For a producer with npm dependencies, install Node and the pinned package manager
in the workflow, then use `producer_setup` to install inside the pinned clone:

```toml
producer_setup = "pnpm install --frozen-lockfile --ignore-scripts --config.node-linker=hoisted"
```

This uses the producer commit's lockfile. Dependency installation runs once,
before the individual runs and their environments.

Use `[run.defaults]` to share `input_format`, `batch_mode`, `safe_version` and
`multisend_address` across a run's claims. A claim can override any of them,
including setting an empty string to restore the tool's automatic behavior.
Defaults are resolved before validation and hashing. Safe addresses, chain IDs,
nonces, service settings, live-check exceptions and expected hashes stay on each
claim, so one script can produce transactions for several Safes and chains.

```toml
[[run]]
script = "script/UpgradeAll.s.sol:UpgradeAll"

[run.defaults]
input_format = "tx-builder"
safe_version = "1.3.0"

[[run.claim]]
output_path = "txs/Upgrade-ops.json"
chain_id = "8453"
safe_address = "0x<operations Safe>"
safe_nonce = "17"
expected_canonical_sha256 = "<canonical sha256>"
expected_safe_tx_hash = "0x<safeTxHash>"

[[run.claim]]
output_path = "txs/Upgrade-admin.json"
chain_id = "8453"
safe_address = "0x<admin Safe>"
safe_nonce = "17"
safe_version = "1.4.1"             # this Safe overrides the run's default
expected_canonical_sha256 = "<canonical sha256>"
expected_safe_tx_hash = "0x<safeTxHash>"
```

What changes with several claims:

- The producer is cloned once and `producer_setup` runs once. Each run's outputs
  are checked against that run alone, so a claim cannot be met by a file another
  run wrote.
- A run with `rpc_env` reads its chain id from that RPC, and every claim in it
  must be a transaction for that chain. The verdict records the chain and the
  block number at the time of the run, or `fork_block` when that is pinned. A run
  without one may fork chains itself; the producer controls those forks and must
  pin their blocks itself when historical reproduction is needed.
- Two claims for the same Safe, chain and nonce fail, since only one can execute.
- `live = false` marks a claim whose chain has no Transaction Service in the
  table. Its live check is skipped as a reviewed exception, also under
  `--require-live`.
- The run is `ATTESTED` only if every claim is. The verdict line and the job summary
  say how many claims were not checked against their queues, and mark each one.

A producer whose output depends on chain state reproduces only while that state
holds. A claim for an upgrade that checks its own preconditions, for example,
stops reproducing once the upgrade executes. Keep the `--json` verdict from before
execution as the record, or pin `fork_block` so the run always reads the same
state.

## Deploying from an EOA first

A common script deploys a contract from a hot wallet or Ledger, then builds a Safe
transaction that calls it. The Safe calldata then embeds an address that depends
on the deployer's nonce. Pin the block the run forks at and the addresses it may
send from, and the run re-derives the same address on every re-run:

```toml
[[run]]
script     = "script/DeployAndUpgrade.s.sol:DeployAndUpgrade"
rpc_env    = "MAINNET_RPC_URL"
fork_block = "21500000"                # the run forks here, not at the latest block
senders    = ["0x<deployer address>"]  # passed as --sender when there is one
```

No key is needed to attest. A simulation only needs the sender's address, so a
Ledger deployer is pinned by its address and the device stays unplugged. The
script must take the sender from `--sender` (a bare `vm.startBroadcast()`) or name
it (`vm.startBroadcast(0x…)`); one that reads a private key from the environment
cannot be re-run here. With several senders, the script must name each, since
forge takes one `--sender`. A run without `rpc_env` that calls `vm.broadcast` or
`vm.startBroadcast` fails, since forge records no transaction to check.

Pinning fixes what the script produced. It does not prove the deploy landed where
the script predicted: if the deployer sends anything else first, every address
moves, and the Safe tx would point at the wrong place. So for each transaction the
run simulated from a pinned sender, `attest.sh` finds the sender's real
transaction at that nonce on chain (through `rpc_env`) and checks it has the same
`to`, input and value, succeeded, and created the predicted contracts.

- A different transaction at that nonce, a revert, or a contract missing from the
  predicted address fails the run, with or without `--require-live`.
- A contract a sender creates in the script's own trace must be one forge's
  record predicts, or the run fails. Forge breaks this on chain id 10 (in 1.8.1
  and 1.8.7) and on 8453 (in 1.8.1 only): a salted `new` runs in the script as a
  CREATE2 from the sender, but is recorded and broadcast as a plain CREATE that
  deploys elsewhere ([foundry-rs/foundry#18048](https://github.com/foundry-rs/foundry/issues/18048)).
  On an affected chain, deploy through a factory call instead.
- A transaction not sent yet, or one the RPC cannot find, is a warning. It fails
  under `--require-live`, and `--attest` refuses to sign until it has landed.
- Finding a transaction reads the sender's nonce at past blocks, so the RPC must
  serve historical state from `fork_block` on (an archive node for an old block).

Pin a block at or after the sender's last transaction before the deploy, and
before the deploy itself. You can attest before deploying, then deploy with the
same script (`forge script … --ledger --sender 0x… --broadcast`), and re-run
with `--require-live` once it lands. A transaction the run simulates from an
address not in `senders`, or on a chain the script forks itself, fails.
