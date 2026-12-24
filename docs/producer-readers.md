# Producer formats

How each `input_format` is read, what the claim must supply, and what is refused.

To see what a file folds into before you pin anything, run the normaliser on it (it
needs `cast`):

```bash
./lib/normalize.sh --input typed-data.json --summary
./lib/normalize.sh --input request.json --format safe-service --chain-id 1 --summary
./lib/normalize.sh --input batch.json --profile static-v1 \
  --safe 0x<safe> --nonce <n> --summary
```

## Formats and profiles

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

## `safe-tx`: a complete transaction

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

## Safe EIP-712 typed data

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

`input_format = "safe-eip712"` reads a complete `{types, primaryType, domain,
message}` envelope. Auto-detection recognizes those envelope keys too, including
malformed envelopes, which then fail schema validation. `input_profile` selects
a schema variant and is passed to both independent readers. It may also be set
in `[run.defaults]`; an explicit empty claim value clears the default.

```toml
input_format = "safe-eip712"
input_profile = "safe"
safe_version = "1.3.0"
```

The default/`safe` profile requires `types.EIP712Domain` in this exact order:
`chainId: uint256`, `verifyingContract: address`. `types.SafeTx` must carry all ten
[standard signed fields](../lib/safe-tx-types.json) in order, and `primaryType`
must be `SafeTx`. Extra or missing domain/message/type fields fail. The domain's
verifying contract is the Safe, not the transaction target. Domain names,
versions, salts, and Safe domains before 1.3.0 are unsupported.

