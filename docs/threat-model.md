# Threat model

What forge-attest catches, what it trusts and why, and what it does not catch. To
report a vulnerability, see [SECURITY.md](../SECURITY.md). Check numbers are those of
the [table in the README](../README.md#how-it-proves-it).

## Catches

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

## Trusts, and why that is safe

- The Safe Transaction Service (check #5) is queried over the network. The
  comparison is against a hash this tool derived offline from the script's own
  output, so no service can change what that hash is. A service can report it as
  queued when it is not, since the hash follows from public inputs, so a match
  counts only from a [trusted service](../README.md#which-service-is-believed):
  Safe's, or the one the environment names. Whoever controls the environment or that service is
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
- The four offline checks compare local files and hashes. The run before them can
  use the network: to clone the pinned producer commit, whose SHA is verified after
  checkout, for whatever `producer_setup` fetches, and for the RPC of a run with
  `rpc_env`.
- A `zeus-traces` claim trusts the `ZEUS_*` values pinned in `[run.env]` for which
  contracts the script calls, and the RPC's state at `fork_block` for which of its
  calls succeed. Review both as you would calldata.
- A run with `rpc_env` trusts that RPC for chain state, as the producer's script
  already does. With `senders` pinned, it is also what reports the senders'
  transactions on chain. A lying RPC could report a deploy as landed when it has
  not; use one you would deploy through.

## Does not catch (out of scope)

- Whether the script's *intent* is correct. `forge-attest` proves provenance, not
  that the transaction does what you want. Review the script.
- A malicious producer commit that you then pin. You are attesting to a specific
  commit, so pin one you have reviewed.
- Safe contract versions `< 1.3.0`. The offline derivation (check #3) refuses their
  domain, so the claim is `NOT ATTESTED` and no live check runs for it.
  [`lib/safe_hashes.sh`](../lib/safe_hashes.sh), run by hand, computes their hashes.
- Batch entries expressed as `contractMethod` plus inputs with no encoded calldata,
  except the explicit
  [`static-v1` profile](producer-readers.md#decoded-transaction-builder-calls).
  These are refused rather than guessed at.
- Whether a nested approval will still be valid when it executes. The parent's nonce
  can move at any time, and only the live check can notice.
- A SHA-1 collision on `producer_commit`. The checkout is verified against the
  pinned SHA, but git commit ids are SHA-1, for which chosen-prefix collisions
  have been demonstrated. Git's collision detection and GitHub's rejection of
  known-colliding objects make this impractical rather than impossible; it is
  accepted, not mitigated here.

## Running this is running the config's code

`producer_setup` is executed with `bash -c`, and `forge script` runs the producer's
Solidity. The tool has to run both to reproduce the build, so **whoever can edit
`attest.toml` can execute code on the runner.**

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
