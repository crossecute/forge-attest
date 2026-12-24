# Signing off from the command line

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
The service must be a [trusted one](../README.md#which-service-is-believed); `safe_network`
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
is the child's `approveHash` transaction (see [Nested Safes](nested-safes.md)). It
is proposed to or confirmed on the child's queue at `child_nonce`, through the
service for `child_network`, which the claim must set. The live check then
requires that approval to be queued on the child. The parent transaction is not
submitted: the Transaction Service accepts a proposal only from an owner or
delegate of the parent, and the child Safe is the owner, not its signers. Once the
parent is queued, by an owner or delegate of it, `--require-live` checks it as
usual. Without that flag, a parent with nothing queued is a warning.

`--attest` accepts owners only, not delegates.

## Crossecute Safe-signed dispatch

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
SDK's [Safe Queue guide](https://github.com/crossecute/sdk/blob/main/docs/forge-attest.md#propose-confirm-and-export-through-safe-queue).
Other Crossecute transactions, such as a plain-mode plan or an authority relay, sign with
`attest.sh --attest` as usual.
