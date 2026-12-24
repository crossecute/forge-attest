# The `--json` verdict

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
approval) or `""` (see [Signing off](signing.md)). `failures` lists exactly what a
`NOT ATTESTED` verdict is based on.

A config with several claims (see [Several transactions from one
producer](multi-run.md)) gets a different document:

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

Each claim carries its own verdict, `hashes.safe_tx_live` and failures. The top-level `failures` lists
them all, each prefixed with the claim's `output_path`, plus any failure of a run
itself. A run's `sender_transactions` lists what it simulated from pinned senders,
each with its `from`, `nonce`, `contract` and on-chain `state`. A flat claim's
document gains `fork_block` and `sender_transactions` only when it has some. A run
with a `sig` (set, or the `zeus-traces` default) or with `capture` also adds that
key and `fork_block`.