`input_profile = "safe-utils"` additionally permits the missing explicit domain
type found in [Recon-Fuzz safe-utils](https://github.com/Recon-Fuzz/safe-utils/blob/637e04202bb9bb879803f6b42137e2d5d035fbe0/src/Safe.sol).
It still derives the fixed two-field Safe domain. This opt-in does not permit a
different declared domain or any missing signed field. The full profile follows
[Base's typed-data constructor](https://github.com/base/contracts/blob/eaa7729b0a23cfe7570386e3a1c4ebefa8212c41/scripts/universal/MultisigScript.sol#L807-L839).

The Safe comes from `domain.verifyingContract`, the chain from `domain.chainId`,
and every signed field from `message`, including the nonce. Deriving the hash
needs no `safe_address`, `safe_nonce` or `chain_id` from the claim. If it sets one
anyway, it must agree with the file (`safe_nonce = "0"` against a nonce of 42
fails). The live check and `--attest` still read `safe_network`, `safe_address` and
`safe_nonce` from the claim, as for any format.

The reader preserves the outer target, value, data and operation. Already-built
MultiSend or Multicall3 calldata is not unpacked or wrapped again, even when
`batch_mode` is set. The message nonce and gas/refund fields cannot be filled in
from configuration. Supplied claim values must agree, including explicitly
supplied zero values. Safe version comes from the claim, defaulting to 1.3.0;
this Safe domain does not encode a version.

Signed calldata must be a non-null `0x` hex string with complete bytes. Use
canonical decimal strings for integers, especially values above
`9007199254740991`; larger JSON numbers are refused before jq can round them into
a reviewed transaction. Values must fit uint256, operations must be 0 or 1,
and Safe and chain must be nonzero. Input size is limited to 1 MiB. These limits
apply to the new reader, not legacy batch file sizes.

The producer must write the full JSON envelope during the reviewed run. Base's
printed hex bytes, console markers, `DataToSign` event, hash-only `0x1901` data,
and task validation wrappers need separate capture/extraction support. A checked-in
export does not satisfy output provenance. No producer export hook or live
service request is run by this reader.

The canonical SafeTx and verdict schemas are unchanged. Equivalent typed and flat
transactions retain identical canonical bytes and hashes, with no on-chain data
or gas-cost change. The extra schema exists only in the off-chain source file.
The shell validates against the same type definitions used for signing; Solidity
validates the raw source independently with its own type definitions and hashes.

Run `forge test` and `bash test/shell/readers.sh` for unit, rejection,
cross-derivation, reproduction, signing preview and test-key signing checks.
`./test/shell/run.sh` includes the reader checks alongside the existing regression
suite. The signing tests use a stub service and never send a real proposal.

See the [fixture](../test/fixtures/safe-eip712.json).

## Exported Safe service requests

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

`input_format = "safe-service"` reads a producer-written proposal request.
Auto-detection also recognizes `contractTransactionHash` or `safeTxHash` keys;
malformed carried hashes fail. This reader never obtains the producer artifact
from the live service, chooses the next nonce, signs, or submits anything.

```toml
input_format = "safe-service"
input_profile = "safe"
chain_id = "1"
```

The default/`safe` profile requires a Safe address and every signed field,
including both gas/refund addresses. The chain may come from the claim when
absent. This matches exported request bodies built by
[forge-safe](https://github.com/ind-igo/forge-safe/blob/c4845beebc6653d545a1023643b5be1d9d99369d/src/BatchScript.sol#L265-L284)
and [Euler](https://github.com/euler-xyz/evk-periphery/blob/dd93a5f518ec0775f1cb87d358fe24b9fb5fbb66/script/utils/SafeUtils.s.sol#L453-L470).
These source references establish the request shape, not a ready-to-run producer
integration for every downstream fork.

`input_profile = "safe-utils"` permits the omitted Safe, gas token and refund
receiver in the [pinned safe-utils request writer](https://github.com/Recon-Fuzz/safe-utils/blob/637e04202bb9bb879803f6b42137e2d5d035fbe0/src/Safe.sol#L691-L702).
The Safe must then come from the claim, and the chain from the claim or a native
capture run's RPC. Only this profile supplies the
two omitted zero addresses, and all gas/refund fields must be zero, matching that
writer. A missing nonce, calldata, value, operation or numeric gas field is an
error; claim values cannot complete those fields. Explicit null is not omission.

For scripts that submit this request instead of exporting it, the run setting
`capture = "safe-utils"` [captures the request](#capturing-safe-utils-proposals-without-changing-the-producer).
Capture does not change this reader's field rules.

Only signed fields, `safe`, `chainId`, `sender`, `signature`,
`origin` and the two hash aliases are accepted at the root. Live response fields
such as `executionDate` are refused. Every carried hash must be a complete
32-byte hex string and equal the independently derived transaction hash; both
aliases must agree. Missing hash aliases are allowed only when the format is
selected explicitly. Metadata cannot establish ownership or authorize signing.
Changing a sender/signature/origin may change the raw source pin but not the canonical
transaction. The Safe and chain are reconciled with the claim when supplied. Safe contract
version comes only from the claim (default 1.3.0); request-level `safeVersion`
is not part of these producer schemas and is refused. Numeric and file-size limits are the same as for typed data.

The source must be written or captured during the reviewed producer run.
Libraries that build a request only in memory need an export hook or the
[explicit runner capture mode](#capturing-safe-utils-proposals-without-changing-the-producer). The reader itself does not enable FFI or
run a signing path. It preserves already-built outer MultiSend calldata and never
folds the request as a batch. Canonical bytes, wire format and execution cost
remain the same as for an equivalent flat SafeTx. `derive.sh -` is the shared
cast derivation used to check metadata hashes from canonical JSON on stdin.

See the [request fixture](../test/fixtures/safe-service.json).

## Capturing safe-utils proposals without changing the producer

Set `capture = "safe-utils"` on a run to execute a proposal script that normally
posts through `solidity-http`'s bare `curl` command over FFI. No producer wrapper,
export method or custom JSON writer is needed. See
[`attest.capture.example.toml`](../attest.capture.example.toml) for the unchanged M0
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

## `call`: just the call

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

## `tx-builder`: a Safe{Wallet} Transaction Builder batch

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

## `tx-array`: a bare array

Just the `transactions` list, with no envelope. `chain_id` then has to come from the
config.

## What a batch does *not* tell you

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

[`lib/multisend-exceptions.json`](../lib/multisend-exceptions.json) is generated from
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

## Decoded Transaction Builder calls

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

Enable the decoded reader through the existing batch format and an explicit
profile. `input_format = "auto"` also works when `input_profile` is supplied;
`input_format = "tx-builder-decoded"` is an explicit alias for the same reader.
Without this profile the existing batch reader still refuses null calldata with
a method descriptor.

```toml
input_format = "tx-builder"
input_profile = "static-v1"
safe_address = "0x111CEEee040739fD91D29C34C33E6B3E112F2177"
safe_nonce = "42"
```

`static-v1` accepts file `version = "1.0"`, encoded calls or native transfers,
and method descriptors with scalar `address`, `bool`, `uint8` and `uint256`
inputs. These are the types used by the pinned
[EthStrat writer](https://github.com/ethstrat/contracts/blob/e5a725c182aab8b3f34e58810a636948d85ed565/script/lib/SafeBatchLib.sol).
`contractMethod` must provide `name`, `inputs` and boolean `payable`.
`contractInputsValues` maps names to strings; unnamed inputs use their decimal
position (`"0"`, `"1"`). Missing, extra and ambiguous input names fail.
Zero-argument calls permit an empty, omitted or null values object. Nonempty input
values without a method are refused. Missing/null method metadata with empty/missing/null calldata remains valid
for a plain native transfer.

Use exact decimal integer strings within uint8/uint256 bounds, `true` or `false`
for booleans, and complete 20-byte hex addresses. Hex/signed/whitespace integer
spellings, alternate boolean spellings, tuples, arrays, dynamic bytes/strings,
other widths/types and tuple components are unsupported. Re-export with encoded
calldata and use the ordinary batch reader for those cases. The profile supports
CALL only, and value to a nonpayable method fails.

If a descriptor and a nonempty calldata string are both present, both must encode
the same bytes. In particular `data = "0x"` is a supplied empty call, not a request
to ignore it and use the descriptor. Null, omitted or empty-string data requests
encoding. The shell uses `cast calldata`; Solidity independently derives the
selector and ABI words from the raw producer descriptor. A single generated
calldata file is not shared between the derivations.

Encoded and decoded entries can be mixed in one batch.
The ordinary batch rules still select a direct single call or MultiSend, with
Safe/nonce/chain/gas bindings and `batch_mode` overrides. The root envelope accepts
only `version`, `chainId`, `createdAt`, `meta` and `transactions`. A Safe declared
in `meta.createdFromSafeAddress` must be a nonempty valid address and agree with
the claim; otherwise supply the Safe in the claim. The profile is bounded to
1 MiB of source JSON, 128 calls, 32 inputs per method, and 64 characters per
function name. Static arguments add one 32-byte ABI word each, so a decoded method
is at most 1028 calldata bytes under this profile. Source descriptors vary in
size because they carry the parameter names, types and values. Equivalent decoded
and encoded calls have identical canonical bytes, on-chain calldata and gas cost.

See the [decoded fixture](../test/fixtures/tx-builder-decoded.json).

### Version evidence and reproduction

File `version`, app package version, and `meta.txBuilderVersion` are distinct.
EthStrat's custom writer reports `2.0.1` in metadata; that is not evidence that
an app package at that version produced the file. Metadata never selects the
profile automatically, and `static-v1` does not certify arbitrary exports from
any package release.

The four vectors in `tx-builder-static-vectors.json` were compared with the
original field parsers and `encodeToHexData` helpers from both pinned packages:

| Reference package | Pinned source | Encoder dependencies exercised | Result |
|---|---|---|---|
| Transaction Builder 1.18.3 | [safe-react-apps](https://github.com/safe-global/safe-react-apps/tree/e8cccfb9a1042fa2954087988bae59c3b8c81780/apps/tx-builder) | web3-eth-abi 1.8.1, web3-utils 1.8.1, @ethersproject/abi 5.7.0 | All four vectors match |
| Transaction Builder 2.1.0 | [safe-wallet-monorepo](https://github.com/safe-global/safe-wallet-monorepo/tree/71373370acd419db94100d1351207c2f0806535d/apps/tx-builder) | ethers 6.17.0 | All four vectors match |

The source interfaces match but the encoders and integer parsers differ. The
verified vectors cover all four supported types, uint8/uint256 maxima, an integer
above JavaScript's exact numeric range, unnamed inputs, both booleans and a
zero-argument call. The comparison runs the pinned encoder helpers, not the full
UI, SDK transaction assembly, historical complete dependency tree, or every
possible input. Normal tests independently compare the captured encoded fixture
with the shell and Solidity implementations, including forced MultiSend, gas
bindings, mixed claim profiles and nested approvals.

The optional [compatibility test](../test/compat/tx-builder-encoders.cjs) fetches
only pinned source helpers, verifies package versions and compares the fixtures.
With Node 24 and npm available, run it separately from the normal offline suite:

```sh
npm install --prefix /tmp/forge-attest-encoders --ignore-scripts --no-audit --no-fund \
  ethers@6.17.0 web3-eth-abi@1.8.1 web3-utils@1.8.1 @ethersproject/abi@5.7.0
NODE_PATH=/tmp/forge-attest-encoders/node_modules node test/compat/tx-builder-encoders.cjs
```

The test asserts the ABI module actually resolved by web3-eth-abi is 5.7.0, as in
the pinned legacy lockfile. Its pinned top-level encoder versions and captured
fixtures do not claim that every transitive dependency of the historical app has
been rebuilt. Running the ordinary regression suite needs no Node dependencies
or additional source downloads.

## Zeus traces

`input_format = "zeus-traces"` reads the calls of a script built on Zeus's
[`MultisigBuilder`](https://github.com/Layr-Labs/zeus-templates/blob/b4c42abc64bb7cc414819deb177fa2f924a761a7/src/templates/MultisigBuilder.sol).
Such a script writes no file. It emits `ZeusRequireMultisig(address, uint8)` and
makes its calls under `vm.startPrank(multisig)`. The Zeus CLI runs
`forge script <path> --sig 'execute()' --rpc-url <rpc> -vvvv --json`, reads the
Safe and call type from that event and the calls from the traces, batches them
with Safe protocol-kit and proposes the result. This reader does the same from
the run's own stdout, so the output file is replaced by the run.

```toml
producer_repo   = "https://github.com/Layr-Labs/eigenx-contracts"
producer_commit = "f0d751f5c9bc3f7fb42c02646f67e31dbc577467"
producer_setup  = "git submodule update --init --recursive"

[[run]]
script     = "script/releases/v1.0.4-init/2-acceptAdminAndSetLimits.s.sol"
rpc_env    = "MAINNET_RPC_URL"
fork_block = "23443614"

[run.env]
ZEUS_ENV = "mainnet"
ZEUS_ENV_computeOpsMultisig = "0x684cf8978c2815716c85eAa237E311f5a44e9e09"
# ... every ZEUS_ENV_* and ZEUS_DEPLOYED_* value the script reads

[[run.claim]]
output_path       = "zeus/2-acceptAdminAndSetLimits"
input_format      = "zeus-traces"
safe_version      = "1.4.1"
multisend_address = "0x38869bf66a61cF6bDB996A6aE40D5853Fd43B526"
safe_nonce        = "0"
expected_canonical_sha256 = "<canonical sha256>"
expected_safe_tx_hash     = "0x9e338be37a1756a80652767968a61be506fce16a0cbbec8d7441ff5e7724f478"
```

What the claim and the run must provide:

- Forge 1.8.0 or later. Older forge traces a call made under `vm.startPrank` as
  the script's own, so the run fails. The Action installs 1.7.1 by default: set
  its `foundry-version` input to `v1.8.0` or later.
- `fork_block` and `rpc_env`. The Zeus CLI keeps only calls that succeed, so a call
  that reverts at another block would drop out of the batch without a message. A
  claim without them is refused when the config is read.
- The run's `sig` defaults to `execute()`, and `-vvvv` is added so forge prints
  the traces. Set `sig` for a script with another entry point.
- Zeus injects `ZEUS_ENV_*` and `ZEUS_DEPLOYED_*` values from its environment
  metadata. Put the ones the script reads in `[run.env]`, which the verdict
  records. They decide which contracts the calls go to, so review them like
  calldata.
- `multisend_address`, because several calls are batched through the MultiSend
  that Safe protocol-kit chose. For the executed eigenx transaction that was the
  plain MultiSend of Safe 1.4.1 (`0x38869bf6…`), not MultiSendCallOnly. No default
  is guessed for other versions. `safe_nonce` is the Safe's nonce when the
  transaction was built. `chain_id` defaults to the run's RPC chain, since forge's
  JSON carries none.
- `output_path` only names the claim. Nothing is read from the clone at that
  path, and a script that writes it fails the run. Pin `expected_canonical_sha256`
  and `expected_safe_tx_hash`. The raw output holds gas figures, so
  `expected_output_sha256` is not meaningful here.

The reader takes the Safe and the call type (0 for Call, 1 for DelegateCall, applied
to every inner call) from exactly one `ZeusRequireMultisig` event emitted by the
script. It then walks the entry call's direct children, in order:

- Reads (`STATICCALL`) and calls to the cheatcode address are skipped.
- Every other child must be a successful `CALL` whose caller is the multisig.
  Its target, value and calldata become one batch entry. Values must be within
  JavaScript's exact integer range, because the Zeus CLI converts them through
  a JavaScript number.
- A reverted call, a call made by the script rather than the multisig, a `CREATE`
  or `DELEGATECALL`, a second execution block (a `setUp` trace), a second event,
  or no calls at all fails the run. The Zeus CLI would drop or include these
  without saying so.

Calls made by other contracts during those calls are not batch entries. The
batch then follows the ordinary rules: one call is sent directly, several are
packed into `multiSend(bytes)` and delegatecalled. The canonical SafeTx, verdict
schema and on-chain cost are those of the equivalent `tx-array`.

**Differs from the Zeus CLI on forge 1.8.0 and later.** The CLI keeps calls
whose trace caller is the script contract, working around
[foundry-rs/foundry#10050](https://github.com/foundry-rs/foundry/issues/10050).
[Forge 1.8.0 reports the pranked multisig](https://github.com/foundry-rs/foundry/pull/15801)
as the caller, so that filter keeps no calls there. This reader accepts the
multisig as caller and rejects a call whose caller is the script: older forge
reports a pranked call and the script's own that way, and the trace cannot tell
them apart. The verdict records the forge version; pin `expected_forge_version`
so the shape of the traces cannot change under a pin.

The shell reader selects children by `parent`. The Solidity cross-check selects
them from the entry call's `children`, reads the event with its own ABI decoding
and parses values separately. Input is limited to 8 MiB, and the Solidity side
re-parses it for every field it reads, so a trace with many calls makes
`forge test` slow.

Reproduction against the executed eigenx transaction (Safe `0x684c…9e09`, nonce 0,
block 23443615): run the script at `f0d751f` with forge 1.8.1 on a fork of block
23443614, with `ZEUS_ENV_PermissionController`, `ZEUS_ENV_computeOpsMultisig`,
`ZEUS_ENV_computeWhitelisterMultisig`, `ZEUS_ENV_MAX_GLOBAL_ACTIVE_APPS` and
`ZEUS_DEPLOYED_AppController_Proxy` set. Its four calls fold to `safeTxHash`
`0x9e338be3…`, the executed transaction. The environment values were read back from
that transaction, so this shows the traces and batching agree with the chain, not
that those values are right. The public repository starts on 2025-09-29, after the
transaction was executed, so `f0d751f` may differ from the commit it was built
from. [`test/fixtures/zeus-traces.json`](../test/fixtures/zeus-traces.json) is a
trimmed copy of that run's output. Protocol-kit's nonce and MultiSend choices were
checked against this one transaction only.

## Refused on purpose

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
