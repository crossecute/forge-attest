# forge-attest

[![attest](https://github.com/crossecute/forge-attest/actions/workflows/attest.yml/badge.svg)](https://github.com/crossecute/forge-attest/actions/workflows/attest.yml)

**Prove that a Gnosis Safe transaction is exactly the output of a specific Forge
script, and was not changed on its way to the Safe.**

`forge-attest` is a GitHub Action for CI/CD pipelines. Add it as a step in a
workflow and the step fails unless every active check below passes (see
[GitHub Action](#github-action)). The action wraps one
script, `attest.sh`, which also runs locally (see [Usage](#usage)).

An ops or treasury team builds a Safe transaction with a Forge script in one repo,
then submits the resulting JSON to a Safe for signers to approve. Signers
cannot tell whether the queued transaction is what the script produced or was
edited on the way. `forge-attest` re-derives everything from a pinned commit and
compares hashes. It uses
[`safe-tx-hashes-util`](https://github.com/pcaversaccio/safe-tx-hashes-util) for the
live comparison.

```
 ATTESTED  the submitted Safe tx is exactly the output of script/BuildSafeTx.s.sol:BuildSafeTx@df1d6f369294
```

## How it proves it

A claim in [`attest.toml`](attest.toml) names a producer repo, a pinned commit, the
script it runs, and the exact outputs that commit must produce. Given one,
`./attest.sh` runs five independent checks, each layered on the last.
The diagram follows a flat `attest.toml`, which holds one claim, with no child Safe.
The table under it says what each check answers.

```mermaid
flowchart TD
    claim["attest.toml<br/>pinned commit, script and hashes"]
    run["Clone the producer at the pinned commit, then run its setup and Forge script"]
    found{"Did this run produce the claimed output?"}

    subgraph offline["Offline checks"]
        json["Producer's JSON"]
        fold["Canonical SafeTx"]
        c1["1. Source integrity<br/>sha256 of the JSON equals its pin, if set"]
        c2["2. Canonical integrity<br/>sha256 of the SafeTx equals its pin, if set"]
        c3["3. Hash derivation (cast)<br/>safeTxHash equals its pin, if set"]
        c4["4. Hash cross-check (Solidity)<br/>folds the JSON again; its hash equals check 3 and the pin, if set"]
    end

    queue[("Safe Transaction Service<br/>what is queued at the nonce")]
    c5["5. Live integrity<br/>queued hash equals check 3"]
    verdict{"Did anything fail, or is no expected hash pinned?"}
    submitted(["ATTESTED<br/>the submitted Safe tx"])
    derived(["ATTESTED<br/>the derived Safe tx<br/>(queue not checked)"])
    failed(["NOT ATTESTED"])

    claim --> run --> found
    found -- "no" --> failed
    found -- "yes" --> json
    json --> c1
    json -- "fold" --> fold
    json --> c4
    fold --> c2
    fold --> c3
    c3 -- "safeTxHash" --> c4
    c3 -- "safeTxHash" --> c5
    queue --> c5
    offline --> verdict
    c5 -- "matches, differs,<br/>or not checked" --> verdict
    verdict -- "no, and the<br/>queue matches" --> submitted
    verdict -- "yes" --> failed
    verdict -- "no, and the queue<br/>was not checked" --> derived
```

| # | Check | Answers | How |
|---|-------|---------|-----|
| 1 | **Source integrity** | Is this the genuine, unmodified output of *that* script version? | Clone the producer at the pinned commit, re-run its Forge script, and assert the emitted JSON's `sha256` equals the pinned value. |
| 2 | **Canonical integrity** | Does it describe the same transaction, whatever the producer's formatting? | Fold the JSON into one canonical `SafeTx` and assert *its* `sha256` matches. Stable across timestamps, key order and hex casing. Use this pin when a producer does not emit the same bytes every run. |
| 3 | **Hash derivation (cast)** | Does that map to exactly one Safe tx? | Recompute the EIP-712 `safeTxHash` from the canonical form with `cast`; assert it equals the pinned `expected_safe_tx_hash`. |
| 4 | **Hash cross-check (Solidity)** | Is the derivation itself trustworthy? | A `forge test` re-reads the *producer's* JSON, redoes the folding and recomputes the same hash in Solidity, asserting it agrees with #3 and the pinned value. You do not rely on one implementation, and the test covers normalisation too. |
| 5 | **Live integrity** | Is the tx *actually queued in the Safe* the same one? | Run `safe-tx-hashes-util` against the Safe Transaction Service (`--network --address --nonce`) and assert the queued tx's hash equals the script-derived hash, and that no other tx is queued at that nonce. |

Before those, forge-attest checks the run itself. File-based claims must be written during
this run, not copied from committed output. Captured requests and Zeus traces
must come from this run's transport or traces. Every other file
it writes must be claimed or listed as `unclaimed`, apart from forge's own build
files and run records. A run that simulates
transactions from an EOA (a deploy under `vm.startBroadcast`) is refused unless it
pins the fork block and the senders. Without those pins the deployed address
follows the deployer's live nonce, so Safe calldata that embeds it cannot be
re-derived later. With them, each simulated transaction must also be the one the
sender actually sent at that nonce (see [Deploying from an EOA
first](docs/multi-run.md#deploying-from-an-eoa-first)).

Check 5 has three results:

- **Matches:** the only transaction queued at the nonce has the hash from check 3,
  and a [trusted service](#which-service-is-believed) reports it.
- **Differs:** another hash is queued there, or several transactions are. This
  always fails.
- **Not checked:** `safe_network`, `safe_address` or `safe_nonce` is blank, nothing
  is queued, or the service is unreachable or not trusted. This is a warning, and a
  failure under `--require-live` or `--attest`. A claim with `live = false` skips
  the check and does not fail, even under `--require-live`.

A failed check does not stop the others, so one run reports every mismatch. Two
things do stop them: a claimed output this run did not produce, and a `safeTxHash`
that check 3 cannot derive, which leaves checks 4 and 5 nothing to compare. An
error before a verdict, such as a commit that is not in the producer repo or JSON
that cannot be folded, ends the run with exit code `1`.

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
`curl` for `--attest`. A `zeus-traces` claim needs forge 1.8.0 or later.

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

[`docs/verdict.md`](docs/verdict.md) describes the document, including the one a
config with several claims gets.

### Signing off from the command line

`--attest` signs a transaction once it has attested and submits the signature to
the Safe Transaction Service, as the proposal or as a later confirmation:

```bash
SAFE_API_KEY=<key> ./attest.sh --config my.toml --attest -- --ledger
```

Everything after `--` is passed to `cast wallet sign`, and forge-attest never sees
the key. It signs nothing unless every offline check passes, and refuses when
another transaction is queued at the claim's nonce.
[`docs/signing.md`](docs/signing.md) covers each step, several claims and nested
Safes.

### Crossecute Safe-signed dispatch

Do not sign a Crossecute Safe-signed dispatch transaction (a Safe transaction that calls a signed
transmitter's `sendMessage` or `registerRoot`) with `attest.sh --attest`. Once enough owners have
signed one, anyone holding the signatures can execute its destination calls before the Safe
transaction runs on the source chain, and cancelling it at the same Safe nonce does not revoke
them. forge-attest does not tell signers this.

[Sign these with the Crossecute SDK instead](docs/signing.md#crossecute-safe-signed-dispatch).

## GitHub Action

The action at the root of this repository runs the same script:

```yaml
- uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
- uses: crossecute/forge-attest@2e44752f8aa95eb7dcf8765d1ba93dc6afff0daa # v1.5.0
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
move it decides what "verified" means in your pipeline. forge-attest exists to prevent that. Pinning a SHA fixes the action, `attest.sh`, `lib/`,
and the Solidity cross-check together, because they are all this one repository at
one commit. `foundry-version` matters for the same reason: `forge` re-runs the
producer's script, so a moving toolchain can move the output bytes. That is why it
defaults to a pinned release rather than `stable`. Override it deliberately, and
bump it as a reviewed change. A [`zeus-traces`](docs/producer-readers.md#zeus-traces)
claim needs `foundry-version: v1.8.0` or later, which is newer than the default.

The action pins its own dependencies by commit SHA too. Otherwise whoever could
move a tag we referenced would get code execution inside the verification step of
every pipeline using this action, and everyone downstream trusts that step's output.

Pins also go stale and miss security fixes, so
[`.github/dependabot.yml`](.github/dependabot.yml) proposes SHA bumps for review.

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
./lib/normalize.sh --input batch.json --safe 0x<safe> --nonce <n> --summary
```

A batch or a `call` is not yet a transaction: `safe_address` and `safe_nonce` are
inputs to its hash, so the same file on another Safe or at another nonce does not
match a pin.

[`docs/producer-readers.md`](docs/producer-readers.md) describes each format and
profile, how batches are folded, and what is refused on purpose.

### Capturing safe-utils proposals without changing the producer

Set `capture = "safe-utils"` on a run to attest a script that posts its proposal to
the Safe Transaction Service and writes no file. See
[how capture works and its limits](docs/producer-readers.md#capturing-safe-utils-proposals-without-changing-the-producer)
and [`attest.capture.example.toml`](attest.capture.example.toml).

## Nested Safes

A Safe that owns another Safe approves on-chain, by calling
`parent.approveHash(h)` in a transaction of its own. Add `child_safe` and
`child_nonce` to a claim, and `forge-attest` constructs that approval in bash and in
Solidity and reports the hash the child's owners sign. See
[`docs/nested-safes.md`](docs/nested-safes.md).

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

One config can cover a transaction per chain, or per Safe: the producer keys at the
top, a `[[run]]` per `forge script` call and a `[[run.claim]]` per output file. The
run is `ATTESTED` only if every claim is. See
[`docs/multi-run.md`](docs/multi-run.md), which also covers
[scripts that deploy from an EOA first](docs/multi-run.md#deploying-from-an-eoa-first),
and [`attest.runs.example.toml`](attest.runs.example.toml).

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
  except the explicit
  [`static-v1` profile](docs/producer-readers.md#decoded-transaction-builder-calls).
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
Solidity. The tool has to run both to reproduce the build, so **whoever can edit `attest.toml` can execute code on the
runner.**

In your own CI that is usually fine: the config is in your repo, behind review. Two
cases deserve care.

- **Fork pull requests.** With the standard `pull_request` trigger, a fork PR that
  edits `attest.toml` gets code execution in your CI. GitHub runs it with a
  read-only token and no access to secrets, so this is the ordinary "CI builds
  untrusted code" situation. This is acceptable.
- **Never use `pull_request_target`.** It runs with the base repo's secrets and a
  writable token, against the *fork's* files. Combined with `producer_setup` that
  hands an attacker your secrets. If you need attestation on fork PRs, keep
  `pull_request` and accept that the run is untrusted.

The same applies to `producer_repo`: it is cloned and its build is run. Point it at
a repo you control.

## Tests

The verifier has its own test suite. An attestation depends on its two hash derivations agreeing.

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

## Trust anchor

You do not have to trust `forge-attest`. Every hash is derived three ways from
inputs you pin: with `cast`, in Solidity, and live with `safe-tx-hashes-util`. The
two offline implementations fold batches independently rather than sharing code.

## Licence

MIT. See [`LICENSE`](LICENSE), with the exception recorded in [`NOTICE`](NOTICE).

One exception: [`lib/safe_hashes.sh`](lib/safe_hashes.sh) is vendored from
[`safe-tx-hashes-util`](https://github.com/pcaversaccio/safe-tx-hashes-util) and stays
under **AGPL-3.0-only** ([text](lib/LICENSE-AGPL-3.0.txt)). It powers the live check
(#5), is redistributed verbatim with its licence header intact, and is invoked as a
separate process. The MIT grant does not extend to it. If your policy disallows AGPL
code, note that the four offline checks never touch that file. You would still be
redistributing it if you fork this repo.
