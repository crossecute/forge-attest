# Vendored third-party code

## `safe_hashes.sh`

- **Source:** https://github.com/pcaversaccio/safe-tx-hashes-util
- **File:** `safe_hashes.sh`
- **Pinned commit:** `80857b75cc977d25205168efbe63d44718326db8`
- **sha256:** `effce03e82f8ff7ae622a75b5324a291cde8052c8aea2f9b6d579ca4caa94ebe`
- **Fetched:** 2026-11-04
- **Licence:** AGPL-3.0-only. See [`LICENSE-AGPL-3.0.txt`](LICENSE-AGPL-3.0.txt)

The rest of this repository is MIT. The MIT grant does **not** extend to this
file: it is redistributed verbatim under AGPL-3.0-only with its author and
`@license` header intact, and `attest.sh` invokes it as a separate process
rather than incorporating it. The file has no option for the Transaction Service
URL, so when a claim or `SAFE_TX_SERVICE_URL` names one, `attest.sh` redirects
the script's `curl` calls there with an exported shell function, and refuses a
URL outside the public service it expects. Keep the header and this record intact
when updating it.

This is the canonical "Don't trust, verify!" Safe transaction hash calculator. We
vendor it (rather than `curl | bash`) so the exact bytes are pinned and auditable,
and so the live comparison against the Safe Transaction Service uses a known version.

To update: replace the file, bump the commit hash and sha256 above, and re-run
`./attest.sh` to confirm the derived hashes still agree.

## `multisend-exceptions.json`

- **Derived from:** https://github.com/safe-global/safe-deployments
- **sha256:** `397c571bb88f5efc76b8cbdc0fddff461a4337bf7402f0455cb0c87a0c8a8966`

Not third-party code, but load-bearing data: it decides which MultiSend address
is canonical for a given chain and Safe version, and that address is an input to
the transaction hash. A wrong entry here produces a confidently wrong answer.

## Why the checksums

Committing these files already pins them for anyone consuming forge-attest at a
commit, so the checksums are maintainer-side. They exist so that a change to a
file that feeds the hash derivation cannot land as an unreviewed diff or a bad
merge without `test/shell/run.sh` objecting. Update them deliberately, in the
same commit as the file.
