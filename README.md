# forge-attest

[![attest](https://github.com/crossecute/forge-attest/actions/workflows/attest.yml/badge.svg)](https://github.com/crossecute/forge-attest/actions/workflows/attest.yml)

**Prove that a Gnosis Safe transaction is exactly the output of a specific Forge
script, and was not changed on its way to the Safe.**

`forge-attest` is a GitHub Action for CI/CD pipelines. Add it as a step in a
workflow and the step fails unless every active check below passes (see
[GitHub Action](#github-action)). The action wraps one
script, `attest.sh`, which also runs locally (see [Usage](#usage)).

An ops or treasury team builds a Safe transaction with a Forge script in one repo,
then submits the resulting JSON to a Safe for signers to approve. That leaves a
question no signer can answer: *is the thing in the Safe queue really what the
script produced, or was it edited in between?* `forge-attest` answers it by
re-deriving everything from a pinned commit and comparing hashes. It uses
[`safe-tx-hashes-util`](https://github.com/pcaversaccio/safe-tx-hashes-util) for the
live comparison.

```
 ATTESTED  the submitted Safe tx is exactly the output of script/BuildSafeTx.s.sol:BuildSafeTx@df1d6f369294
```

## How it proves it

A claim in [`attest.toml`](attest.toml) names a producer repo, a pinned commit, the
script it runs, and the exact outputs that commit must produce. Given one,
`./attest.sh` runs five independent checks, each layered on the last:

| # | Check | Answers | How |
|---|-------|---------|-----|
| 1 | **Source integrity** | Is this the genuine, unmodified output of *that* script version? | Clone the producer at the pinned commit, re-run its Forge script, and assert the emitted JSON's `sha256` equals the pinned value. |
| 2 | **Canonical integrity** | Does it describe the same transaction, whatever the producer's formatting? | Fold the JSON into one canonical `SafeTx` and assert *its* `sha256` matches. Stable across timestamps, key order and hex casing. Use this pin when a producer does not emit the same bytes every run. |
| 3 | **Hash derivation (cast)** | Does that map to exactly one Safe tx? | Recompute the EIP-712 `safeTxHash` from the canonical form with `cast`; assert it equals the pinned `expected_safe_tx_hash`. |
| 4 | **Hash cross-check (Solidity)** | Is the derivation itself trustworthy? | A `forge test` re-reads the *producer's* JSON, redoes the folding and recomputes the same hash in Solidity, asserting it agrees with #3 and the pinned value. No single implementation is trusted, and normalisation itself is covered. |
| 5 | **Live integrity** | Is the tx *actually queued in the Safe* the same one? | Run `safe-tx-hashes-util` against the Safe Transaction Service (`--network --address --nonce`) and assert the queued tx's hash equals the script-derived hash, and that no other tx is queued at that nonce. |

Before those, the run itself is checked. File-based claims must be written during
this run, not copied from committed output. Captured requests and Zeus traces
must come from this run's transport or traces. Every other file
it writes must be claimed or listed as `unclaimed`, apart from forge's own build
files and run records. A run that simulates
transactions from an EOA (a deploy under `vm.startBroadcast`) is refused unless it
pins the fork block and the senders. Without those pins the deployed address
follows the deployer's live nonce, so Safe calldata that embeds it cannot be
re-derived later. With them, each simulated transaction must also be the one the
sender actually sent at that nonce (see [Deploying from an EOA
first](#deploying-from-an-eoa-first)).

If all active checks pass, the Safe tx is provably the script's output. The verdict
calls it the submitted or queued transaction only when the live check read it from a
[trusted service's](#which-service-is-believed) queue, and otherwise says the queue
was not checked. If
anything was changed (the script, the JSON, or the queued tx) at least one hash
diverges. The run then prints **`NOT ATTESTED`** and exits non-zero. It does the
same when no `expected_*` hash is pinned, since nothing then ties the output to one
anyone reviewed.

## Usage

```bash
./attest.sh                       # uses ./attest.toml
./attest.sh --config my.toml      # a different claim
./attest.sh --require-live        # fail (don't skip) if the live check can't run
./attest.sh --json                # machine-readable verdict on stdout
./attest.sh --keep                # keep the temp clone and out/run.*/ for inspection
./attest.sh --attest -- --ledger  # also sign off and submit it (see below)
```

Requirements: `git`, `foundry` (`forge` + `cast`), `jq`, `sha256sum`, `bash`, and
`curl` for `--attest`.

Exit code is the verdict: `0` attested, `1` not.

### Which service is believed

The live check asks Safe's Transaction Service for `safe_network`. A claim can name
another with `safe_tx_service_url`, and the environment can with
`SAFE_TX_SERVICE_URL`, which applies to any claim that names none. A claim's URL is
trusted only if it is Safe's own URL for that network or equals
`SAFE_TX_SERVICE_URL` (a trailing slash is ignored). On any other service:

- a matching transaction counts as the live check not done: the verdict does not
  call it queued, `safe_tx_live` is `""`, and `--require-live` fails;
- a different or competing transaction still fails the claim;
- `--attest` refuses before anything is signed.

A claim for a self-hosted service therefore needs `SAFE_TX_SERVICE_URL` set to the
same URL, in the shell or the CI step. It holds one URL, so a config with claims on
several self-hosted services cannot pass `--require-live` or use `--attest`.

### Machine-readable output

`--json` writes the verdict to stdout and moves the human report to stderr, so a
caller gets both without scraping colours:

```bash
./attest.sh --json 2>/dev/null | jq -r '.hashes.safe_tx'
```

```json
{
  "attested": true,
  "producer": { "repo": "…", "commit": "df1d6f36…", "script": "script/BuildSafeTx.s.sol:BuildSafeTx" },
  "safe": { "address": "0x111CEE…", "nonce": "42", "network": "ethereum", "version": "1.3.0" },
  "toolchain": { "forge": "1.7.1-stable", "forge_commit": "…", "cast": "1.7.1-stable", "producer_solc": "0.8.28" },
  "hashes": {
    "output_sha256": "f8b05de9…",
    "canonical_sha256": "9057b9be…",
    "domain": "0xf10a0411…",
    "message": "0xe6548104…",
    "safe_tx": "0xd0e33f3b…",
    "safe_tx_solidity": "0xd0e33f3b…",
    "safe_tx_live": ""
  },
  "nested": null,
  "proposal": null,
  "failures": []
}
```

A hash that was skipped rather than computed is `""`. An empty `safe_tx_live` means
the live check did not run or its service is not trusted, not that it passed. `nested` is `null` unless
the claim names a child Safe, and is then `{ "safe", "nonce", "approval", "safe_tx" }`.
`proposal` is `null` unless `--attest` signed and
submitted the transaction, and is then `{ "action", "sender", "url" }`, where `url`
is the submitted transaction's Safe{Wallet} page (for a nested claim, the child's
approval) or `""` (see below). `failures` lists exactly what a
`NOT ATTESTED` verdict is based on.

A config with several claims (see [Several transactions from one
producer](#several-transactions-from-one-producer)) gets a different document:

```json
{
  "attested": false,
  "layout": "runs",
  "producer": { "repo": "…", "commit": "…" },
  "toolchain": { … },
  "runs": [ { "script": "…", "env": {}, "rpc_env": "BASE_RPC_URL", "chain_id": "8453", "block": "…",
              "fork_block": "", "senders": [], "written": ["txs/Upgrade-8453.json"],
              "sender_transactions": [] } ],
  "claims": [ { "output_path": "txs/Upgrade-8453.json", "run": 0, "attested": true,
                "safe": { … }, "chain_id": "8453", "live": true, "hashes": { … },
                "nested": null, "proposal": null, "url": "https://app.safe.global/…", "failures": [] } ],
  "failures": [ "[txs/Upgrade-10.json] canonical sha256 mismatch (expected …)" ]
}
```

Each claim carries its own verdict and failures. The top-level `failures` lists
them all, each prefixed with the claim's `output_path`, plus any failure of a run
itself. A run's `sender_transactions` lists what it simulated from pinned senders,
each with its `from`, `nonce`, `contract` and on-chain `state`. A flat claim's
document gains `fork_block` and `sender_transactions` only when it has some.

### Signing off from the command line

`--attest` is how an owner signs off on a transaction once it has attested. It also
removes the step of importing the producer's JSON into the Safe UI. Once the offline
checks pass, it signs the transaction and submits the signature to the Safe
Transaction Service itself, as the proposal or as a later confirmation:

```bash
SAFE_API_KEY=<key> ./attest.sh --config my.toml --attest -- --ledger
```

Everything after `--` is passed to `cast wallet sign`, so any signer `cast` supports
works: `--ledger`, `--trezor`, `--account <keystore>`, `--interactive`. forge-attest
never sees the key. In order, it:

1. runs every offline check, and stops without signing or contacting the service
   unless they all pass;
2. reads the Safe's owners and nonce from the service, and refuses if the signer is
   not an owner or the nonce has already been used;
3. reads what is queued at the claim's nonce, and refuses if any *other*
   transaction is queued there (a replacement, a rejection, or a substitution is
   for the owners to resolve, not this tool);
4. signs the canonical SafeTx as EIP-712 typed data, printing the domain, message
   and `safeTxHash` the device should show, and checks that the signature recovers
   to the signer over the attested hash. cast's EIP-712 encoder is then a third
   derivation of that hash;
5. proposes the transaction if nothing is queued, or adds a confirmation if this
   exact hash already is. A signer who has already confirmed is not asked to sign
   again;
6. runs the live check, which `--attest` makes required, so the run ends
   `ATTESTED` only once the queued transaction is the attested one.

The first owner to run it proposes and each later owner confirms, with the same
command. The claim must set `safe_network`, `safe_address` and `safe_nonce`, since
the live check needs all three. The service is chosen from `safe_network` using
the same table as the live check, and must agree with the transaction's chain id.
The service must be a [trusted one](#which-service-is-believed); `safe_network`
must name a network in the table either way. `SAFE_API_KEY` (from Safe's developer
dashboard) is sent as a Bearer token when set, only over https.
`SAFE_TX_SERVICE_URL` overrides the service base URL, for a self-hosted service,
and `--attest` refuses it for a config with several claims, since one URL cannot
serve several chains.

With several claims, steps 2 and 3 run for every claim before anything is signed,
so a refusal on one chain sends nothing on any. Each claim is then signed and
submitted in turn, to its own chain's service. A submission that fails part way
cannot be taken back, but running the same command again finishes the set: claims
already queued are confirmed or skipped, and no one signs twice. A claim with
`live = false` (a chain with no service in the table) is not submitted. It is
listed with its hash, for import in the Safe{Wallet} UI.

While it runs, `--attest` keeps a table with one row per claim: chain, Safe,
nonce, `safeTxHash` and where that submission stands. On a terminal the table
updates in place, and each hash links to the transaction's Safe{Wallet} page. In
CI, in a pipe, or with `FORGE_ATTEST_LINKS=0`, it prints one line per change
instead, with the URLs written out. The links are printed in full at the end
either way.

The link has the form
`https://app.safe.global/transactions/tx?safe=<prefix>:<safe>&id=multisig_<safe>_<safeTxHash>`.
The prefix is the chain's short name in Safe{Wallet}'s own chain config. By
default it is taken to be the network's path in the Transaction Service URL (`eth`,
`oeth`, `base`, …). That is an assumption, not something Safe documents, so a
claim can set `safe_ui_prefix` to override it. A claim with its own service gets
no link unless it sets one, since Safe{Wallet} reads the public service.

For a nested claim, the signer is an owner of the child Safe, and what they sign
is the child's `approveHash` transaction (see [Nested Safes](#nested-safes)). It
is proposed to or confirmed on the child's queue at `child_nonce`, through the
service for `child_network`, which the claim must set. The live check then
requires that approval to be queued on the child. The parent transaction is not
submitted: the Transaction Service accepts a proposal only from an owner or
delegate of the parent, and the child Safe is the owner, not its signers. Once the
parent is queued, by an owner or delegate of it, `--require-live` checks it as
usual. Without that flag, a parent with nothing queued is a warning.

`--attest` accepts owners only, not delegates.

### Crossecute Safe-signed dispatch

Do not sign a Crossecute Safe-signed dispatch transaction (a Safe transaction that calls a signed
transmitter's `sendMessage` or `registerRoot`) with `attest.sh --attest`. Once enough owners have
signed one, anyone holding the signatures can execute its destination calls before the Safe
transaction runs on the source chain, and cancelling it at the same Safe nonce does not revoke
them. forge-attest does not tell signers this.

Sign these with the Crossecute SDK instead:

```bash
crossecute signed-propose unsigned-bundle.json "$OWNER" --attest attest.toml --producer "<repo>@<commit>"
crossecute signed-confirm unsigned-bundle.json "$OWNER" --attest attest.toml --producer "<repo>@<commit>"
```

The owner types the producer repository and commit they reviewed. The SDK refuses a config that
names another, runs this repository's `attest.sh --json` on that `attest.toml` at the commit it
pins, refuses to continue unless exactly one attested claim matches the bundle's Safe, nonce,
chain and `safeTxHash`, then shows the notice and signs through the Safe Queue Service. See the
SDK's [Safe Queue guide](https://github.com/crossecute/sdk/blob/main/docs/usage.md#propose-confirm-and-export-through-safe-queue).
Other Crossecute transactions, such as a plain-mode plan or an authority relay, sign with
`attest.sh --attest` as usual.

## GitHub Action

The action at the root of this repository runs the same script:

```yaml
- uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
- uses: crossecute/forge-attest@fe3c0808b00ed295d345251246e7ec0a0b486b78 # v1.4.2
  with:
    config: attest.toml
    require-live: true
```

It installs Foundry, runs `attest.sh --json` against your config, writes the
verdict to the job summary, and exposes `attested`, `safe-tx-hash`,
`canonical-sha256`, `child-safe-tx-hash`, and the full `json` document as step
outputs. For a config with several claims the three hash outputs are empty, and
each claim's hashes are in `json`. Put `attest.toml` in your own ops repo and point
`producer_repo` at it.

A run that does not attest fails the step after printing the report to the job
log, with `attested` set to `false` and the other outputs filled in from the
verdict. A later step can read them if it runs on failure (`if: failure()`), or if
the action's step sets `continue-on-error: true`. The hashes are reported whether
or not the claim attested, so check `attested` before using one. A run that ends
before a verdict, such as one that cannot clone the producer, sets no outputs.

**Pin the action to a commit SHA, not a tag.** A tag can be moved, so whoever can
move it decides what "verified" means in your pipeline. That is the exact property
this tool exists to remove. Pinning a SHA fixes the action, `attest.sh`, `lib/`,
and the Solidity cross-check together, because they are all this one repository at
one commit. `foundry-version` matters for the same reason: `forge` re-runs the
producer's script, so a moving toolchain can move the output bytes. That is why it
defaults to a pinned release rather than `stable`. Override it deliberately, and
bump it as a reviewed change.

That argument binds us too, so the action pins its own dependencies by commit SHA
rather than by tag. Otherwise whoever could move a tag we referenced would get code
execution inside the verification step of every pipeline using this action. That is
the one step whose output everyone downstream is trusting.

A pin nobody moves has its own problem. It freezes the repo on whatever was current
the day it was written, and misses exactly the security fixes that made pinning
worth doing. [`.github/dependabot.yml`](.github/dependabot.yml) proposes the bumps,
review decides, and the pin stays a SHA.

## Supported producer formats

`forge-attest` reads the JSON shapes below. It detects the format automatically,
or you name it with `input_format`. Some shapes have more than one supported
variant. `input_profile` selects the variant and is never inferred, so name the
format and the profile together. Package names or version metadata alone do not
establish compatibility.

| `input_format` | Detected when the root… | `input_profile` | Claim must supply, to derive the hash |
|----------------|-------------------------|-----------------|---------------------------------------|
| `safe-tx` | is an object with `to` and any Safe field (`safe`, `chainId`, `nonce`, …) | none | nothing |
| `safe-eip712` | has `types`, `domain`, `message` or `primaryType` | `safe` (default), `safe-utils` | nothing |
| `safe-service` | has `contractTransactionHash` or `safeTxHash` | `safe` (default), `safe-utils` | `chain_id` if the file omits it; with `safe-utils`, also `safe_address` |
| `call` | is an object with `to` and no Safe field | none | `safe_address`, `safe_nonce`, `chain_id` |
| `tx-builder` | is an object with a `transactions` array | `static-v1` for decoded calls | `safe_address` and `safe_nonce`, and `chain_id` if the file omits it |
| `tx-array` | is a bare array | none | `safe_address`, `safe_nonce`, `chain_id` |
| `zeus-traces` | never detected; name it | none | `safe_nonce`, and `multisend_address` for several calls |

Typed-data and service files carry no Safe version, so it comes from the claim's
`safe_version` and defaults to `1.3.0`. Set `input_format` and `input_profile` on a
claim, or once for a run in `[run.defaults]`. A claim can set either to `""` to
clear the default.

Every format folds into the same canonical `SafeTx`. The same transaction read
from any of them has the same canonical `sha256`, `safeTxHash` and on-chain cost,
so changing a producer's output format does not change what you pin. Only the raw
`expected_output_sha256` depends on the file's bytes.

File-based inputs must be written by the producer's script during the run. With
`capture = "safe-utils"`, the input is instead the request intercepted during
that run; with `zeus-traces`, it is the run's traces. A copy committed in the
producer repo does not count. To see what a file
folds into before you pin anything, run the normaliser on it (it needs `cast`):

```bash
./lib/normalize.sh --input typed-data.json --summary
./lib/normalize.sh --input request.json --format safe-service --chain-id 1 --summary
./lib/normalize.sh --input batch.json --profile static-v1 \
  --safe 0x<safe> --nonce <n> --summary
```

### `safe-tx`: a complete transaction

A flat object carrying the full EIP-712 `SafeTx` field set. Every field except
`safeVersion` and `data` must be present: a missing one is an error, never filled
in from the claim. All scalars are quoted strings so large integers survive JSON:

```json
{
  "safe": "0x…", "chainId": "1", "safeVersion": "1.3.0",
  "to": "0x…", "value": "0", "data": "0x…", "operation": "0",
  "safeTxGas": "0", "baseGas": "0", "gasPrice": "0",
  "gasToken": "0x0000000000000000000000000000000000000000",
  "refundReceiver": "0x0000000000000000000000000000000000000000",
  "nonce": "42"
}
```

### `safe-eip712`: full SafeTx typed data

The EIP-712 envelope a signer is asked to sign, written by the producer as one
JSON object:

```json
{
  "types": { "EIP712Domain": [ … ], "SafeTx": [ … ] },
  "primaryType": "SafeTx",
  "domain": { "chainId": "1", "verifyingContract": "0x<safe>" },
  "message": {
    "to": "0x…", "value": "0", "data": "0x…", "operation": "0",
    "safeTxGas": "0", "baseGas": "0", "gasPrice": "0",
    "gasToken": "0x0000000000000000000000000000000000000000",
    "refundReceiver": "0x0000000000000000000000000000000000000000",
    "nonce": "42"
  }
}
```

The Safe comes from `domain.verifyingContract`, the chain from `domain.chainId`,
and every signed field from `message`, including the nonce. Deriving the hash
needs no `safe_address`, `safe_nonce` or `chain_id` from the claim. If it sets one
anyway, it must agree with the file (`safe_nonce = "0"` against a nonce of 42
fails). The live check and `--attest` still read `safe_network`, `safe_address` and
`safe_nonce` from the claim, as for any format. The outer call is kept as written:
calldata that is already a MultiSend is not unpacked or wrapped again, and
`batch_mode` has no effect.

```toml
input_format  = "safe-eip712"
input_profile = "safe"              # or "safe-utils"
```

The `safe` profile requires the exact Safe types: `EIP712Domain` is
`chainId: uint256`, `verifyingContract: address`, and `SafeTx` carries the ten
signed fields in order. The `safe-utils` profile also accepts the file written by
the pinned [Recon-Fuzz safe-utils](https://github.com/Recon-Fuzz/safe-utils/blob/637e04202bb9bb879803f6b42137e2d5d035fbe0/src/Safe.sol)
producer, which leaves out the `EIP712Domain` type. It still derives the same
two-field domain. Neither profile completes a missing signed field or accepts an
extra one. Integers above `9007199254740991` must be decimal strings, because a
larger JSON number has already been rounded.

Not supported: console output, `DataToSign` events, and hash-only `0x1901` data.
See the [fixture](test/fixtures/safe-eip712.json) and
[reader profiles and limits](docs/producer-readers.md#safe-eip-712-typed-data).

### `safe-service`: an exported proposal request

The body a producer writes to propose a transaction to the Safe Transaction
Service, saved as a file instead of sent:

```json
{
  "safe": "0x<safe>", "to": "0x…", "value": "0", "data": "0x…", "operation": "0",
  "safeTxGas": "0", "baseGas": "0", "gasPrice": "0",
  "gasToken": "0x0000000000000000000000000000000000000000",
  "refundReceiver": "0x0000000000000000000000000000000000000000",
  "nonce": "42",
  "sender": "0x…", "signature": "0x",
  "contractTransactionHash": "0x<safeTxHash>"
}
```

This is read as a transaction request, never fetched from the service. The file
has no chain, so the claim supplies it:

```toml
input_format  = "safe-service"
input_profile = "safe"              # or "safe-utils"
chain_id      = "1"
```

The `safe` profile needs the Safe and every signed field, including both gas and
refund addresses. The `safe-utils` profile reads the request written by the pinned
[Recon-Fuzz safe-utils](https://github.com/Recon-Fuzz/safe-utils/blob/637e04202bb9bb879803f6b42137e2d5d035fbe0/src/Safe.sol#L691-L702)
writer, which leaves out `safe`, `gasToken` and `refundReceiver`. With it, the claim
must also set `safe_address`, and `gasToken` and `refundReceiver` are taken as the
zero address. All gas fields must be zero. A missing nonce, calldata, value,
operation or numeric gas field fails under both profiles.

`contractTransactionHash` and `safeTxHash` are optional when `input_format` is set.
A carried one must equal the hash this tool derives (with `cast` and in Solidity),
and the two must agree with each other. A mismatch fails the run. Fields that only a live response has, such as
`executionDate`, are refused, and so is a `safeVersion` key (set it in the claim).
Changing `sender`, `signature` or `origin` changes the raw `sha256` but not the
canonical transaction.

Libraries that build the request only in memory need an export hook or the
explicit capture mode below. The reader itself does not run a signing or
broadcast path. See the
[request fixture](test/fixtures/safe-service.json) and
[profile requirements](docs/producer-readers.md#exported-safe-service-requests).

### Capturing safe-utils proposals without changing the producer

Set `capture = "safe-utils"` on a run to execute a proposal script that normally
posts through `solidity-http`'s bare `curl` command over FFI. No producer wrapper,
export method or custom JSON writer is needed. See
[`attest.capture.example.toml`](attest.capture.example.toml) for the unchanged M0
nonce 22 script and its historical inputs.

```toml
[[run]]
script = "script/ProposeTransferSwapFacilityOwner.s.sol:ProposeTransferSwapFacilityOwner"
capture = "safe-utils"
rpc_env = "MAINNET_RPC_URL"
fork_block = "23834855"

[run.env]
PRIVATE_KEY = "1"  # public test key for the producer's local signing step

[[run.claim]]
output_path = "captured/nonce22.json"
input_format = "safe-service"
input_profile = "safe-utils"
safe_address = "0xdcf79C332cB3Fe9d39A830a5f8de7cE6b1BD6fD1"
safe_nonce = "22"
expected_safe_tx_hash = "0xab7012df75fc7907ace6cb632bc3865ded2956c33fa2aab2d4b3d85167d485a6"
```

The runner enables FFI and prepends a local curl interceptor only for this run.
It captures each inline JSON POST to `/api/v1/safes/<safe>/multisig-transactions/`,
matches its Safe and body nonce to exactly one claim, and returns a local HTTP
201 response. It accepts the redirect options every released safe-utils sends,
`-L --max-redirs <0-99> --proto =https`; they change nothing because no request
leaves the machine. Missing, duplicate or unclaimed proposals, unsupported curl options,
non-proposal routes and transport errors fail verification, even if the script
ignores a failed request. Multiple proposals need distinct Safe/nonce bindings
and a claim for each one. An explicit claim chain must agree with the run's RPC;
an omitted chain comes from that RPC. The reader checks all signed fields and
any carried hash, and the usual cast, Solidity and live checks remain active.

`output_path` names the capture; it is not a producer file. Requests are stored
outside the producer checkout, and a script writing a file at that logical path
fails. Both flat and runs layouts accept `capture`. Verdicts add `capture` only
when active; a flat verdict also records its pinned fork block. The raw request
and canonical transaction formats and on-chain costs do not change.

This mode is a transport adapter, not a network sandbox. It never forwards its
supported curl requests. Absolute curl paths, other HTTP clients, scripts that
replace `PATH`, and arbitrary FFI can bypass it and are outside its scope. Review
the pinned producer and setup as executable code. Use only public test keys for
the producer's local signing step, never an owner key or hardware wallet. A
test-key signature is request metadata, not an owner approval. The verifier's
optional `--attest` workflow separately signs the verified canonical transaction
with the owner's selected wallet.

### `call`: just the call

An object with the call and none of the `SafeTx` binding fields:

```json
{ "to": "0x…", "value": "0", "data": "0x…" }
```

It is read exactly as a one-entry `tx-array`. `value` and `data` default to `0` and
`0x`. `operation` may be given and defaults to `0`; a call with `"operation": "1"`
is signed as a `DELEGATECALL` to `to`, so review it as one. The Safe, nonce and
chain id must come from the claim (`safe_address`, `safe_nonce`, `chain_id`), as
must any non-zero gas fields. An object with `to` is detected as `call` when it
carries none of `safe`, `chainId`, `safeVersion`, `safeTxGas`, `baseGas`,
`gasPrice`, `gasToken`, `refundReceiver` or `nonce`, and as `safe-tx` when it
carries any of them. An array of such calls is the `tx-array` format.

### `tx-builder`: a Safe{Wallet} Transaction Builder batch

The shape produced by the Safe UI's "export batch" and by FraxFinance's
[`SafeTxHelper.writeTxs`](https://github.com/FraxFinance/frax-standard-solidity/blob/master/src/SafeTxHelper.sol):

```json
{
  "version": "1.0",
  "chainId": 10,
  "createdAt": 1760128999000,
  "meta": { "name": "Transactions Batch", "description": "" },
  "transactions": [
    { "to": "0x…", "value": "0", "data": "0x…", "operation": "0" }
  ]
}
```

### Decoded Transaction Builder calls: `static-v1`

Some producers write a batch that describes each call as a method and its input
values, with no encoded calldata. The ordinary `tx-builder` reader refuses those.
Opt in with the `static-v1` profile, and `forge-attest` encodes the calls itself:

```json
{
  "version": "1.0",
  "chainId": "1",
  "meta": { "createdFromSafeAddress": "0x<safe>" },
  "transactions": [
    {
      "to": "0x<token>", "value": "0", "data": null,
      "contractMethod": {
        "name": "transfer", "payable": false,
        "inputs": [ { "name": "to", "type": "address" },
                    { "name": "amount", "type": "uint256" } ]
      },
      "contractInputsValues": { "to": "0x<recipient>", "amount": "1000000" }
    }
  ]
}
```

```toml
input_format  = "tx-builder"
input_profile = "static-v1"
safe_address  = "0x<safe>"          # optional when meta.createdFromSafeAddress is set
safe_nonce    = "42"
```

`input_format = "tx-builder-decoded"` is an alias for the same pair and still needs
`input_profile = "static-v1"`. Encoded and decoded entries can be mixed in one
batch. Everything after encoding follows the ordinary batch rules: one call is sent
directly and several are packed into MultiSend, `batch_mode` and `multisend_address`
apply, and the Safe, nonce, chain and gas fields are bound as for any batch. The
same transaction written decoded or encoded has the same canonical hash.

What the profile accepts:

- Argument types `address`, `bool`, `uint8` and `uint256`, and nothing else. Write
  integers as plain decimal strings, booleans as `true` or `false`, and addresses
  as full 20-byte hex. Arrays, tuples, `bytes`, `string`, other integer widths and
  other spellings fail. For those, re-export with encoded calldata and use the
  ordinary reader.
- `contractMethod` with `name`, `inputs` and a boolean `payable`. Values come from
  `contractInputsValues` by name, or by position (`"0"`, `"1"`) for unnamed
  inputs. A missing, extra or duplicate input name fails. A method with no inputs
  may leave the values object empty, omitted or null.
- `CALL` only, and a non-zero `value` to a nonpayable method fails. At most 1 MiB
  of input, 128 calls per batch and 32 inputs per method.
- A plain native transfer (no method, no calldata) stays valid.

If an entry has both a method and a non-empty `data` string, the two must encode
to the same bytes. `data = "0x"` counts as a supplied empty call that contradicts
a method, so it fails. `null`, omitted or `""` asks for encoding. The shell encodes
with `cast calldata` and Solidity derives the selector and ABI words from the raw
descriptor on its own, so neither derivation reuses the other's bytes.

The encoder was compared with the original Safe Transaction Builder field parsers
from app packages 1.18.3 and 2.1.0 over the supported scalar types, and agreed on
every vector. That covers the scalar overlap only, not every Transaction Builder
release. A `txBuilderVersion` in the file's `meta` does not select or certify
any version. See the [decoded fixture](test/fixtures/tx-builder-decoded.json) and
[profile limits and version comparisons](docs/producer-readers.md#decoded-transaction-builder-calls).

### `zeus-traces`: a Zeus multisig script's calls

Scripts built on Zeus's `MultisigBuilder` write no file. They emit
`ZeusRequireMultisig` and make their calls under `vm.startPrank(multisig)`, and the
Zeus CLI reads the Safe and the calls from `forge script --json` traces. With
`input_format = "zeus-traces"` the run's own stdout is the artifact:

```toml
[[run]]
script     = "script/releases/v1.0.4-init/2-acceptAdminAndSetLimits.s.sol"
rpc_env    = "MAINNET_RPC_URL"
fork_block = "23443614"              # required: Zeus drops calls that revert

[run.env]                            # the ZEUS_ENV_* and ZEUS_DEPLOYED_* values it reads
ZEUS_ENV_computeOpsMultisig = "0x684cf8978c2815716c85eAa237E311f5a44e9e09"

[[run.claim]]
output_path       = "zeus/2-acceptAdminAndSetLimits"   # names the claim; not read
input_format      = "zeus-traces"
safe_version      = "1.4.1"
multisend_address = "0x38869bf66a61cF6bDB996A6aE40D5853Fd43B526"
safe_nonce        = "0"
```

The run is `forge script --sig execute() -vvvv` unless the run sets `sig`. The Safe and
call type come from the event, the calls from the entry call's direct successful
`CALL`s made as the multisig, and `chain_id` from the run's RPC. A reverted call, a
call the script makes as itself, a contract creation or a second event fails the run
rather than being dropped or included silently. This differs on purpose from the
Zeus CLI's own filter, which current Foundry no longer satisfies. Details, the
claim keys and the reproduction of one executed transaction are in
[`docs/producer-readers.md`](docs/producer-readers.md#zeus-traces).

### `tx-array`: a bare array

Just the `transactions` list, with no envelope. `chain_id` then has to come from the
config.

### What a batch does *not* tell you

A batch may declare a Safe address, but a `call` does not. Neither carries a nonce
or gas fields. **It is not yet a transaction.** It becomes one only when bound to
a specific Safe at a specific nonce and folded into the single call owners
actually sign:

- **more than one transaction** → packed into `multiSend(bytes)` and executed as a
  `DELEGATECALL` into `MultiSendCallOnly`, exactly as Safe{Wallet} submits it.
- **exactly one transaction** → sent directly to its target, also matching the UI.
  Override with `batch_mode = "multisend"`.

So `safe_address` and `safe_nonce` in `attest.toml` are *inputs to the hash* for
batch and call formats, not just live-check settings. The same batch on a different Safe, or
at a different nonce, is a different transaction and will not match a pin.

An encoded batch can declare the Safe through `meta.createdFromSafeAddress`, top-level
`safe`, or ether.fi's top-level `safeAddress`. `forge-attest` reads all three and
requires every declaration to agree. A producer that declares its Safe makes the
file self-binding, so `safe_address` becomes an independent cross-check rather
than a required input. If the two disagree, that is a tampering signal, and the
run fails rather than picking one. These batch schemas carry no nonce, so that
comes from the config.

The default `MultiSendCallOnly` is the canonical deployment for the configured
`safe_version`. Versions 1.3.x, 1.4.x and 1.5.x are known. Any other version must
name `multisend_address`.

That default is **not** universal across chains. On some chains the canonical
address is not deployed at all. On the zkSync-family chains (zkSync Era, Abstract,
and others) a deployment with different bytecode is the one Safe{Wallet} actually
uses. Rather than guess, `forge-attest` refuses on those chains and asks for
`multisend_address`:

```
normalize.sh: chain 324 does not use the canonical MultiSendCallOnly for Safe 1.3.0;
              pass --multisend explicitly (see lib/multisend-exceptions.json)
```

[`lib/multisend-exceptions.json`](lib/multisend-exceptions.json) is generated from
[`safe-global/safe-deployments`](https://github.com/safe-global/safe-deployments) and
read by *both* derivations, so the two cannot drift. Safe 1.5.0 has no divergent
chains; 1.4.1 has 7; 1.3.0 has 112.

Batches are also where the byte-exact `sha256` stops being usable. `SafeTxHelper`
stamps `createdAt` with `block.timestamp * 1000`, so the file's bytes change on every
run. Leave `expected_output_sha256` blank for such producers and pin
`expected_canonical_sha256` instead. The canonical form has a fixed key order,
quoted scalars and lowercase hex. Timestamps, `meta`, key reordering, address
checksum casing, and string-versus-number scalars therefore cannot move it, while
anything the Safe would actually execute does.

You can run the normaliser on its own to see what a given file folds into:

```bash
./lib/normalize.sh --input path/to/batch.json \
  --safe 0x<safe> --nonce <n> --summary
```

### Refused on purpose

- **`contractMethod` with a null `data`.** UI exports can describe a call as an ABI
  method descriptor plus input values. The ordinary reader requires encoded `data`;
  opt into `static-v1` for its documented scalar types. The descriptor supplies
  the ABI fragment, so no external ABI file is needed for that supported subset.
- **Inner `operation: 1` under `MultiSendCallOnly`.** That contract reverts on
  delegatecalls, so the batch could never execute. Pass the plain MultiSend via
  `multisend_address` if you really mean it.
- **A config value that contradicts the JSON.** If both carry a `chainId` and they
  disagree, that is a tampering signal. It errors rather than silently picking one.
- **A batch entry whose Safe fields disagree with the claim.** Some producers write
  each entry as a full `SafeTransactionData` (Hyperlane's builder does), with
  `safeTxGas`, `baseGas`, `gasPrice`, `gasToken`, `refundReceiver` and `nonce`. The
  reader takes only `to`, `value`, `data` and `operation` from an entry, so a
  different value would otherwise vanish from the hash. Each field present must
  equal the value the transaction is bound to (zero unless the claim sets it), and a
  `null` is refused. A `nonce` of `0` is also accepted as the placeholder those
  producers write, since the nonce comes from the claim. This applies to
  `tx-builder`, `tx-array` and the `static-v1` profile.

## Nested Safes

When a Safe is owned by other Safes, a child cannot sign. It approves on-chain by
calling `parent.approveHash(h)`, where `h` is the parent's transaction hash. That
approval is a Safe transaction in its own right, and it is the one the child's owners
actually sign. They never sign the parent transaction.

They also cannot see it. `approveHash` stores a flag against `(owner, hash)` and never
learns the preimage. At execution the full transaction is supplied again and re-hashed.
So no on-chain state can tell a signer what `0xd4d9bdcd6dadc73a…` means. The preimage
exists only in the producer's artifact. That is what this closes.

Add to any claim:

```toml
child_safe    = "0x<the child Safe>"
child_nonce   = "7"
child_approval = "plain"   # or "preimage-suffix", below
child_network = ""     # set to also check what is queued on the child itself
expected_child_safe_tx_hash = ""   # a config error without child_safe
```

There is no artifact for the approval and no producer script writes one. Given the
parent Safe, the parent hash, the child Safe and the child's nonce, every field is
determined, so `forge-attest` constructs it. It does so in bash and in Solidity
independently, and compares the two as it does every other hash:

```
==> Nested approval (child Safe)
    child    : 0x2222AA…22FF nonce 7
    approves : 0x7f9d67d2…c115
    signs    : 0x6ca5575d…b660
  ✓ Solidity agrees with cast on the approval

 ATTESTED  …
     sign 0x6ca5575d…b660 on 0x2222AA…22FF
    valid only while 0x111CEEee…2177 nonce == 43
```

That last line is the part to read carefully. The parent hash binds the parent's
nonce. If the parent executes anything else first, every stored approval silently
stops matching, and execution fails as `GS025`, "invalid owner", with nothing in the
error pointing at the real cause.

### `child_approval = "preimage-suffix"`

Some child Safes send a longer approval: `approveHash(h)` followed by the parent
transaction, so their owners can read what they approve. On Ethereum, Safe
`0xb291…Afef` approved the Aave v4 Risk Council transaction at nonce 447 this way; its
calldata is the plain call, the selector `0xfb4e87b0`, then `abi.encode` of one
`(chainId, safe, nonce, to, value, data, operation, safeTxGas, baseGas, gasPrice,
gasToken, refundReceiver)`. The default `plain` builds only the 36-byte call, so
its hash would not match what that child executed. Set the profile to build the long
form; `forge-attest` rebuilds the suffix from the parent transaction it
has already folded, in bash and in Solidity, and checks the two agree. The executed
approval above reproduces to the byte (`test/fixtures/nested-preimage-child-205.hex`).

`approveHash` reads only its first argument, so the suffix does not change what the
call does. It is still a claim about what `h` is, which is why it is rebuilt rather
than read: a suffix describing a different transaction from the one hashed would make
a signer who reads it approve something else. It adds 2,788 bytes of calldata for a
2,244-byte parent (the parent's data padded to whole words, plus 16 words of fields
and offsets), so it grows with the parent. The profile name is recorded as
`nested.approval` in the `--json` verdict. The selector is a constant:
the tool that writes it is not known, so a different layout needs its own profile.

**Out of scope:**

- Whether enough children approved. `approveHash` reverts with `GS030` unless the
  caller is already an owner, so a mis-aimed approval cannot silently count, but the
  tool does not tally approvals against the threshold.
- Nesting more than one level deep.
- EIP-1271 contract signatures, which produce a signature blob rather than a
  reviewable transaction.

## Pointing it at your own repo

Edit `attest.toml`:

```toml
producer_repo   = "https://github.com/you/your-ops-repo"
producer_commit = "<40-hex commit sha>"
producer_script = "script/YourScript.s.sol:YourScript"
output_path     = "out/safe-tx.json"

expected_output_sha256    = "<sha256 of that JSON>"     # blank if not byte-stable
expected_canonical_sha256 = "<sha256 of the canonical form>"
expected_safe_tx_hash     = "0x<safeTxHash>"

safe_network = "ethereum"
safe_address = "0x<your safe>"
safe_nonce   = "<nonce>"
```

To get the pinned values the first time, run once with them blank. The orchestrator
prints every hash it computes, and reports `NOT ATTESTED` because nothing is pinned
yet. Paste those back in as the expectation *after
reviewing the transaction*. See
[`attest.batch.example.toml`](attest.batch.example.toml) for a fully commented batch
claim.

The claim is a flat list of `key = value` lines. Repeated keys, unknown keys,
headers other than `[[run]]`, `[run.env]`, `[run.defaults]` and `[[run.claim]]`,
and strings that are not one-line
`"double-quoted"` without backslashes are refused, because this reader and a TOML
parser would disagree about which value counts. `producer_commit` must be the full
commit SHA, and `output_path` a path inside the producer repo.

If the script writes other files besides `output_path`, list them so the run
accepts them without attesting them:

```toml
unclaimed = ["out/other.json"]
```

## Several transactions from one producer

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

A claim takes the same keys as a flat claim, plus `live`, `safe_ui_prefix` and
`safe_tx_service_url`. A run takes `script`, `rpc_env`, `fork_block`, `senders` and
`unclaimed`.
[`attest.runs.example.toml`](attest.runs.example.toml) is a commented example of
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
- The run is `ATTESTED` only if every claim is.

A producer whose output depends on chain state reproduces only while that state
holds. A claim for an upgrade that checks its own preconditions, for example,
stops reproducing once the upgrade executes. Keep the `--json` verdict from before
execution as the record, or pin `fork_block` so the run always reads the same
state.

### Deploying from an EOA first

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

## Building transactions from a prompt

This repository is also a [Claude Code](https://claude.com/claude-code) plugin with
two skills, for Safe owners and proposers who would rather describe a transaction
than write the script for it:

| Skill | Does |
|-------|------|
| [`build-safe-tx`](skills/build-safe-tx/SKILL.md) | Turns a request such as "send 50k USDC from the treasury Safe on Base to 0x…" into a Forge script in your ops repo, runs it, and decodes the output independently so you can check it against what you asked for. |
| [`attest-safe-tx`](skills/attest-safe-tx/SKILL.md) | Writes the claim for that script's commit, shows the derived hashes for review, pins them, and reports the `safeTxHash` to compare on your hardware wallet. |

The model writes source code, never calldata. What owners sign is still the output
of a reviewed script at a pinned commit, checked by the same five checks. The
skills take addresses, decimals and signatures only from you, your repo, or an
on-chain read, and never handle keys. They propose only through
`attest.sh --attest`, after the claim attests, with the signer's own wallet.

This does not widen what forge-attest proves. A prompt the model misreads produces
a script that attests cleanly, as any wrong script would (see "Does not catch"
below). The decoded readback in `build-safe-tx` is where that is caught, so read
it.

Scripts start from [`skills/build-safe-tx/template.s.sol`](skills/build-safe-tx/template.s.sol),
which emits a Transaction Builder batch with a fixed `createdAt` and a
`createdFromSafeAddress`. Its output is byte-stable, so the claim pins
`expected_output_sha256` as well as the canonical digest, and the file can be
imported into the Safe{Wallet} Transaction Builder to propose it.

Install from this repository:

```bash
claude plugin marketplace add crossecute/forge-attest
claude plugin install forge-attest@forge-attest
```

That tracks the default branch. The skills run `attest.sh` and `lib/` from the
installed copy, so the argument under [GitHub Action](#github-action) for pinning a
SHA applies here too. To pin, check out a reviewed commit and load it for the
session:

```bash
git clone https://github.com/crossecute/forge-attest && git -C forge-attest checkout <40-hex sha>
claude --plugin-dir ./forge-attest
```

## Threat model

To report a vulnerability, see [SECURITY.md](SECURITY.md).

**Catches**
- The Forge script was changed (any commit other than the pinned one → different
  output → sha256 + hash mismatch).
- The JSON was hand-edited after the script ran (`to`, `value`, `data`, `nonce`, …)
  → derived hash diverges.
- An output file committed in the producer repo that the script no longer
  writes → `output_path` is deleted from the clone before the script runs, so
  the run fails rather than attesting the committed copy.
- A batch was edited: a transaction added, removed, reordered, redirected, or its
  calldata altered → the `multiSend` payload and therefore the signed hash change.
- The batch was re-bound to a different Safe, nonce or chain → different hash.
- The tx queued in the Safe differs from the script output → live hash mismatch
  (check #5).
- Another transaction queued at the same nonce, on the Safe or (with
  `child_network`) on the child → `NOT ATTESTED` even without `--require-live`,
  since the owners could sign the other one. `--attest` refuses the same state.
- A nested approval pointing at a different transaction than the one under review.
  The approval is re-derived from the parent, never read back from it.
- A transaction the script produced but no claim covers → the run fails unless
  the file is listed in `unclaimed`, so leaving one out of review is a visible
  change to the config.
- Safe calldata that embeds an address the same run deployed from an EOA → the
  run is refused unless `fork_block` and `senders` are pinned. When they are, a
  deployer that spent the pinned nonce on a different transaction, or a deploy
  that reverted, fails the run.

**Trusts, and why that is safe**
- The Safe Transaction Service (check #5) is queried over the network. The
  comparison is against a hash this tool derived offline from the script's own
  output, so no service can change what that hash is. A service can report it as
  queued when it is not, since the hash follows from public inputs, so a match
  counts only from a [trusted service](#which-service-is-believed): Safe's, or the
  one the environment names. Whoever controls the environment or that service is
  trusted for the live result, and so for nothing else. Treat an unreachable or
  untrusted service as an unknown, not as a pass. That is what `--require-live` is
  for.
- Under `--attest`, the same service also reports the Safe's owners, nonce and
  queue, which decide whether to propose, confirm or refuse. A lying service can
  make the run refuse, or send a signature over the attested hash to a service
  that discards it. It cannot change what is signed: the typed data is built from
  the attested canonical form, and the signature is checked against the attested
  hash before it leaves the machine. Each value it returns that the script
  evaluates or prints is checked against its expected shape first (a decimal
  nonce, a 32-byte hash), and error bodies are printed as plain ASCII, so a
  response cannot run commands or rewrite what the terminal shows.
- The four offline checks need no network at all beyond cloning the pinned
  producer commit, whose SHA is verified after checkout.
- A `zeus-traces` claim trusts the `ZEUS_*` values pinned in `[run.env]` for which
  contracts the script calls, and the RPC's state at `fork_block` for which of its
  calls succeed. Review both as you would calldata.
- A run with `rpc_env` trusts that RPC for chain state, as the producer's script
  already does. With `senders` pinned, it is also what reports the senders'
  transactions on chain. A lying RPC could report a deploy as landed when it has
  not; use one you would deploy through.

**Does not catch (out of scope)**
- Whether the script's *intent* is correct. `forge-attest` proves provenance, not
  that the transaction does what you want. Review the script.
- A malicious producer commit that you then pin. You are attesting to a specific
  commit, so pin one you have reviewed.
- Safe contract versions `< 1.3.0`. The offline derivation (check #3) refuses their
  domain, so the claim is `NOT ATTESTED` and no live check runs for it.
  [`lib/safe_hashes.sh`](lib/safe_hashes.sh), run by hand, computes their hashes.
- Batch entries expressed as `contractMethod` plus inputs with no encoded calldata,
  except the explicit `static-v1` profile described above.
  These are refused rather than guessed at.
- Whether a nested approval will still be valid when it executes. The parent's nonce
  can move at any time, and only the live check can notice.
- A SHA-1 collision on `producer_commit`. The checkout is verified against the
  pinned SHA, but git commit ids are SHA-1, for which chosen-prefix collisions
  have been demonstrated. Git's collision detection and GitHub's rejection of
  known-colliding objects make this impractical rather than impossible; it is
  accepted, not mitigated here.

### Running this is running the config's code

`producer_setup` is executed with `bash -c`, and `forge script` runs the producer's
Solidity. Both are the point, because the tool cannot reproduce a build without
running it. It does mean **whoever can edit `attest.toml` can execute code on the
runner.**

In your own CI that is usually fine: the config is in your repo, behind review. Two
cases deserve care.

- **Fork pull requests.** With the standard `pull_request` trigger, a fork PR that
  edits `attest.toml` gets code execution in your CI. GitHub runs it with a
  read-only token and no access to secrets, so this is the ordinary "CI builds
  untrusted code" situation. It is acceptable, but worth knowing.
- **Never use `pull_request_target`.** It runs with the base repo's secrets and a
  writable token, against the *fork's* files. Combined with `producer_setup` that
  hands an attacker your secrets. If you need attestation on fork PRs, keep
  `pull_request` and accept that the run is untrusted.

The same applies to `producer_repo`: it is cloned and its build is run. Point it at
a repo you control.

## Tests

The verifier has its own test suite. Nothing it attests is worth much if its two
hash derivations do not agree.

```bash
forge test            # Solidity: hashing, MultiSend packing, every JSON format
./test/shell/run.sh   # bash: normalisation, cast-vs-Solidity, end-to-end runs, --attest
bash test/shell/readers.sh   # only the typed-data, service and decoded-builder readers
bash test/shell/capture.sh   # native FFI proposal capture and completeness
```

The shell suite starts two local `anvil` chains for the multi-chain tests, and
uses `script(1)` to check the table's terminal output.

`test/fixtures/` holds one file per supported shape, including a real
`SafeTxHelper`-generated batch from FraxFinance's `frax-oft-upgradeable`. See
[`test/fixtures/README.md`](test/fixtures/README.md). Both suites derive hashes from
the same fixtures independently and assert the same pinned values, so a divergence
between the bash and Solidity implementations fails the build.

## CI

[`.github/workflows/attest.yml`](.github/workflows/attest.yml) runs the tests and then
the full attestation pipeline on every push/PR and nightly. A green CI run is a
public, timestamped attestation that a third party can rely on without re-running
anything. (In CI, set `producer_repo` to a reachable git URL rather than a `file://`
path.) It runs through `uses: ./`, so the action published from this repo is
exercised on every push rather than only in consumers' pipelines.

## Layout

```
forge-attest/
├── attest.sh                     # orchestrator
├── action.yml                    # GitHub Action wrapping attest.sh
├── attest.toml                   # the claim being attested
├── attest.batch.example.toml     # a commented claim for a Transaction Builder batch
├── attest.runs.example.toml      # a commented config with several runs and claims
├── attest.capture.example.toml   # unchanged M0 safe-utils proposal capture
├── SECURITY.md                   # how to report a vulnerability
├── docs/
│   └── producer-readers.md       # typed-data, service and decoded-builder profiles, in detail
├── lib/
│   ├── normalize.sh              # any supported JSON -> canonical SafeTx (check #2)
│   ├── readers.sh                # typed-data, service and decoded-builder profiles
│   ├── safe-tx-types.json        # shell validation/signing schema
│   ├── nested.sh                 # constructs a child Safe's approveHash tx
│   ├── derive.sh                 # cast-based safeTxHash derivation (check #3)
│   ├── safe_hashes.sh            # vendored safe-tx-hashes-util (check #5)
│   ├── claims.sh                 # reads attest.toml into one model, refusing ambiguous TOML
│   ├── capture.sh                # captures supported safe-utils curl requests without forwarding
│   ├── landed.sh                 # finds a pinned sender's transactions on chain
│   ├── propose.sh                # signs and submits an attested tx (--attest)
│   ├── status.sh                 # the per-chain table --attest keeps
│   ├── summary.sh                # renders the verdict as the action's job summary
│   ├── common.sh                 # logging, tiny TOML reader, network table
│   └── VENDORED.md               # provenance of the vendored tool
├── .claude-plugin/               # Claude Code plugin and marketplace manifests
├── skills/
│   ├── build-safe-tx/            # prompt -> producer script, plus its template
│   └── attest-safe-tx/           # script commit -> pinned claim
├── test/
│   ├── SafeTx.sol                # Solidity SafeTx model + MultiSend + JSON readers
│   ├── SafeTxHash.t.sol          # standalone unit tests over the fixtures
│   ├── Attest.t.sol              # Solidity cross-check driven by attest.sh (check #4)
│   ├── fixtures/                 # one JSON per supported shape
│   └── shell/run.sh              # bash test suite
├── foundry.toml
└── .github/workflows/attest.yml  # continuous attestation
```

## Trust anchor

`forge-attest` never asks you to trust *it*. Every hash is derived three ways from
inputs you pin: with `cast`, in Solidity, and live with `safe-tx-hashes-util`. The
two offline implementations fold batches independently rather than sharing code. Do
not trust, verify.

## Licence

MIT. See [`LICENSE`](LICENSE), with the exception recorded in [`NOTICE`](NOTICE).

One exception: [`lib/safe_hashes.sh`](lib/safe_hashes.sh) is vendored from
[`safe-tx-hashes-util`](https://github.com/pcaversaccio/safe-tx-hashes-util) and stays
under **AGPL-3.0-only** ([text](lib/LICENSE-AGPL-3.0.txt)). It powers the live check
(#5), is redistributed verbatim with its licence header intact, and is invoked as a
separate process. The MIT grant does not extend to it. If your policy disallows AGPL
code, note that the four offline checks never touch that file. You would still be
redistributing it if you fork this repo.
