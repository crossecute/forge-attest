#!/usr/bin/env bash
#
# Shell-side test suite for forge-attest.
#
#   1. lib/normalize.sh: format detection, canonicalisation, guard rails
#   2. cast vs Solidity: the two hash derivations must agree on every fixture
#   3. attest.sh:        a full end-to-end run against a synthetic producer repo
#                         that emits a Transaction Builder batch
#   4. propose.sh:       signing and submission against a stubbed Transaction
#                         Service, and attest.sh --attest refusing unattested txs
#   5. skills:           the build-safe-tx template is byte-stable and attests
#   6. several claims:   one producer run per chain or one run for many, the
#                         completeness and deploy checks, and --attest across
#                         chains with its status table
#   7. summary.sh:       the action's job summary escapes what the claim controls
#   8. action.yml:       the Attest step reports a run that fails
#
# Usage: test/shell/run.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FIX="$ROOT/test/fixtures"
NORMALIZE="$ROOT/lib/normalize.sh"
DERIVE="$ROOT/lib/derive.sh"

SAFE="0x111CEEee040739fD91D29C34C33E6B3E112F2177"
NONCE="42"

PASS=0
FAILED=0
TMP="$(mktemp -d)"
ANVILS=""
trap 'kill $ANVILS 2>/dev/null; rm -rf "$TMP"' EXIT

if [[ -t 1 ]]; then GREEN=$'\033[32m'; RED=$'\033[31m'; BOLD=$'\033[1m'; RESET=$'\033[0m'
else GREEN=; RED=; BOLD=; RESET=; fi

source "$ROOT/test/shell/assertions.sh"

# normalize <fixture> [extra args...] -> canonical JSON on stdout
# A fixture is a name under test/fixtures, or an absolute path for one generated in $TMP.
fixture_path() { [[ "$1" == /* ]] && printf '%s' "$1" || printf '%s' "$FIX/$1"; }

normalize() {
  local f="$1"; shift
  bash "$NORMALIZE" --input "$(fixture_path "$f")" --safe "$SAFE" --nonce "$NONCE" "$@" 2>"$TMP/err"
}

# normalize_err <fixture> [extra args...] -> stderr, expects failure
normalize_err() {
  local f="$1"; shift
  bash "$NORMALIZE" --input "$FIX/$f" --safe "$SAFE" --nonce "$NONCE" "$@" 2>&1 >/dev/null
}

canonical_sha() { sha256sum | awk '{print $1}'; }

safe_tx_hash() { # <canonical json path>
  bash "$DERIVE" "$1" | grep '^SAFE_TX_HASH=' | cut -d= -f2
}

# ---------------------------------------------------------------- 1. normalize

group "normalize.sh: format detection"

fmt() { normalize "$1" "${@:2}" >/dev/null; sed -n 's/^ *format *: *//p' "$TMP/err"; }

assert_eq "detects tx-builder (Frax SafeTxHelper output)" \
  "$(fmt tx-builder-frax-optimism.json --summary)" "tx-builder"
assert_eq "detects a bare transaction array" \
  "$(fmt tx-array.json --summary --chain-id 1)" "tx-array"
assert_eq "detects a flat SafeTx object" \
  "$(fmt safe-tx-single.json --summary)" "safe-tx"
assert_eq "detects a plain call" \
  "$(fmt call.json --summary --chain-id 1)" "call"

group "normalize.sh: canonical form"

canon_frax="$TMP/frax.json"
normalize tx-builder-frax-optimism.json >"$canon_frax"

assert_eq "chainId is taken from the batch" \
  "$(jq -r .chainId "$canon_frax")" "10"
assert_eq "a 6-tx batch is signed as a delegatecall" \
  "$(jq -r .operation "$canon_frax")" "1"
assert_eq "…into MultiSendCallOnly 1.3.0" \
  "$(jq -r .to "$canon_frax")" "0x40a2accbd92bca938b02010e17a5b8929b49130d"
assert_eq "…with multiSend(bytes) calldata" \
  "$(jq -r .data "$canon_frax" | cut -c1-10)" "0x8d80ff0a"
assert_eq "the Safe binding comes from config" \
  "$(jq -r '[.safe, .nonce] | join(" ")' "$canon_frax")" \
  "$(printf '%s 42' "${SAFE,,}")"
assert_eq "every canonical scalar is a quoted string" \
  "$(jq -r '[.[] | type] | unique | join(",")' "$canon_frax")" "string"
assert_eq "canonical key order is fixed" \
  "$(jq -r 'keys_unsorted | join(",")' "$canon_frax")" \
  "safe,chainId,safeVersion,to,value,data,operation,safeTxGas,baseGas,gasPrice,gasToken,refundReceiver,nonce"

# The property the whole design rests on: `createdAt`, `meta`, key order, address
# checksum casing, hex casing and string-vs-number scalars are all presentation,
# and must not move the bytes that get signed.
assert_eq "volatile metadata does not change the canonical digest" \
  "$(normalize tx-builder-frax-optimism-restamped.json | canonical_sha)" \
  "$(cat "$canon_frax" | canonical_sha)"

assert_eq "a single-transaction batch is not wrapped in multiSend" \
  "$(normalize tx-builder-single.json | jq -r '[.to, .operation] | join(" ")')" \
  "0x000000000000000000000000000000000000dead 0"
assert_eq "null data becomes empty calldata" \
  "$(normalize tx-builder-single.json | jq -r .data)" "0x"
assert_eq "--batch-mode multisend wraps even a single transaction" \
  "$(normalize tx-builder-single.json --batch-mode multisend | jq -r .operation)" "1"
assert_eq "Safe 1.4.x selects the 1.4.1 MultiSendCallOnly" \
  "$(normalize tx-builder-frax-optimism.json --safe-version 1.4.1 | jq -r .to)" \
  "0x9641d764fc13c8b624c04430c7356c1c7c8102e2"

# The version -> MultiSend mapping must cover exactly the versions test/SafeTx.sol
# covers. A version one side maps and the other doesn't means the two derivations
# pick different `to` addresses and silently disagree.
assert_eq "Safe 1.5.x selects the 1.5.0 MultiSendCallOnly" \
  "$(normalize tx-builder-frax-optimism.json --safe-version 1.5.0 | jq -r .to)" \
  "0xa83c336b20401af773b6219ba5027174338d1836"
# The canonical MultiSendCallOnly is not universal; guessing it on a chain that
# uses a different deployment yields a `to` the Safe never calls.
assert_contains "zkSync Era refuses the canonical MultiSend default" \
  "$(normalize_err tx-builder-zksync-era.json)" \
  "chain 324 does not use the canonical MultiSendCallOnly"
assert_eq "…but an explicit address is honoured" \
  "$(normalize tx-builder-zksync-era.json --multisend 0xf220D3b4DFb23C4ade8C88E526C1353AbAcbC38F | jq -r .to)" \
  "0xf220d3b4dfb23c4ade8c88e526c1353abacbc38f"
assert_eq "Safe 1.5.0 has no divergent chains" \
  "$(normalize tx-builder-zksync-era.json --safe-version 1.5.0 | jq -r .to)" \
  "0xa83c336b20401af773b6219ba5027174338d1836"

assert_contains "an unknown Safe version is refused, not guessed at" \
  "$(normalize_err tx-builder-frax-optimism.json --safe-version 1.9.9)" \
  "no known MultiSendCallOnly for Safe 1.9.9"
assert_eq "…but works once the address is named" \
  "$(normalize tx-builder-frax-optimism.json --safe-version 1.9.9 \
       --multisend 0x9641d764fc13c8B624c04430C7356C1C7C8102e2 | jq -r .to)" \
  "0x9641d764fc13c8b624c04430c7356c1c7c8102e2"

# Gas/refund fields are hash inputs that no batch format carries, so they come
# from config, and must reach both derivations, not just this one.
assert_eq "gas fields land in the canonical form" \
  "$(normalize tx-builder-frax-optimism.json --gas-price 1000 --safe-tx-gas 50000 \
       | jq -r '[.gasPrice, .safeTxGas] | join(" ")')" \
  "1000 50000"

# The packed payload commits to each entry's length, so the Frax batch encodes to
# 6 * (1 + 20 + 32 + 32 + 164) = 1494 bytes. In the `multiSend(bytes)` calldata
# that length sits in the second word: "0x" + selector(8) + offset(64), so chars
# 75..138.
assert_eq "multiSend payload length is 6 * 249 bytes" \
  "$(jq -r .data "$canon_frax" | cut -c75-138 | sed 's/^0*//')" "5d6"

group "normalize.sh: a batch that binds itself"

for fixture in tx-builder-self-binding.json tx-builder-etherfi-binding.json; do
  assert_eq "$fixture supplies the Safe without config" \
    "$(bash "$NORMALIZE" --input "$FIX/$fixture" --nonce 42 | jq -r .safe)" "${SAFE,,}"
  assert_eq "$fixture accepts agreeing config" \
    "$(normalize "$fixture" | jq -r .safe)" "${SAFE,,}"
  assert_contains "$fixture rejects conflicting config" \
    "$(bash "$NORMALIZE" --input "$FIX/$fixture" --nonce 42 \
         --safe 0x000000000000000000000000000000000000b0b0 2>&1 >/dev/null)" \
    "safe address mismatch"
done
jq '.safe = (.safeAddress | ascii_downcase) | .meta.createdFromSafeAddress = .safeAddress' \
  "$FIX/tx-builder-etherfi-binding.json" >"$TMP/agreeing-safe.json"
assert_eq "all Safe declarations agree regardless of address casing" \
  "$(bash "$NORMALIZE" --input "$TMP/agreeing-safe.json" --nonce 42 | jq -r .safe)" "${SAFE,,}"
for safe_path in '["safe"]' '["safeAddress"]' '["meta","createdFromSafeAddress"]'; do
  jq --argjson path "$safe_path" 'setpath($path; "0x000000000000000000000000000000000000b0b0")' \
    "$TMP/agreeing-safe.json" >"$TMP/conflicting-safe.json"
  conflict_error=$(bash "$NORMALIZE" --input "$TMP/conflicting-safe.json" --nonce 42 2>&1 >/dev/null)
  assert_contains "conflicting $safe_path declaration is rejected without config" \
    "$conflict_error" "safe address mismatch"
  assert_contains "conflicting $safe_path declaration identifies the JSON source" \
    "$conflict_error" "but another JSON declaration says"
done
assert_contains "a file declaring no Safe still needs one" \
  "$(bash "$NORMALIZE" --input "$FIX/tx-builder-frax-optimism.json" --nonce 42 2>&1 >/dev/null)" \
  "no Safe address"

group "normalize.sh: a plain call"

# call.json is the call inside safe-tx-single.json. Bound to that file's Safe,
# nonce and chain it is the same transaction, so the canonical bytes must match.
assert_eq "a call bound by config is the complete SafeTx it describes" \
  "$(normalize call.json --chain-id 1 | canonical_sha)" \
  "$(normalize safe-tx-single.json | canonical_sha)"
assert_contains "a call needs a chainId from config" \
  "$(normalize_err call.json)" "no chainId"
assert_contains "a call needs a Safe address from config" \
  "$(bash "$NORMALIZE" --input "$FIX/call.json" --nonce 42 --chain-id 1 2>&1 >/dev/null)" "no Safe address"
assert_contains "a call needs a nonce from config" \
  "$(bash "$NORMALIZE" --input "$FIX/call.json" --safe "$SAFE" --chain-id 1 2>&1 >/dev/null)" "no Safe nonce"
assert_eq "a call keeps its operation, as a one-entry array does" \
  "$(jq '.operation = "1"' "$FIX/call.json" >"$TMP/call-dc.json"
     bash "$NORMALIZE" --input "$TMP/call-dc.json" --safe "$SAFE" --nonce 42 --chain-id 1 \
       | jq -r '[.to, .operation] | join(" ")')" \
  "0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48 1"
assert_eq "--batch-mode multisend wraps a call like a one-entry array" \
  "$(normalize call.json --chain-id 1 --batch-mode multisend | canonical_sha)" \
  "$(jq '[.]' "$FIX/call.json" >"$TMP/call-arr.json"
     bash "$NORMALIZE" --input "$TMP/call-arr.json" --safe "$SAFE" --nonce 42 --chain-id 1 \
       --batch-mode multisend | canonical_sha)"

# Any SafeTx field makes the object a SafeTx, and a SafeTx is never completed from
# config: a producer that dropped a field gets an error, not a guessed value.
assert_contains "a SafeTx missing a field is refused, even with the flag given" \
  "$(jq 'del(.nonce)' "$FIX/safe-tx-single.json" >"$TMP/partial.json"
     bash "$NORMALIZE" --input "$TMP/partial.json" --safe "$SAFE" --nonce 42 2>&1 >/dev/null)" \
  "safe-tx is missing nonce"
assert_contains "a SafeTx with an empty field is refused" \
  "$(jq '.safeTxGas = ""' "$FIX/safe-tx-single.json" >"$TMP/blank.json"
     bash "$NORMALIZE" --input "$TMP/blank.json" --safe "$SAFE" --nonce 42 2>&1 >/dev/null)" \
  "safe-tx is missing safeTxGas"
assert_contains "--format call refuses an object carrying SafeTx fields" \
  "$(normalize_err safe-tx-single.json --format call)" "call carries SafeTx fields"
assert_contains "--format safe-tx refuses a bare call" \
  "$(normalize_err call.json --format safe-tx --chain-id 1)" "safe-tx is missing safe, chainId"

group "normalize.sh: guard rails"

assert_contains "rejects a contractMethod entry with no encoded data" \
  "$(normalize_err tx-builder-contract-method.json)" "contractMethod but no encoded 'data'"
assert_contains "rejects an inner delegatecall under MultiSendCallOnly" \
  "$(normalize_err tx-builder-delegatecall.json)" "MultiSendCallOnly rejects"
assert_contains "rejects an inner delegatecall under the 1.5.0 CallOnly default" \
  "$(normalize_err tx-builder-delegatecall.json --safe-version 1.5.0)" "MultiSendCallOnly rejects"
assert_contains "rejects an inner delegatecall under a chain-specific CallOnly" \
  "$(normalize_err tx-builder-delegatecall.json --multisend 0xf220D3b4DFb23C4ade8C88E526C1353AbAcbC38F)" \
  "MultiSendCallOnly rejects"
# A missing exceptions table means the divergent-chain guard is not running. That
# must be loud, not a silent fallback to guessing the canonical address.
assert_contains "a missing exceptions table is fatal, not skipped" \
  "$(cp "$NORMALIZE" "$TMP/detached.sh"; cp "$ROOT/lib/common.sh" "$TMP/"; bash "$TMP/detached.sh" --input "$FIX/tx-builder-frax-optimism.json" \
       --safe "$SAFE" --nonce 42 2>&1 >/dev/null)" \
  "cannot check whether chain 10 uses the canonical MultiSendCallOnly"

assert_contains "accepts an inner delegatecall with an explicit MultiSend" \
  "$(normalize tx-builder-delegatecall.json --multisend 0xA238CBeb142c10Ef7Ad8442C6D1f9E89e07e7761 | jq -r .to)" \
  "0xa238cbeb142c10ef7ad8442c6d1f9e89e07e7761"
assert_contains "rejects --batch-mode single on a multi-transaction batch" \
  "$(normalize_err tx-builder-frax-optimism.json --batch-mode single)" "but the batch holds 6 transactions"
assert_contains "requires a Safe address for batches" \
  "$(bash "$NORMALIZE" --input "$FIX/tx-builder-frax-optimism.json" --nonce 1 2>&1 >/dev/null)" \
  "no Safe address"
assert_contains "requires a nonce for batches" \
  "$(bash "$NORMALIZE" --input "$FIX/tx-builder-frax-optimism.json" --safe "$SAFE" 2>&1 >/dev/null)" \
  "no Safe nonce"
assert_contains "requires a chainId when the JSON has none" \
  "$(normalize_err tx-array.json)" "no chainId"

# A config value that disagrees with the JSON is a tampering signal, not a
# preference to be silently resolved.
assert_contains "refuses to override a value the JSON already carries" \
  "$(normalize_err tx-builder-frax-optimism.json --chain-id 1)" "chainId mismatch"
assert_contains "accepts a config value that agrees with the JSON" \
  "$(normalize tx-builder-frax-optimism.json --chain-id 10 | jq -r .chainId)" "10"

assert_contains "rejects malformed JSON" \
  "$(printf 'not json' >"$TMP/bad.json"; bash "$NORMALIZE" --input "$TMP/bad.json" 2>&1 >/dev/null)" \
  "not valid JSON"
assert_contains "rejects an empty batch" \
  "$(printf '{"chainId":1,"transactions":[]}' >"$TMP/empty.json"; \
     bash "$NORMALIZE" --input "$TMP/empty.json" --safe "$SAFE" --nonce 1 2>&1 >/dev/null)" \
  "no transactions"

# ------------------------------------------------- 2. cast vs Solidity agreement

group "cast vs Solidity: independent derivations must agree"

mkdir -p "$ROOT/out"

cross_check() { # <label> <fixture> [normalize args...]
  local label="$1" fixture="$2"; shift 2
  local canon="$TMP/cross.json"
  if ! normalize "$fixture" "$@" >"$canon"; then
    fail "$label (normalize failed: $(cat "$TMP/err"))"; return
  fi
  local cast_hash; cast_hash=$(safe_tx_hash "$canon")

  # Point the Solidity cross-check at the *raw* fixture, exactly as attest.sh
  # does: it must normalise the batch itself rather than trusting normalize.sh.
  cp "$(fixture_path "$fixture")" "$ROOT/out/producer-tx.json"
  rm -f "$ROOT/out/solidity-safe-tx-hash.txt"

  # Mirror the normalize flags into the env attest.sh sets, so the Solidity side
  # is given exactly the same binding and any divergence is a real one.
  local force=""; [[ " $* " == *" --batch-mode multisend "* ]] && force=1
  local version=""; [[ " $* " == *" --safe-version "* ]] && version="1.4.1"
  local chain=""; [[ " $* " == *" --chain-id 1 "* ]] && chain="1"
  local multisend=""
  [[ " $* " == *" --multisend "* ]] && multisend="0xA238CBeb142c10Ef7Ad8442C6D1f9E89e07e7761"
  local gas_price=""; [[ " $* " == *" --gas-price "* ]] && gas_price="1000"
  local safe_tx_gas=""; [[ " $* " == *" --safe-tx-gas "* ]] && safe_tx_gas="50000"

  if ! ATTEST_JSON="out/producer-tx.json" \
       ATTEST_EXPECTED_SAFE_TX_HASH="$cast_hash" \
       ATTEST_SAFE="$SAFE" ATTEST_NONCE="$NONCE" ATTEST_CHAIN_ID="$chain" \
       ATTEST_SAFE_VERSION="$version" ATTEST_MULTISEND="$multisend" \
       ATTEST_FORCE_MULTISEND="$force" \
       ATTEST_GAS_PRICE="$gas_price" ATTEST_SAFE_TX_GAS="$safe_tx_gas" \
       forge test --root "$ROOT" --match-contract AttestTest -q >"$TMP/forge.log" 2>&1; then
    fail "$label"$'\n'"$(sed 's/^/      /' "$TMP/forge.log")"
    return
  fi
  assert_eq "$label" "$(tr 'A-Z' 'a-z' <"$ROOT/out/solidity-safe-tx-hash.txt")" "$cast_hash"
}

cross_check "flat SafeTx"                     safe-tx-single.json
cross_check "Frax Transaction Builder batch"  tx-builder-frax-optimism.json
cross_check "the same batch, re-stamped"      tx-builder-frax-optimism-restamped.json
cross_check "single-transaction batch"        tx-builder-single.json
cross_check "single-transaction batch, forced multiSend" \
                                              tx-builder-single.json --batch-mode multisend
cross_check "bare transaction array"          tx-array.json --chain-id 1
cross_check "plain call"                      call.json --chain-id 1
cross_check "plain call, forced multiSend"    call.json --chain-id 1 --batch-mode multisend
cross_check "batch declaring its own Safe"    tx-builder-self-binding.json
cross_check "ether.fi Safe binding"           tx-builder-etherfi-binding.json
cross_check "non-zero gas fields from config" tx-builder-frax-optimism.json --gas-price 1000 --safe-tx-gas 50000
cross_check "Safe 1.4.1 MultiSendCallOnly"    tx-builder-frax-optimism.json --safe-version 1.4.1
cross_check "explicit MultiSend, inner delegatecall" \
                                              tx-builder-delegatecall.json --multisend 0xA238CBeb142c10Ef7Ad8442C6D1f9E89e07e7761

# A batch whose multiSend calldata is over the 128 KiB one command-line argument may hold (#59).
# normalize used to pass it to cast as one argument, swallow the failure and emit empty data.
# Packed: 2 × 85 header bytes + 50,000 + 49,999 data bytes = 100,169, padded to 100,192.
large="$TMP/tx-builder-large.json"
word="deadbeef"; while (( ${#word} < 100000 )); do word+="$word"; done
jq -n --arg a "0x${word:0:100000}" --arg b "0x${word:0:99998}" '{version: "1.0", chainId: 1, meta: {},
  transactions: [{to: "0x000000000000000000000000000000000000dEaD", value: "0", data: $a},
                 {to: "0x000000000000000000000000000000000000bEEF", value: "1", data: $b}]}' >"$large"
normalize "$large" >"$TMP/large.json"
assert_eq "a batch over 128 KiB normalizes" "$?" "0"
assert_eq "…to the whole multiSend encoding: selector, offset, length and padded packed bytes" \
  "$(jq -r '.data | length' "$TMP/large.json")" "$(( 2 + 8 + 64 + 64 + 2 * 100192 ))"
cross_check "a batch over 128 KiB"            "$large"

# The pinned hash for the Frax batch, restated here so a change to *either*
# implementation has to be a deliberate edit to this file.
assert_eq "Frax batch hashes to the pinned value" \
  "$(safe_tx_hash "$canon_frax")" \
  "0xa55af81f3e8e946ba3989ba04fe1fa0685a104114c479e05f0367bba8c712680"
normalize call.json --chain-id 1 >"$TMP/call.json"
assert_eq "plain call hashes to the pinned value" \
  "$(safe_tx_hash "$TMP/call.json")" \
  "0xd0e33f3b88aceb5122db6ad935c1d709c7602f8ed92fc6b27bdd507902bdf534"

# --------------------------------------------------------------- nested Safes

group "nested.sh: the approval a child Safe sends"

NESTED="$ROOT/lib/nested.sh"
PARENT_HASH="0x6dadc73a833c7960871e229102e841631c21a2c4804ab190432fec57ebacce57"
CHILD="0x2222AA22bb22CC22dd22ee22fF220022110022FF"

nested() { bash "$NESTED" --parent-safe "$SAFE" --parent-hash "$PARENT_HASH" \
             --child-safe "$CHILD" --child-nonce 7 --chain-id 1 "$@"; }
nested >"$TMP/child.json"

assert_eq "the approval is sent to the parent Safe" \
  "$(jq -r .to "$TMP/child.json")" "${SAFE,,}"
assert_eq "…and signed by the child" \
  "$(jq -r .safe "$TMP/child.json")" "${CHILD,,}"
assert_eq "…as a plain zero-value CALL" \
  "$(jq -r '[.value, .operation] | join(" ")' "$TMP/child.json")" "0 0"
assert_eq "…carrying approveHash(parentHash)" \
  "$(jq -r .data "$TMP/child.json")" "0xd4d9bdcd${PARENT_HASH#0x}"
# Same value the Solidity side pins, so the two constructions agree.
assert_eq "the approval hashes to the pinned value" \
  "$(safe_tx_hash "$TMP/child.json")" \
  "0x73c63c06ac272032873f01cc1a80394bda911d061501699ad598f56d03313105"

assert_contains "a Safe cannot approve on itself" \
  "$(bash "$NESTED" --parent-safe "$SAFE" --parent-hash "$PARENT_HASH" --child-safe "$SAFE" \
       --child-nonce 7 --chain-id 1 2>&1 >/dev/null)" "the same Safe"
# Solidity rejects chainId 0, so accepting it here would produce a hash the
# cross-check could never match.
assert_contains "chain id 0 is refused, as it is on the Solidity side" \
  "$(bash "$NESTED" --parent-safe "$SAFE" --parent-hash "$PARENT_HASH" --child-safe "$CHILD" \
       --child-nonce 7 --chain-id 0 2>&1 >/dev/null)" "must be a positive integer"
assert_contains "a malformed parent hash is refused" \
  "$(bash "$NESTED" --parent-safe "$SAFE" --parent-hash 0xdead --child-safe "$CHILD" \
       --child-nonce 7 --chain-id 1 2>&1 >/dev/null)" "must be a 32-byte hash"

group "nested.sh: the preimage-suffix approval"

# An executed approval on Ethereum (Safe 0xb291…Afef, nonce 205) is the plain call
# followed by the parent transaction. Rebuilding it from the parent must give the
# same bytes and the same hash.
RC_SAFE="0x47c71dFEB55Ebaa431Ae3fbF99Ea50e0D3d30fA8"
RC_HASH="0x0ea9a8fed74bc267e88a5de190ca88a3c63b5963784f50176bfd0f4fb523f8e4"
RC_CHILD="0xb291232F480F41c75802C4a60F1D2AC03404Afef"
suffix_approval() { bash "$NESTED" --parent-safe "$RC_SAFE" --parent-hash "$RC_HASH" \
  --child-safe "$RC_CHILD" --child-nonce 205 --chain-id 1 --approval preimage-suffix \
  --parent-canonical "${PARENT_FILE:-$FIX/nested-preimage-parent.json}" "$@"; }
suffix_approval >"$TMP/child-suffix.json"
assert_eq "the suffix approval equals the executed calldata" \
  "$(jq -r .data "$TMP/child-suffix.json")" "$(cat "$FIX/nested-preimage-child-205.hex")"
assert_eq "…and hashes to the executed safeTxHash" \
  "$(safe_tx_hash "$TMP/child-suffix.json")" \
  "0xcce0f737311aecf1b4a54acae4d57231d60c435e764e3cbc924a9a4a15f707cb"
assert_eq "…which is not the plain approval's hash" \
  "$(bash "$NESTED" --parent-safe "$RC_SAFE" --parent-hash "$RC_HASH" --child-safe "$RC_CHILD" \
       --child-nonce 205 --chain-id 1 --approval plain | { cat >"$TMP/plain205.json"; safe_tx_hash "$TMP/plain205.json"; })" \
  "0x923b5ac925dd0c5384893336eb7f9f7408d59a776eb8881bb0d6883d2eb2db9c"

# The hand-built encoding must equal cast's, including padding of data that is not
# a whole number of words, a delegatecall, value, gas fields and a gas token.
jq -n '{safe:"0x47c71dfeb55ebaa431ae3fbf99ea50e0d3d30fa8", chainId:"1", safeVersion:"1.3.0",
  to:"0x40a2accbd92bca938b02010e17a5b8929b49130d", value:"5", data:("0x"+("ab"*33)), operation:"1",
  safeTxGas:"3", baseGas:"4", gasPrice:"5", gasToken:"0x00000000000000000000000000000000000000aa",
  refundReceiver:"0x00000000000000000000000000000000000000bb", nonce:"9"}' >"$TMP/odd-parent.json"
for f in "$FIX/nested-preimage-parent.json" "$TMP/odd-parent.json"; do
  PARENT_FILE="$f" suffix_approval >"$TMP/suffix-case.json"
  mine=$(jq -r .data "$TMP/suffix-case.json")
  want=$(jq -r '"0xd4d9bdcd'"${RC_HASH#0x}"'fb4e87b0" + ""' "$TMP/suffix-case.json")$(cast abi-encode \
    "f((uint256,address,uint256,address,uint256,bytes,uint8,uint256,uint256,uint256,address,address)[])" \
    "[($(jq -r '[.chainId, .safe, .nonce, .to, .value, .data, .operation, .safeTxGas, .baseGas, .gasPrice, .gasToken, .refundReceiver] | join(",")' "$f"))]" | sed 's/^0x//')
  assert_eq "the hand-built suffix equals cast abi-encode ($(basename "$f"))" "$mine" "$want"
done

# A parent whose data is over the 128 KiB one argument may hold (#59): the approval carries it.
# Body: 16 head words, then the 100,260 data bytes padded to 100,288.
jq --arg s "${RC_SAFE,,}" '.safe = $s' "$TMP/large.json" >"$TMP/large-parent.json"
PARENT_FILE="$TMP/large-parent.json" suffix_approval >"$TMP/large-suffix.json"
assert_eq "a suffix approval for a parent over 128 KiB is built" "$?" "0"
assert_eq "…and carries the whole parent preimage" \
  "$(jq -r '.data | length' "$TMP/large-suffix.json")" "$(( 2 + 8 + 64 + 8 + 16 * 64 + 2 * 100288 ))"

assert_contains "preimage-suffix needs the parent transaction" \
  "$(bash "$NESTED" --parent-safe "$RC_SAFE" --parent-hash "$RC_HASH" --child-safe "$RC_CHILD" \
       --child-nonce 205 --chain-id 1 --approval preimage-suffix 2>&1 >/dev/null)" "needs --parent-canonical"
assert_contains "…and it must be for the same Safe" \
  "$(bash "$NESTED" --parent-safe "$SAFE" --parent-hash "$RC_HASH" --child-safe "$RC_CHILD" \
       --child-nonce 205 --chain-id 1 --approval preimage-suffix \
       --parent-canonical "$FIX/nested-preimage-parent.json" 2>&1 >/dev/null)" "not for --parent-safe"
assert_contains "…and the same chain" \
  "$(bash "$NESTED" --parent-safe "$RC_SAFE" --parent-hash "$RC_HASH" --child-safe "$RC_CHILD" \
       --child-nonce 205 --chain-id 8453 --approval preimage-suffix \
       --parent-canonical "$FIX/nested-preimage-parent.json" 2>&1 >/dev/null)" "not for --chain-id"
assert_contains "the plain approval takes no parent transaction" \
  "$(bash "$NESTED" --parent-safe "$RC_SAFE" --parent-hash "$RC_HASH" --child-safe "$RC_CHILD" \
       --child-nonce 205 --chain-id 1 --parent-canonical "$FIX/nested-preimage-parent.json" 2>&1 >/dev/null)" \
  "only applies to --approval preimage-suffix"
assert_contains "an unknown approval profile is refused" \
  "$(bash "$NESTED" --parent-safe "$RC_SAFE" --parent-hash "$RC_HASH" --child-safe "$RC_CHILD" \
       --child-nonce 205 --chain-id 1 --approval other 2>&1 >/dev/null)" "must be plain or preimage-suffix"

group "--help prints only the header block"

# Each script and a comment from its body, which is not help text.
while IFS=$'\t' read -r script later; do
  help=$(bash "$ROOT/$script" --help)
  assert_contains "$script --help prints its usage" "$help" "Usage:"
  if [[ "$help" == *"$later"* || "$help" == *'/usr/bin/env'* ]]; then
    fail "$script --help prints nothing outside the header"
  else pass "$script --help prints nothing outside the header"; fi
done <<'CASES'
attest.sh	In JSON mode stdout is reserved
lib/normalize.sh	Canonical MultiSendCallOnly deployments
lib/nested.sh	Solidity rejects chainId 0 outright
CASES

# ------------------------------------------------------------ 3. end-to-end run

group "attest.sh: end-to-end against a batch-emitting producer"

PRODUCER="$TMP/producer"
mkdir -p "$PRODUCER/script"
cat >"$PRODUCER/foundry.toml" <<'EOF'
[profile.default]
src = "script"
script = "script"
out = "forge-out"
libs = []
solc = "0.8.28"
fs_permissions = [{ access = "read-write", path = "./out" }]
EOF
# A miniature stand-in for FraxFinance's SafeTxHelper: same output shape, and the
# same volatile `createdAt` stamp that makes a byte-exact sha256 useless.
cat >"$PRODUCER/script/BuildBatch.s.sol" <<'EOF'
// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface Vm {
    function toString(address value) external pure returns (string memory);
    function toString(uint256 value) external pure returns (string memory);
    function toString(bytes calldata value) external pure returns (string memory);
    function projectRoot() external view returns (string memory);
    function createDir(string calldata path, bool recursive) external;
    function writeFile(string calldata path, string calldata data) external;
}

contract BuildBatch {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function run() external {
        address token = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
        bytes memory a = abi.encodeWithSignature("approve(address,uint256)", address(0xBEEF), 1e6);
        bytes memory b = abi.encodeWithSignature("transfer(address,uint256)", address(0xDEAD), 1e6);

        string memory json = string.concat(
            '{\n  "version": "1.0",\n  "chainId": 1,\n  "createdAt": ',
            vm.toString(block.timestamp * 1000),
            ',\n  "meta": { "name": "Transactions Batch", "description": "" },\n  "transactions": [\n',
            '    { "to": "', vm.toString(token), '", "value": "0", "data": "', vm.toString(a), '", "operation": "0" },\n',
            '    { "to": "', vm.toString(token), '", "value": "0", "data": "', vm.toString(b), '", "operation": "0" }\n',
            "  ]\n}\n"
        );

        string memory outDir = string.concat(vm.projectRoot(), "/out");
        vm.createDir(outDir, true);
        vm.writeFile(string.concat(outDir, "/batch.json"), json);
    }
}
EOF
printf 'out/\nforge-out/\ncache/\n' >"$PRODUCER/.gitignore"
(
  cd "$PRODUCER"
  git init --quiet
  git -c user.email=t@t -c user.name=t add -A
  git -c user.email=t@t -c user.name=t commit --quiet -m "batch producer"
) >/dev/null 2>&1
PRODUCER_COMMIT=$(git -C "$PRODUCER" rev-parse HEAD)

# Derive the expectations the way an operator would the first time round.
(cd "$PRODUCER" && forge script script/BuildBatch.s.sol:BuildBatch >/dev/null 2>&1)
E2E_CANON="$TMP/e2e-canonical.json"
bash "$NORMALIZE" --input "$PRODUCER/out/batch.json" --safe "$SAFE" --nonce 7 >"$E2E_CANON" 2>/dev/null
E2E_SHA=$(canonical_sha <"$E2E_CANON")
E2E_HASH=$(safe_tx_hash "$E2E_CANON")

write_config() { # <path> <canonical sha> <expected hash>
  cat >"$1" <<EOF
producer_repo   = "file://$PRODUCER"
producer_commit = "$PRODUCER_COMMIT"
producer_setup  = ""
producer_script = "script/BuildBatch.s.sol:BuildBatch"
output_path     = "out/batch.json"
input_format    = "auto"
batch_mode      = "auto"
safe_version    = "1.3.0"
expected_output_sha256    = ""
expected_canonical_sha256 = "$2"
expected_safe_tx_hash     = "$3"
safe_network = ""
safe_address = "$SAFE"
safe_nonce   = "7"
EOF
}

write_config "$TMP/e2e.toml" "$E2E_SHA" "$E2E_HASH"
e2e_out=$(bash "$ROOT/attest.sh" --config "$TMP/e2e.toml" 2>&1)
e2e_rc=$?
if [[ $e2e_rc -eq 0 ]]; then pass "a correct claim is ATTESTED"
else fail "a correct claim is ATTESTED"$'\n'"$(sed 's/^/      /' <<<"$e2e_out")"; fi
assert_contains "…and says so" "$e2e_out" "ATTESTED"
assert_contains "…reporting the detected format" "$e2e_out" "format   : tx-builder"
assert_contains "…and the inner transaction count" "$e2e_out" "inner tx : 2"
assert_contains "…with Solidity agreeing with cast" "$e2e_out" "Solidity agrees with cast"
assert_contains "…not claiming a queue it never read" "$e2e_out" \
  "ATTESTED  the derived Safe tx is exactly the output of script/BuildBatch.s.sol:BuildBatch@${PRODUCER_COMMIT:0:12} (queue not checked)"

mkdir -p "$TMP/relative-forge"
ln -s "$(type -P forge)" "$TMP/relative-forge/forge"
sed 's|^producer_setup .*|producer_setup = "mkdir relative-forge; ln -s /bin/false relative-forge/forge"|' \
  "$TMP/e2e.toml" >"$TMP/relative-forge.toml"
relative_out=$(cd "$TMP" && PATH="relative-forge:$PATH" bash "$ROOT/attest.sh" \
  --config "$TMP/relative-forge.toml" --json 2>"$TMP/relative-forge.err")
assert_eq "the producer cannot shadow Forge through a relative PATH entry" \
  "$(jq -r .attested <<<"$relative_out")" true

# The producer stamps a wall-clock `createdAt`, so the raw bytes drift between
# runs while the canonical digest does not. That is the point of the extra pin.
sleep 1
(cd "$PRODUCER" && forge script script/BuildBatch.s.sol:BuildBatch >/dev/null 2>&1)
assert_eq "the canonical digest survives a re-run" \
  "$(bash "$NORMALIZE" --input "$PRODUCER/out/batch.json" --safe "$SAFE" --nonce 7 2>/dev/null | canonical_sha)" \
  "$E2E_SHA"

write_config "$TMP/e2e-bad-hash.toml" "$E2E_SHA" \
  "0x0000000000000000000000000000000000000000000000000000000000000000"
bad_out=$(bash "$ROOT/attest.sh" --config "$TMP/e2e-bad-hash.toml" 2>&1)
bad_rc=$?
if [[ $bad_rc -ne 0 ]]; then pass "a wrong expected_safe_tx_hash is NOT ATTESTED"
else fail "a wrong expected_safe_tx_hash was accepted"; fi
assert_contains "…and says which check failed" "$bad_out" "NOT ATTESTED"

write_config "$TMP/e2e-bad-sha.toml" "deadbeef" "$E2E_HASH"
sha_out=$(bash "$ROOT/attest.sh" --config "$TMP/e2e-bad-sha.toml" 2>&1)
sha_rc=$?
if [[ $sha_rc -ne 0 ]]; then pass "a wrong canonical sha256 is NOT ATTESTED"
else fail "a wrong canonical sha256 was accepted"; fi
assert_contains "…naming the canonical digest" "$sha_out" "canonical sha256 mismatch"

# Binding the same batch to a different nonce must change the transaction, and
# therefore break a claim pinned to the old one.
sed 's/^safe_nonce.*/safe_nonce   = "8"/' "$TMP/e2e.toml" >"$TMP/e2e-nonce.toml"
nonce_out=$(bash "$ROOT/attest.sh" --config "$TMP/e2e-nonce.toml" 2>&1)
nonce_rc=$?
if [[ $nonce_rc -ne 0 ]]; then pass "re-binding the batch to another nonce is NOT ATTESTED"
else fail "a nonce change went undetected"; fi
assert_contains "…because the signed hash changed" "$nonce_out" "cast-derived hash != pinned expected_safe_tx_hash"

# forge test exits 0 when nothing matches, so a cross-check pointed at no tests
# must not count as agreement.
notest_out=$(FOUNDRY_NO_MATCH_TEST=test_SafeTxHashMatchesExpected bash "$ROOT/attest.sh" --config "$TMP/e2e.toml" --json 2>/dev/null)
assert_eq "a Solidity cross-check that runs no test is NOT ATTESTED" \
  "$(jq -r '.failures[]' <<<"$notest_out")" "Solidity cross-check ran no test: it wrote no hash"

# With nothing pinned, cast agreeing with Solidity is the only check left, and
# that ties the output to nothing anyone reviewed.
write_config "$TMP/e2e-unpinned.toml" "" ""
unpinned_out=$(bash "$ROOT/attest.sh" --config "$TMP/e2e-unpinned.toml" --json 2>"$TMP/unpinned.err")
unpinned_rc=$?
if [[ $unpinned_rc -ne 0 ]]; then pass "a claim with no expected hash pinned is NOT ATTESTED"
else fail "a claim with no expected hash pinned was accepted"; fi
assert_eq "…and --json says attested is false" "$(jq -r .attested <<<"$unpinned_out")" "false"
assert_contains "…naming the reason" "$(cat "$TMP/unpinned.err")" "no expected hash pinned"
assert_eq "…while still reporting the hash to pin" "$(jq -r .hashes.safe_tx <<<"$unpinned_out")" "$E2E_HASH"

write_config "$TMP/e2e-hash-only.toml" "" "$E2E_HASH"
if bash "$ROOT/attest.sh" --config "$TMP/e2e-hash-only.toml" >/dev/null 2>&1; then
  pass "pinning expected_safe_tx_hash alone is enough to attest"
else fail "pinning expected_safe_tx_hash alone is enough to attest"; fi

group "attest.sh: runs from one checkout do not share files"

# Before the first run's cross-check, a stand-in forge does a whole second run, so
# that the second run's files are the newest ones when the first is verified.
mkdir -p "$TMP/overlap/bin"
cat >"$TMP/overlap/bin/forge" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == test && -n "${OVERLAP_CONFIG:-}" ]]; then
  config="$OVERLAP_CONFIG"; unset OVERLAP_CONFIG
  bash "$OVERLAP_ROOT/attest.sh" --config "$config" --json >"$OVERLAP_VERDICT" 2>/dev/null
fi
exec "$REAL_FORGE" "$@"
EOF
chmod +x "$TMP/overlap/bin/forge"
# The second run attests a different transaction, so reading its files shows.
bash "$NORMALIZE" --input "$FIX/safe-tx-single.json" >"$TMP/overlap-canon.json" 2>/dev/null
cat >"$TMP/overlap.toml" <<EOF
producer_repo   = "file://$PRODUCER"
producer_commit = "$PRODUCER_COMMIT"
producer_setup  = "mkdir -p out && cp '$FIX/safe-tx-single.json' out/other.json"
producer_script = "script/BuildBatch.s.sol:BuildBatch"
output_path     = "out/other.json"
unclaimed       = ["out/batch.json"]
expected_safe_tx_hash = "$(safe_tx_hash "$TMP/overlap-canon.json")"
EOF
run_dirs=$(compgen -G "$ROOT/out/run.*")
real_forge=$(type -P forge)
outer_out=$(PATH="$TMP/overlap/bin:$PATH" REAL_FORGE="$real_forge" OVERLAP_ROOT="$ROOT" \
  OVERLAP_CONFIG="$TMP/overlap.toml" OVERLAP_VERDICT="$TMP/inner.json" \
  bash "$ROOT/attest.sh" --config "$TMP/e2e.toml" --json 2>/dev/null)
assert_eq "a run overlapped by another claim's run is ATTESTED" "$(jq -r .attested <<<"$outer_out")" "true"
assert_eq "…as is the overlapping one" "$(jq -r .attested "$TMP/inner.json")" "true"
assert_eq "…and neither leaves its directory behind" "$(compgen -G "$ROOT/out/run.*")" "$run_dirs"

group "attest.sh: a Safe too old to derive fails its claim"

jq '.safeVersion = "1.1.1"' "$FIX/safe-tx-single.json" >"$TMP/old-safe.json"
# The old claim follows one that derived, whose hashes must not stand in for its own.
cat >"$TMP/old-safe.toml" <<EOF
producer_repo   = "file://$PRODUCER"
producer_commit = "$PRODUCER_COMMIT"
producer_setup  = "mkdir -p out && cp '$TMP/old-safe.json' out/old.json"
[[run]]
script = "script/BuildBatch.s.sol:BuildBatch"
[[run.claim]]
output_path  = "out/batch.json"
safe_address = "$SAFE"
safe_nonce   = "7"
expected_safe_tx_hash = "$E2E_HASH"
[[run.claim]]
output_path  = "out/old.json"
expected_output_sha256 = "$(canonical_sha <"$TMP/old-safe.json")"
EOF
old_out=$(bash "$ROOT/attest.sh" --config "$TMP/old-safe.toml" --json 2>"$TMP/old.err")
assert_eq "a Safe < 1.3.0 is NOT ATTESTED, with a verdict" "$(jq -r .attested <<<"$old_out")" "false"
assert_eq "…failing only its own claim, saying why" "$(jq -r '.failures[]' <<<"$old_out")" \
  "[out/old.json] cannot derive the Safe tx hash for Safe 1.1.1 (see the error above)"
assert_eq "…and taking no hash from the claim before it" \
  "$(jq -r '.claims[1].hashes | .safe_tx + .domain + .message' <<<"$old_out")" ""
assert_contains "…with the deriver's reason in the report" "$(cat "$TMP/old.err")" \
  "Safe version 1.1.1 < 1.3.0 is not supported"

group "attest.sh: an output file committed at the pinned commit"

# Producers such as frax-oft-upgradeable commit their generated JSON, and some
# write it only conditionally. The committed copy here is tampered: it moves the
# transfer to 0xBAD. Only a file the script itself wrote may be attested.
STALE="$TMP/stale-producer"
mkdir -p "$STALE/script" "$STALE/out"
cp "$PRODUCER/foundry.toml" "$STALE/foundry.toml"
cat >"$STALE/script/Committed.s.sol" <<'EOF'
// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface Vm {
    function projectRoot() external view returns (string memory);
    function writeFile(string calldata path, string calldata data) external;
}

contract NoWrite {
    function run() external {}
}

contract Write {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function run() external {
        vm.writeFile(
            string.concat(vm.projectRoot(), "/out/committed.json"),
            '{"version":"1.0","chainId":1,"transactions":[{"to":"0x000000000000000000000000000000000000dEaD","value":"1","data":"0x","operation":"0"}]}\n'
        );
    }
}
EOF
printf '{"version":"1.0","chainId":1,"transactions":[{"to":"0x0000000000000000000000000000000000000BAD","value":"1","data":"0x","operation":"0"}]}\n' \
  >"$STALE/out/committed.json"
printf 'forge-out/\ncache/\n' >"$STALE/.gitignore"
(
  cd "$STALE"
  git init --quiet
  git -c user.email=t@t -c user.name=t add -A
  git -c user.email=t@t -c user.name=t commit --quiet -m "producer with a committed output"
) >/dev/null 2>&1

stale_config() { # <path> <script contract> <json to pin from>
  local canon="$TMP/stale-canonical.json"
  bash "$NORMALIZE" --input "$3" --safe "$SAFE" --nonce 7 >"$canon" 2>/dev/null
  sed -e "s|^producer_repo .*|producer_repo   = \"file://$STALE\"|" \
      -e "s|^producer_commit .*|producer_commit = \"$(git -C "$STALE" rev-parse HEAD)\"|" \
      -e "s|^producer_script .*|producer_script = \"script/Committed.s.sol:$2\"|" \
      -e "s|^output_path .*|output_path     = \"out/committed.json\"|" \
      -e "s|^expected_canonical_sha256 .*|expected_canonical_sha256 = \"$(canonical_sha <"$canon")\"|" \
      -e "s|^expected_safe_tx_hash .*|expected_safe_tx_hash     = \"$(safe_tx_hash "$canon")\"|" \
      "$TMP/e2e.toml" >"$1"
}

# Pinned from the committed file, as an operator's first run would have done.
stale_config "$TMP/stale.toml" NoWrite "$STALE/out/committed.json"
stale_out=$(bash "$ROOT/attest.sh" --config "$TMP/stale.toml" 2>&1)
if [[ $? -ne 0 ]]; then pass "a committed output the script did not write is not attested"
else fail "a committed output the script did not write was attested"; fi
assert_contains "…saying the script did not produce it" "$stale_out" "script did not produce expected output"

# Clearing the path must not break a script that does write it: the
# regenerated file, not the committed one, is what gets attested.
printf '{"version":"1.0","chainId":1,"transactions":[{"to":"0x000000000000000000000000000000000000dEaD","value":"1","data":"0x","operation":"0"}]}\n' \
  >"$TMP/regenerated.json"
stale_config "$TMP/regen.toml" Write "$TMP/regenerated.json"
regen_out=$(bash "$ROOT/attest.sh" --config "$TMP/regen.toml" 2>&1)
if [[ $? -eq 0 ]]; then pass "a committed output the script rewrites is attested as rewritten"
else fail "a committed output the script rewrites is attested as rewritten"$'\n'"$(sed 's/^/      /' <<<"$regen_out")"; fi

sed "s|^producer_setup .*|producer_setup  = \"printenv SAFE_API_KEY >'$TMP/leak' \|\| true\"|" \
  "$TMP/e2e.toml" >"$TMP/leak.toml"
SAFE_API_KEY=test-key bash "$ROOT/attest.sh" --config "$TMP/leak.toml" >/dev/null 2>&1
assert_eq "the producer's setup does not see SAFE_API_KEY" "$(cat "$TMP/leak" 2>/dev/null || echo missing)" ""

group "attest.sh: the claim is read one way only"

claim_err() { # <config> -> combined output; the run must fail
  local out
  out=$(bash "$ROOT/attest.sh" --config "$1" 2>&1) && echo "UNEXPECTED SUCCESS"
  printf '%s' "$out"
}

{ cat "$TMP/e2e.toml"; echo 'expected_safe_tx_hash = "0x00"'; } >"$TMP/dup.toml"
assert_contains "a key set twice is refused" "$(claim_err "$TMP/dup.toml")" \
  "key set more than once: expected_safe_tx_hash"

{ cat "$TMP/e2e.toml"; echo '[extra]'; } >"$TMP/table.toml"
assert_contains "a [table] header is refused" "$(claim_err "$TMP/table.toml")" \
  "unsupported table header"

run_header() { # <script> [run keys...]
  printf '\n[[run]]\nscript = "%s"\n' "$1"
  printf '%s\n' "${@:2}"
}
run_config() {
  printf 'producer_repo = "file://%s"\nproducer_commit = "%s"\n' \
    "$PRODUCER" "$PRODUCER_COMMIT"
  run_header script/Build.s.sol:Build
}
run_claim() {
  printf '\n[[run.claim]]\noutput_path = "%s"\n' "${1:-out/tx.json}"
}
assert_run_config_error() { # <description> <expected error> [table lines...]
  local description="$1" expected="$2"
  shift 2
  { run_config; printf '%s\n' "$@"; run_claim; } >"$TMP/invalid-run.toml"
  assert_contains "$description" "$(claim_err "$TMP/invalid-run.toml")" "$expected"
}
assert_run_config_error "duplicate producer environment keys are refused" \
  "key set more than once: MODE" '[run.env]' 'MODE = "first"' 'MODE = "second"'
assert_run_config_error "invalid environment names are refused" \
  "invalid producer environment name: BAD-NAME" '[run.env]' 'BAD-NAME = "value"'
assert_run_config_error "run.env cannot restore the signing service credential" \
  "reserved producer environment name: SAFE_API_KEY" '[run.env]' 'SAFE_API_KEY = "value"'
for key in PATH IFS BASH_ENV ENV SHELLOPTS BASHOPTS CDPATH GLOBIGNORE \
  LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT DYLD_INSERT_LIBRARIES DYLD_LIBRARY_PATH \
  GLIBC_TUNABLES GCONV_PATH LIBPATH SHLIB_PATH; do
  assert_run_config_error "run.env refuses the execution environment setting $key" \
    "reserved producer environment name: $key" '[run.env]' "$key = \"value\""
done
assert_run_config_error "producer environment values must be strings" \
  "values must be double-quoted strings: MODE" '[run.env]' 'MODE = true'
assert_run_config_error "a repeated environment table is refused even when empty" \
  "repeated [run.env]" '[run.env]' '[run.env]'

for key in safe_address safe_nonce chain_id safe_network live output_path expected_safe_tx_hash; do
  assert_run_config_error "run.defaults refuses the claim-specific field $key" \
    "unknown key in [run.defaults]: $key" '[run.defaults]' "$key = \"value\""
done
assert_run_config_error "duplicate default keys are refused" \
  "key set more than once: input_format" '[run.defaults]' 'input_format = "tx-builder"' 'input_format = "call"'
assert_run_config_error "a repeated defaults table is refused even when empty" \
  "repeated [run.defaults]" '[run.defaults]' '[run.defaults]'
{ run_config; printf '[run.defaults]\ninput_format = "tx-builder"\nsafe_version = "1.3.0"\n'
  run_claim; printf 'safe_version = ""\n'
  run_header script/Build.s.sol:Build; run_claim out/second.json
} >"$TMP/default-scope.toml"
default_model=$(bash "$ROOT/lib/claims.sh" "$TMP/default-scope.toml")
assert_eq "a claim can explicitly clear a shared default" \
  "$(jq -r '.claims[0].safe_version' <<<"$default_model")" ''
assert_eq "shared defaults apply only within their run" \
  "$(jq -r '[.claims[].input_format] | join(",")' <<<"$default_model")" 'tx-builder,'

sed "s|^producer_commit .*|producer_commit = \"${PRODUCER_COMMIT:0:12}\"|" "$TMP/e2e.toml" >"$TMP/short.toml"
assert_contains "an abbreviated producer_commit is refused" "$(claim_err "$TMP/short.toml")" \
  "producer_commit must be a full lowercase commit SHA"

sed 's|^producer_commit .*|producer_commit = "--orphan=x"|' "$TMP/e2e.toml" >"$TMP/opt.toml"
assert_contains "a producer_commit shaped like a git option is refused" "$(claim_err "$TMP/opt.toml")" \
  "producer_commit must be a full lowercase commit SHA"

sed 's|^output_path .*|output_path     = "out/../../batch.json"|' "$TMP/e2e.toml" >"$TMP/dotdot.toml"
assert_contains "an output_path with '..' is refused" "$(claim_err "$TMP/dotdot.toml")" \
  "output_path must be relative"

# A misspelt pin would otherwise drop out of the claim without a word.
{ cat "$TMP/e2e.toml"; echo 'expected_safe_tx_hsah = "0x00"'; } >"$TMP/typo.toml"
assert_contains "an unknown key is refused" "$(claim_err "$TMP/typo.toml")" \
  "unknown key in the claim: expected_safe_tx_hsah"

{ cat "$TMP/e2e.toml"; echo 'safe_ui_prefix = "eth](https://evil.example)"'; } >"$TMP/prefix.toml"
assert_contains "a safe_ui_prefix that is not a short name is refused" "$(claim_err "$TMP/prefix.toml")" \
  "safe_ui_prefix must be a chain short name"

# A sender's addresses follow its nonce at the fork, so senders mean nothing
# without a fixed block, and only a run with rpc_env forks at one.
{ cat "$TMP/e2e.toml"; echo 'senders = ["0x000000000000000000000000000000000000dEaD"]'; } >"$TMP/senders.toml"
assert_contains "senders without fork_block are refused" "$(claim_err "$TMP/senders.toml")" \
  "senders needs fork_block"
{ cat "$TMP/e2e.toml"; echo 'fork_block = "12"'; } >"$TMP/fork.toml"
assert_contains "fork_block without rpc_env is refused" "$(claim_err "$TMP/fork.toml")" \
  "fork_block needs rpc_env"
{ cat "$TMP/e2e.toml"; printf 'rpc_env = "X"\nfork_block = "12"\nsenders = ["0xdead"]\n'; } >"$TMP/sender-bad.toml"
assert_contains "a sender that is not an address is refused" "$(claim_err "$TMP/sender-bad.toml")" \
  "senders must be addresses: 0xdead"

# A producer that commits its output directory as a symlink to elsewhere: the
# file there must be neither deleted nor attested.
LINKED="$TMP/linked-producer"
mkdir -p "$LINKED" "$TMP/outside"
cp -r "$PRODUCER/script" "$PRODUCER/foundry.toml" "$LINKED/"
ln -s "$TMP/outside" "$LINKED/out"
echo keep >"$TMP/outside/batch.json"
(
  cd "$LINKED"
  git init --quiet
  git -c user.email=t@t -c user.name=t add -A
  git -c user.email=t@t -c user.name=t commit --quiet -m "symlinked out/"
) >/dev/null 2>&1
sed -e "s|^producer_repo .*|producer_repo   = \"file://$LINKED\"|" \
    -e "s|^producer_commit .*|producer_commit = \"$(git -C "$LINKED" rev-parse HEAD)\"|" \
    "$TMP/e2e.toml" >"$TMP/linked.toml"
assert_contains "an output_path behind a symlink out of the clone is refused" \
  "$(claim_err "$TMP/linked.toml")" "output_path resolves outside the producer repo"
assert_eq "…and the file it points at is left alone" "$(cat "$TMP/outside/batch.json")" "keep"

group "attest.sh: a nested claim"

cat "$TMP/e2e.toml" >"$TMP/e2e-nested.toml"
cat >>"$TMP/e2e-nested.toml" <<EOF
child_safe    = "$CHILD"
child_nonce   = "7"
child_network = ""
expected_child_safe_tx_hash = ""
EOF
nested_out=$(bash "$ROOT/attest.sh" --config "$TMP/e2e-nested.toml" 2>&1)
nested_rc=$?
if [[ $nested_rc -eq 0 ]]; then pass "a nested claim is ATTESTED"
else fail "a nested claim is ATTESTED"$'\n'"$(sed 's/^/      /' <<<"$nested_out")"; fi
assert_contains "…reporting the child and its nonce" "$nested_out" "child    : $CHILD nonce 7"
assert_contains "…the hash it approves" "$nested_out" "approves : $E2E_HASH"
assert_contains "…and the hash its owners sign" "$nested_out" "signs    : 0x"
assert_contains "…with Solidity agreeing on the approval" "$nested_out" "Solidity agrees with cast on the approval"
# The parent hash binds the parent nonce and approveHash stores only a flag, so a
# stale parent nonce voids every approval silently. Say so in the verdict.
assert_contains "…and states the expiry condition" "$nested_out" "valid only while"

# The approval is derived, so pinning a wrong one must fail like any other pin.
sed 's|^expected_child_safe_tx_hash = ""|expected_child_safe_tx_hash = "0x0000000000000000000000000000000000000000000000000000000000000000"|' \
  "$TMP/e2e-nested.toml" >"$TMP/e2e-nested-bad.toml"
bad_nested=$(bash "$ROOT/attest.sh" --config "$TMP/e2e-nested-bad.toml" 2>&1)
if [[ $? -ne 0 ]]; then pass "a wrong expected_child_safe_tx_hash is NOT ATTESTED"
else fail "a wrong nested pin was accepted"; fi
assert_contains "…naming the nested pin" "$bad_nested" "expected_child_safe_tx_hash"

# A child bound to a different nonce is a different transaction.
sed 's|^child_nonce   = "7"|child_nonce   = "8"|' "$TMP/e2e-nested.toml" >"$TMP/e2e-nonce8.toml"
assert_ne "re-binding the approval to another child nonce changes what is signed" \
  "$(bash "$ROOT/attest.sh" --config "$TMP/e2e-nested.toml" 2>&1 | grep -oE 'signs    : 0x[a-f0-9]{64}')" \
  "$(bash "$ROOT/attest.sh" --config "$TMP/e2e-nonce8.toml" 2>&1 | grep -oE 'signs    : 0x[a-f0-9]{64}')"

# The suffix profile changes what the child's owners sign, and nothing else.
sed 's|^child_nonce   = "7"|child_nonce   = "7"\nchild_approval = "preimage-suffix"|' "$TMP/e2e-nested.toml" >"$TMP/e2e-suffix.toml"
suffix_out=$(bash "$ROOT/attest.sh" --config "$TMP/e2e-suffix.toml" --json 2>"$TMP/e2e-suffix.err")
suffix_rc=$?
if [[ $suffix_rc -eq 0 ]]; then pass "a preimage-suffix nested claim is ATTESTED"
else fail "a preimage-suffix nested claim is ATTESTED"$'\n'"$(sed 's/^/      /' "$TMP/e2e-suffix.err")"; fi
assert_eq "…recording the profile in the verdict" "$(jq -r .nested.approval <<<"$suffix_out")" "preimage-suffix"
assert_eq "…with Solidity agreeing on the approval" \
  "$(grep -c 'Solidity agrees with cast on the approval' "$TMP/e2e-suffix.err")" "1"
assert_ne "…signing a different transaction from the plain approval" \
  "$(jq -r .nested.safe_tx <<<"$suffix_out")" \
  "$(bash "$ROOT/attest.sh" --config "$TMP/e2e-nested.toml" --json 2>/dev/null | jq -r .nested.safe_tx)"
assert_eq "a plain claim records the plain profile" \
  "$(bash "$ROOT/attest.sh" --config "$TMP/e2e-nested.toml" --json 2>/dev/null | jq -r .nested.approval)" "plain"

sed 's|^child_nonce   = "7"|child_nonce   = "7"\nchild_approval = "other"|' "$TMP/e2e-nested.toml" >"$TMP/e2e-badapproval.toml"
assert_contains "an unknown child_approval is refused" "$(claim_err "$TMP/e2e-badapproval.toml")" \
  "child_approval must be plain or preimage-suffix"
{ cat "$TMP/e2e.toml"; echo 'child_approval = "preimage-suffix"'; } >"$TMP/e2e-nochild.toml"
assert_contains "child_approval without a child_safe is refused" "$(claim_err "$TMP/e2e-nochild.toml")" \
  "needs child_safe"
# Without child_safe the child pin is compared with nothing, so it cannot anchor.
{ cat "$TMP/e2e-unpinned.toml"; printf 'expected_child_safe_tx_hash = "0x%064d"\n' 1; } >"$TMP/e2e-childpin.toml"
assert_contains "a child pin without a child_safe is refused" "$(claim_err "$TMP/e2e-childpin.toml")" \
  "expected_child_safe_tx_hash needs child_safe"

# ------------------------------------------------------------ propose.sh

group "propose.sh: signing and submission"

# A stand-in for curl that serves canned Transaction Service responses from
# $STUB/safe.json and $STUB/queue.json, answers every POST with 201, and logs
# each request so a test can assert what was (or was not) sent.
STUB="$TMP/stub"
mkdir -p "$STUB/bin"
cat >"$STUB/bin/curl" <<'EOF'
#!/usr/bin/env bash
out="" method=GET body="" url="" auth=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -X) method="$2"; shift 2 ;;
    -H) [[ "$2" == Authorization:* ]] && auth="$2"; shift 2 ;;
    --data-binary) body="${2#@}"; shift 2 ;;
    -w|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
echo "$method $url" >>"$STUB/log"
[[ -n "$auth" ]] && echo "$auth" >>"$STUB/auth"
case "$method $url" in
  "GET "*/v1/safes/*)                  cp "$STUB/safe.json" "$out"; cat "$STUB/safe.status" 2>/dev/null || printf 200 ;;
  "GET "*/multisig-transactions/\?*)   cp "$STUB/queue.json" "$out"; printf 200 ;;
  POST*) cp "$body" "$STUB/posted.json"; echo '{}' >"$out"; printf 201 ;;
  *) printf 404 ;;
esac
EOF
chmod +x "$STUB/bin/curl"

# Anvil's well-known dev keys: test values only.
OWNER_PK=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
OWNER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
OTHER_PK=0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d
OTHER=0x70997970C51812dc3A010C7d01b50e0d17dc79C8
OTHER_HASH=0x1111111111111111111111111111111111111111111111111111111111111111

stub_state() { # <safe nonce> <queue results json> [owners json]
  rm -f "$STUB/log" "$STUB/auth" "$STUB/posted.json" "$STUB/safe.status"
  jq -n --argjson n "$1" --argjson o "${3:-[\"$OWNER\"]}" '{nonce: $n, owners: $o}' >"$STUB/safe.json"
  jq -n --argjson r "$2" '{count: ($r | length), results: $r}' >"$STUB/queue.json"
}
queued() { # <hash> <confirming owner...>
  local h="$1"; shift
  jq -n --arg h "$h" '[{safeTxHash: $h, confirmations: ($ARGS.positional | map({owner: .}))}]' --args "$@"
}
propose() { # <canonical> <hash> <pk> -> stdout of propose.sh, stderr in $TMP/propose.err
  PATH="$STUB/bin:$PATH" STUB="$STUB" SAFE_TX_SERVICE_URL=https://stub.invalid/tx-service/eth \
  SAFE_API_KEY=test-key \
    bash "$ROOT/lib/propose.sh" --canonical "$1" --hash "$2" --network ethereum -- --private-key "$3" \
    2>"$TMP/propose.err"
}
posts() { grep -c '^POST' "$STUB/log" 2>/dev/null || true; }

stub_state 7 '[]'
out=$(propose "$E2E_CANON" "$E2E_HASH" "$OWNER_PK")
assert_contains "an empty queue at the nonce is proposed" "$out" "PROPOSE_ACTION=proposed"
assert_contains "…to the v2 propose endpoint of the checksummed Safe" "$(cat "$STUB/log")" \
  "POST https://stub.invalid/tx-service/eth/api/v2/safes/$SAFE/multisig-transactions/"
assert_eq "…carrying the attested hash" "$(jq -r .contractTransactionHash "$STUB/posted.json")" "$E2E_HASH"
assert_eq "…and the signer as sender" "$(jq -r .sender "$STUB/posted.json")" "$OWNER"
assert_eq "…with operation and nonce as numbers" \
  "$(jq -c '[.operation, .nonce] | map(type)' "$STUB/posted.json")" '["number","number"]'
if cast wallet verify --address "$OWNER" --no-hash "$E2E_HASH" \
     "$(jq -r .signature "$STUB/posted.json")" >/dev/null 2>&1; then
  pass "…whose EIP-712 typed-data signature recovers over the derived hash"
else fail "…whose EIP-712 typed-data signature recovers over the derived hash"; fi
assert_contains "…sending the API key as a Bearer token" "$(cat "$STUB/auth")" "Authorization: Bearer test-key"

# A flat SafeTx on another chain and operation: cast's typed-data hash must still
# equal derive.sh's, or propose.sh refuses after signing.
single_canon="$TMP/single-canon.json"
bash "$NORMALIZE" --input "$FIX/safe-tx-single.json" >"$single_canon" 2>/dev/null
stub_state "$(jq -r .nonce "$single_canon")" '[]'
out=$(propose "$single_canon" "$(safe_tx_hash "$single_canon")" "$OWNER_PK")
assert_contains "a flat SafeTx signs over the same hash derive.sh computes" "$out" "PROPOSE_ACTION=proposed"

stub_state 7 "$(queued "$E2E_HASH" "$OTHER")"
out=$(propose "$E2E_CANON" "$E2E_HASH" "$OWNER_PK")
assert_contains "the same hash already queued gets a confirmation" "$out" "PROPOSE_ACTION=confirmed"
assert_contains "…posted to its confirmations endpoint" "$(cat "$STUB/log")" \
  "POST https://stub.invalid/tx-service/eth/api/v1/multisig-transactions/$E2E_HASH/confirmations/"
assert_eq "…carrying only the signature" "$(jq -c keys "$STUB/posted.json")" '["signature"]'

stub_state 7 "$(queued "$E2E_HASH" "${OWNER,,}")"
out=$(propose "$E2E_CANON" "$E2E_HASH" "$OWNER_PK")
assert_contains "a signer who already confirmed is not asked again" "$out" "PROPOSE_ACTION=already-confirmed"
assert_eq "…and nothing is posted" "$(posts)" "0"

stub_state 7 "$(queued "$OTHER_HASH" "$OTHER")"
if propose "$E2E_CANON" "$E2E_HASH" "$OWNER_PK" >/dev/null; then
  fail "a different transaction queued at the nonce was ignored"
else pass "a different transaction queued at the nonce is refused"; fi
assert_contains "…naming it" "$(cat "$TMP/propose.err")" "$OTHER_HASH"
assert_eq "…and nothing is posted" "$(posts)" "0"

stub_state 7 '[]'
if propose "$E2E_CANON" "$E2E_HASH" "$OTHER_PK" >/dev/null; then
  fail "a non-owner signer was accepted"
else pass "a signer who is not an owner is refused"; fi
assert_contains "…saying why" "$(cat "$TMP/propose.err")" "$OTHER is not an owner"
assert_eq "…and nothing is posted" "$(posts)" "0"

stub_state 8 '[]'
if propose "$E2E_CANON" "$E2E_HASH" "$OWNER_PK" >/dev/null; then
  fail "a used nonce was accepted"
else pass "a nonce the Safe has already used is refused"; fi
assert_contains "…saying why" "$(cat "$TMP/propose.err")" "nonce 7 has been used"

# The service is untrusted: a value it returns is checked against its expected
# shape before bash evaluates or prints it. Arithmetic on a raw string would
# expand a command substitution in an array subscript.
stub_state '"nonce[$(touch '"$TMP"'/pwned)]"' '[]'
if propose "$E2E_CANON" "$E2E_HASH" "$OWNER_PK" >/dev/null; then
  fail "a non-numeric nonce from the service was accepted"
else pass "a non-numeric nonce from the service is refused"; fi
assert_eq "…without evaluating it" "$(ls "$TMP/pwned" 2>/dev/null)" ""
assert_contains "…saying why" "$(cat "$TMP/propose.err")" "malformed nonce"

# Escape sequences could rewrite the hashes already on screen.
ESC=$'\e'
stub_state 7 "$(queued "0xab${ESC}[2K${ESC}[1Aspoofed" "$OTHER")"
if propose "$E2E_CANON" "$E2E_HASH" "$OWNER_PK" >/dev/null; then
  fail "a malformed queued hash from the service was accepted"
else pass "a malformed queued hash from the service is refused"; fi
assert_contains "…saying why" "$(cat "$TMP/propose.err")" "malformed safeTxHash"
assert_eq "…without printing escape sequences" "$(grep -c "$ESC" "$TMP/propose.err")" "0"

stub_state 7 '[]'
printf '%s' "${ESC}[2Kerror" >"$STUB/safe.json"; printf 500 >"$STUB/safe.status"
propose "$E2E_CANON" "$E2E_HASH" "$OWNER_PK" >/dev/null
assert_contains "an error response is reported" "$(cat "$TMP/propose.err")" "HTTP 500"
assert_eq "…without printing escape sequences" "$(grep -c "$ESC" "$TMP/propose.err")" "0"

stub_state 7 '[]'
if propose "$E2E_CANON" "$OTHER_HASH" "$OWNER_PK" >/dev/null; then
  fail "a canonical file that does not hash to --hash was accepted"
else pass "a canonical file that does not hash to --hash is refused"; fi
assert_contains "…saying why" "$(cat "$TMP/propose.err")" "not the attested $OTHER_HASH"
assert_eq "…before any request" "$(cat "$STUB/log" 2>/dev/null)" ""

# Without an override the network name picks the service, and it must agree
# with the transaction's own chain id.
rm -f "$STUB/log"
if PATH="$STUB/bin:$PATH" STUB="$STUB" bash "$ROOT/lib/propose.sh" --canonical "$E2E_CANON" \
     --hash "$E2E_HASH" --network optimism -- --private-key "$OWNER_PK" 2>"$TMP/propose.err" >/dev/null; then
  fail "a network on another chain was accepted"
else pass "a network whose chain differs from the transaction is refused"; fi
assert_contains "…saying why" "$(cat "$TMP/propose.err")" "is chain 10 but the transaction is for chain 1"

stub_state 7 '[]'
PATH="$STUB/bin:$PATH" STUB="$STUB" bash "$ROOT/lib/propose.sh" --canonical "$E2E_CANON" \
  --hash "$E2E_HASH" --network ethereum -- --private-key "$OWNER_PK" >/dev/null 2>&1
assert_eq "a network name resolves through safe_hashes.sh's base URL" \
  "$(head -1 "$STUB/log")" "GET https://api.safe.global/tx-service/eth/api/v1/safes/$SAFE/"

# A claim's URL that is neither the environment's nor Safe's own for the network
# could report anything as queued, so nothing is signed for it or sent to it.
key_sent_to() { # <SAFE_TX_SERVICE_URL> [--service-url <url>] -> "sent", "withheld" or "refused"
  stub_state 7 '[]'
  if ! PATH="$STUB/bin:$PATH" STUB="$STUB" SAFE_TX_SERVICE_URL="$1" SAFE_API_KEY=test-key \
       bash "$ROOT/lib/propose.sh" --canonical "$E2E_CANON" --hash "$E2E_HASH" --network ethereum "${@:2}" \
       -- --private-key "$OWNER_PK" >/dev/null 2>"$TMP/propose.err"; then
    if [[ ! -s "$STUB/log" ]] && grep -q 'only the claim names' "$TMP/propose.err"; then echo refused
    else echo "propose failed"; fi
  elif [[ -f "$STUB/auth" ]]; then echo sent
  else echo withheld; fi
}
assert_eq "the API key goes to Safe's service" "$(key_sent_to "")" "sent"
assert_eq "a service only the claim names is refused, before any request" \
  "$(key_sent_to "" --service-url https://other.invalid/tx-service/eth)" "refused"
assert_eq "…also while the environment names another" \
  "$(key_sent_to https://stub.invalid/tx-service/eth --service-url https://other.invalid/tx-service/eth)" "refused"
assert_eq "…also a host that only starts like Safe's" \
  "$(key_sent_to "" --service-url https://api.safe.global.other.invalid/tx-service/eth)" "refused"
assert_eq "…also Safe's host without https" \
  "$(key_sent_to "" --service-url http://api.safe.global/tx-service/eth)" "refused"
assert_eq "…also Safe's service for another chain" \
  "$(key_sent_to "" --service-url https://api.safe.global/tx-service/sep)" "refused"
assert_eq "the API key is not sent over plain http" \
  "$(key_sent_to http://stub.invalid/tx-service/eth)" "withheld"
assert_contains "…saying so" "$(cat "$TMP/propose.err")" "SAFE_API_KEY is not sent over plain http"
assert_eq "a claim naming the environment's URL gets the key" \
  "$(key_sent_to https://stub.invalid/tx-service/eth/ --service-url https://stub.invalid/tx-service/eth)" "sent"

bash "$NORMALIZE" --input "$TMP/old-safe.json" >"$TMP/old-canon.json" 2>/dev/null
stub_state 7 '[]'
propose "$TMP/old-canon.json" "$E2E_HASH" "$OWNER_PK" >/dev/null
assert_contains "a canonical file that cannot be derived is refused" "$(cat "$TMP/propose.err")" \
  "cannot derive the Safe tx hash of"
assert_eq "…before the service is asked anything" "$(cat "$STUB/log" 2>/dev/null)" ""

group "attest.sh --attest: only an attested transaction is sent"

sed 's/^safe_network.*/safe_network = "ethereum"/' "$TMP/e2e-unpinned.toml" >"$TMP/e2e-propose-unpinned.toml"
rm -f "$STUB/log"
gate_out=$(PATH="$STUB/bin:$PATH" STUB="$STUB" bash "$ROOT/attest.sh" \
  --config "$TMP/e2e-propose-unpinned.toml" --json --attest -- --private-key "$OWNER_PK" 2>"$TMP/gate.err")
assert_eq "an unattested claim is NOT ATTESTED under --attest" "$(jq -r .attested <<<"$gate_out")" "false"
assert_contains "…saying it did not sign" "$(cat "$TMP/gate.err")" "not signing: the offline checks did not attest"
assert_eq "…without contacting the service" "$(posts)" "0"
assert_eq "…and reports no proposal" "$(jq -r .proposal <<<"$gate_out")" "null"

# An attested claim reaches propose.sh with the canonical form and hash it
# checked. --attest requires the live check, and the stub serves no live data
# to safe_hashes.sh, so the run still ends NOT ATTESTED on the live check.
sed 's/^safe_network.*/safe_network = "ethereum"/' "$TMP/e2e.toml" >"$TMP/e2e-propose.toml"
stub_state 7 '[]'
sent_out=$(PATH="$STUB/bin:$PATH" STUB="$STUB" SAFE_TX_SERVICE_URL=https://stub.invalid/tx-service/eth \
  bash "$ROOT/attest.sh" --config "$TMP/e2e-propose.toml" --json --attest -- --private-key "$OWNER_PK" \
  2>"$TMP/sent.err")
assert_eq "an attested claim is proposed" "$(jq -c .proposal <<<"$sent_out")" \
  "{\"action\":\"proposed\",\"sender\":\"$OWNER\",\"url\":\"\"}"
assert_eq "…as the hash attest.sh derived" "$(jq -r .contractTransactionHash "$STUB/posted.json")" "$E2E_HASH"
assert_contains "…with an origin naming the producer commit" "$(jq -r .origin "$STUB/posted.json")" \
  "BuildBatch.s.sol:BuildBatch@${PRODUCER_COMMIT:0:12}"
assert_eq "…and the live check is then required" \
  "$(jq -r '.failures[]' <<<"$sent_out")" "Safe Transaction Service unreachable or no tx at nonce 7"

# A flat SafeTx carries its own Safe and nonce, so its claim can attest with
# safe_address and safe_nonce blank. The required live check would then skip,
# and nothing would prove the submission landed.
cat >"$TMP/e2e-propose-flat.toml" <<EOF
producer_repo   = "file://$PRODUCER"
producer_commit = "$PRODUCER_COMMIT"
producer_setup  = "mkdir -p out && cp '$FIX/safe-tx-single.json' out/flat.json"
producer_script = "script/BuildBatch.s.sol:BuildBatch"
output_path     = "out/flat.json"
unclaimed       = ["out/batch.json"]
expected_safe_tx_hash = "$(safe_tx_hash "$single_canon")"
safe_network = "ethereum"
safe_address = ""
safe_nonce   = ""
EOF
rm -f "$STUB/log"
flat_out=$(PATH="$STUB/bin:$PATH" STUB="$STUB" SAFE_TX_SERVICE_URL=https://stub.invalid/tx-service/eth \
  bash "$ROOT/attest.sh" --config "$TMP/e2e-propose-flat.toml" --json --attest -- --private-key "$OWNER_PK" \
  2>"$TMP/flat.err")
assert_eq "a claim without safe_address and safe_nonce is NOT ATTESTED under --attest" \
  "$(jq -r .attested <<<"$flat_out")" "false"
assert_eq "…failing only for the missing fields" "$(jq -r '.failures[]' <<<"$flat_out")" \
  "--attest needs safe_network, safe_address and safe_nonce"$'\n'"safe_network/address/nonce not fully set: live check required"
assert_eq "…without contacting the service" "$(cat "$STUB/log" 2>/dev/null)" ""

# The same gap without --attest: --require-live alone must fail, not skip.
sed '/^safe_network/d' "$TMP/e2e-propose-flat.toml" >"$TMP/e2e-flat.toml"
if bash "$ROOT/attest.sh" --config "$TMP/e2e-flat.toml" >/dev/null 2>&1; then
  pass "a flat claim without safe_network, safe_address and safe_nonce is ATTESTED"
else fail "a flat claim without safe_network, safe_address and safe_nonce is ATTESTED"; fi
flat_live_out=$(bash "$ROOT/attest.sh" --config "$TMP/e2e-flat.toml" --json --require-live 2>/dev/null)
assert_eq "…but NOT ATTESTED under --require-live" "$(jq -r .attested <<<"$flat_live_out")" "false"
assert_eq "…failing only for the skipped live check" "$(jq -r '.failures[]' <<<"$flat_live_out")" \
  "safe_network/address/nonce not fully set: live check required"

if bash "$ROOT/attest.sh" --config "$TMP/e2e.toml" --attest >/dev/null 2>"$TMP/gate.err"; then
  fail "--attest without wallet flags was accepted"
else pass "--attest without wallet flags is refused"; fi
assert_contains "…asking for them" "$(cat "$TMP/gate.err")" "after --, e.g. -- --ledger"

group "attest.sh: the live check reads one queued transaction"

# A stand-in for the curl that safe_hashes.sh calls: the Safe's version, and
# $LIVE/queue.<safe>.json, $LIVE/queue.nonce-<nonce>.json, or else
# $LIVE/queue.json, for its queue at a nonce.
# Each URL asked for is logged in $LIVE/log.
LIVE="$TMP/live"
mkdir -p "$LIVE/bin"
cat >"$LIVE/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "${@: -1}" >>"$LIVE/log"
case "${@: -1}" in
  */multisig-transactions/*)
    safe=$(grep -oiE '0x[0-9a-f]{40}' <<<"${@: -1}" | head -1)
    nonce=$(sed -nE 's/.*[?&]nonce=([0-9]+).*/\1/p' <<<"${@: -1}")
    for q in "queue.${safe,,}.json" "queue.nonce-$nonce.json" queue.json; do
      [[ ! -f "$LIVE/$q" ]] || { cat "$LIVE/$q"; break; }
    done ;;
  */api/v1/safes/*) echo '{"version":"1.3.0"}' ;;
  *) exit 22 ;;
esac
EOF
chmod +x "$LIVE/bin/curl"
live_tx() { # <canonical> [dataDecoded json] -> one queue entry
  # The service returns EIP-55 addresses, and safe_hashes.sh rejects anything else.
  local to token receiver
  to=$(cast to-check-sum-address "$(jq -r .to "$1")")
  token=$(cast to-check-sum-address "$(jq -r .gasToken "$1")")
  receiver=$(cast to-check-sum-address "$(jq -r .refundReceiver "$1")")
  jq -c --argjson d "${2:-null}" --arg to "$to" --arg token "$token" --arg receiver "$receiver" \
    '{to: $to, value, data, operation: (.operation | tonumber), safeTxGas, baseGas, gasPrice,
      gasToken: $token, refundReceiver: $receiver, nonce: (.nonce | tonumber), dataDecoded: $d}' "$1"
}
live_queue() { jq -s '{count: length, results: .}' >"$LIVE/${1:-queue.json}"; } # [file]
live_run() { # <attest.sh args...> -> verdict on stdout, report in $TMP/live.err
  PATH="$LIVE/bin:$PATH" LIVE="$LIVE" bash "$ROOT/attest.sh" --config "$TMP/e2e-propose.toml" --json "$@" \
    2>"$TMP/live.err"
}
# The same batch with its second transfer redirected: a different transaction.
jq '.data |= sub("000000000000000000000000000000000000dead"; "0000000000000000000000000000000000000bad")' \
  "$E2E_CANON" >"$TMP/live-other.json"

live_tx "$E2E_CANON" | live_queue
live_ok=$(live_run --require-live)
assert_eq "the attested transaction queued alone is ATTESTED" "$(jq -r .attested <<<"$live_ok")" "true"
assert_eq "…reporting the live hash" "$(jq -r .hashes.safe_tx_live <<<"$live_ok")" "$E2E_HASH"
assert_contains "…and calling it the submitted tx" "$(cat "$TMP/live.err")" \
  "ATTESTED  the submitted Safe tx is exactly the output of"
assert_eq "…asking Safe's public service" \
  "$(grep -vc '^https://api\.safe\.global/tx-service/eth/api/' "$LIVE/log")" "0"

# A claim or environment that names its own service is what gets asked. Only the
# environment's URL, or Safe's own for the network, is believed about the queue.
OWN=https://own.invalid/tx-service/eth
CLAIM_ONLY="matches, but only the claim names the service that reports it"
own_claim() { # <safe_tx_service_url>
  { cat "$TMP/e2e-propose.toml"; printf 'safe_tx_service_url = "%s"\n' "$1"; } >"$TMP/e2e-own-service.toml"
}
own_run() { live_run --config "$TMP/e2e-own-service.toml" "$@"; }
asked() { sed "s|^$OWN/api/.*|own|" "$LIVE/log" | sort -u; }
own_claim "$OWN/"

for how in environment "claim and the environment"; do
  rm -f "$LIVE/log"
  if [[ "$how" == environment ]]; then
    own_out=$(SAFE_TX_SERVICE_URL="$OWN" live_run --require-live)
  else
    own_out=$(SAFE_TX_SERVICE_URL="$OWN" own_run --require-live)
  fi
  assert_eq "a service named by the $how is ATTESTED once it has the tx queued" \
    "$(jq -r '[.attested, .hashes.safe_tx_live] | join(" ")' <<<"$own_out")" "true $E2E_HASH"
  assert_eq "…and is the only one the live check asks" "$(asked)" "own"
  assert_contains "…and is named in the report" "$(cat "$TMP/live.err")" "service  : $OWN"
done

rm -f "$LIVE/log"
own_out=$(own_run --require-live)
assert_eq "a service only the claim names cannot pass --require-live" \
  "$(jq -r '.failures[]' <<<"$own_out")" "queued Safe tx at nonce 7 $CLAIM_ONLY"
assert_eq "…reporting no live hash" "$(jq -r .hashes.safe_tx_live <<<"$own_out")" ""
assert_eq "…though it was asked" "$(asked)" "own"

own_out=$(own_run)
assert_eq "without --require-live its match is not counted" \
  "$(jq -r '[.attested, .hashes.safe_tx_live] | join(" ")' <<<"$own_out")" "true "
assert_contains "…and the verdict does not say queued" "$(cat "$TMP/live.err")" \
  "ATTESTED  the derived Safe tx is exactly the output of"
assert_contains "…saying the queue was not checked" "$(cat "$TMP/live.err")" "(queue not checked)"
printf '%s\n' "$own_out" >"$TMP/own-verdict.json"
assert_contains "…nor does the job summary" \
  "$(bash "$ROOT/lib/summary.sh" "$TMP/own-verdict.json" "$TMP/live.err")" "The queue was not checked."

own_claim https://api.safe.global/tx-service/eth/
assert_eq "a claim naming Safe's service for its network is believed" \
  "$(own_run --require-live | jq -r .hashes.safe_tx_live)" "$E2E_HASH"
own_claim https://api.safe.global/tx-service/sep
assert_eq "…but not one naming Safe's service for another chain" \
  "$(own_run --require-live | jq -r '.failures[]')" "queued Safe tx at nonce 7 $CLAIM_ONLY"

own_claim "$OWN"
{ live_tx "$E2E_CANON"; live_tx "$TMP/live-other.json"; } | live_queue
assert_eq "a competing transaction from a claim's service still fails" \
  "$(own_run | jq -r '.failures[]')" "several transactions are queued at nonce 7"
live_tx "$TMP/live-other.json" | live_queue
assert_eq "…and so does a different one" "$(own_run | jq -r '.failures[]')" \
  "queued Safe tx ($(safe_tx_hash "$TMP/live-other.json")) != attested ($E2E_HASH)"

{ live_tx "$E2E_CANON"; live_tx "$TMP/live-other.json"; } | live_queue
SECONDS=0
live_two=$(live_run)
assert_eq "a competing transaction at the nonce is NOT ATTESTED, even without --require-live" \
  "$(jq -r .attested <<<"$live_two")" "false"
assert_eq "…naming it" "$(jq -r '.failures[]' <<<"$live_two")" "several transactions are queued at nonce 7"
if (( SECONDS < 30 )); then pass "…without waiting on the tool's index prompt"
else fail "…without waiting on the tool's index prompt (took ${SECONDS}s)"; fi

# Service-provided text lands in the tool's output. A decoded method that forges
# the hash line, with escapes, must neither pass nor reach the terminal raw.
live_tx "$TMP/live-other.json" \
  "$(jq -cn --arg h "$E2E_HASH" '{method: ("x\u001b[2K\nSafe transaction hash: " + $h), parameters: []}')" \
  | live_queue
live_forged=$(live_run --require-live)
assert_eq "a forged hash line in decoded calldata is NOT ATTESTED" "$(jq -r .attested <<<"$live_forged")" "false"
assert_eq "…because two hash lines are not read as one" "$(jq -r '.failures[]' <<<"$live_forged")" \
  "Safe Transaction Service unreachable or no tx at nonce 7"
if grep -q $'\x1b' "$TMP/live.err"; then fail "…and its escape bytes reach the report"
else pass "…and its escape bytes do not reach the report"; fi

group "attest.sh --attest: a nested claim signs the child's approval"

# The child's owners sign the approveHash transaction, never the parent's, so
# that is what is submitted, to the child's queue, and what the live check needs.
{ cat "$TMP/e2e-propose.toml"
  printf 'child_safe    = "%s"\nchild_nonce   = "7"\nchild_network = "ethereum"\n' "$CHILD"
} >"$TMP/e2e-attest-nested.toml"
child_of() { # <parent hash> -> the approval's canonical form
  bash "$NESTED" --parent-safe "$SAFE" --parent-hash "$1" --child-safe "$CHILD" --child-nonce 7 \
    --chain-id 1 --safe-version "$(jq -r .safeVersion "$E2E_CANON")"
}
child_of "$E2E_HASH" >"$TMP/child-canon.json"
CHILD_HASH=$(safe_tx_hash "$TMP/child-canon.json")
CHILD_CS=$(cast to-check-sum-address "$CHILD")
# propose.sh asks curl for the status code and safe_hashes.sh does not, which is
# enough to send each to its own stub.
BOTH="$TMP/both"
mkdir -p "$BOTH/bin"
printf '%s\n' '#!/usr/bin/env bash' \
  'for a in "$@"; do [[ "$a" == -w ]] && exec "$STUB/bin/curl" "$@"; done' \
  'exec "$LIVE/bin/curl" "$@"' >"$BOTH/bin/curl"
chmod +x "$BOTH/bin/curl"
nested_attest() { # <config> [attest.sh args...] -> verdict on stdout, report in $TMP/na.err
  PATH="$BOTH/bin:$PATH" STUB="$STUB" LIVE="$LIVE" SAFE_TX_SERVICE_URL=https://stub.invalid/tx-service/eth \
    bash "$ROOT/attest.sh" --config "$1" --json "${@:2}" --attest -- --private-key "$OWNER_PK" 2>"$TMP/na.err"
}
live_queue "queue.${SAFE,,}.json" </dev/null
live_tx "$TMP/child-canon.json" | live_queue "queue.${CHILD,,}.json"

stub_state 7 '[]'
na_out=$(nested_attest "$TMP/e2e-attest-nested.toml")
assert_eq "a nested claim is ATTESTED under --attest once its approval is queued" \
  "$(jq -r .attested <<<"$na_out")" "true"
assert_eq "…proposing the approval" "$(jq -r .proposal.action <<<"$na_out")" "proposed"
assert_eq "…as the hash the child's owners sign" "$(jq -r .contractTransactionHash "$STUB/posted.json")" "$CHILD_HASH"
assert_contains "…to the child's queue" "$(grep '^POST' "$STUB/log")" "/v2/safes/$CHILD_CS/multisig-transactions/"
assert_contains "…skipping, not requiring, the parent's queue" "$(cat "$TMP/na.err")" \
  "no tx at nonce 7: skipping"

stub_state 7 "$(queued "$CHILD_HASH" "$OTHER")"
na_out=$(nested_attest "$TMP/e2e-attest-nested.toml")
assert_eq "an approval already queued is confirmed" "$(jq -r .proposal.action <<<"$na_out")" "confirmed"
assert_contains "…on the approval's hash" "$(grep '^POST' "$STUB/log")" \
  "/v1/multisig-transactions/$CHILD_HASH/confirmations/"

stub_state 7 '[]'
na_out=$(nested_attest "$TMP/e2e-attest-nested.toml" --require-live)
assert_eq "--require-live still requires the parent's queue" "$(jq -r '.failures[]' <<<"$na_out")" \
  "Safe Transaction Service unreachable or no tx at nonce 7"

{ cat "$TMP/e2e-attest-nested.toml"; printf 'safe_tx_service_url = "%s"\n' "$OWN"; } >"$TMP/e2e-nested-own.toml"
live_tx "$E2E_CANON" | live_queue "queue.${SAFE,,}.json"
assert_eq "a claim-only service cannot pass the child's live check either" \
  "$(live_run --config "$TMP/e2e-nested-own.toml" --require-live | jq -r '.failures[]')" \
  "queued Safe tx at nonce 7 $CLAIM_ONLY"$'\n'"queued Safe tx on the child at nonce 7 $CLAIM_ONLY"
live_queue "queue.${SAFE,,}.json" </dev/null

child_of "$OTHER_HASH" >"$TMP/child-other.json"
live_tx "$TMP/child-other.json" | live_queue "queue.${CHILD,,}.json"
stub_state 7 '[]'
na_out=$(nested_attest "$TMP/e2e-attest-nested.toml")
assert_eq "another approval queued on the child is NOT ATTESTED" "$(jq -r '.failures[]' <<<"$na_out")" \
  "queued Safe tx on the child ($(safe_tx_hash "$TMP/child-other.json")) != attested ($CHILD_HASH)"

sed 's/^child_network = "ethereum"/child_network = ""/' "$TMP/e2e-attest-nested.toml" \
  >"$TMP/e2e-attest-nested-nonet.toml"
stub_state 7 '[]'
na_out=$(nested_attest "$TMP/e2e-attest-nested-nonet.toml")
assert_eq "a nested claim without child_network is refused" "$(jq -r '.failures[]' <<<"$na_out")" \
  "--attest needs child_network for a nested claim"
assert_eq "…without contacting the service" "$(cat "$STUB/log" 2>/dev/null)" ""
rm -f "$LIVE"/queue.0x*.json

group "attest.sh: several claims from one producer"

# Two local chains stand in for a producer that forks each chain it builds for.
anvil_up() { # <port> <chain id>
  anvil --port "$1" --chain-id "$2" >/dev/null 2>&1 &
  ANVILS+=" $!"
  for _ in $(seq 100); do
    cast chain-id --rpc-url "http://127.0.0.1:$1" >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  return 1
}
PORT_A=$((20000 + RANDOM % 20000))
PORT_B=$((PORT_A + 1))
PORT_C=$((PORT_A + 2))
anvil_up "$PORT_A" 10 && anvil_up "$PORT_B" 8453 && anvil_up "$PORT_C" 1 \
  || fail "anvil did not start: the multi-chain tests need it"
export RPC_A="http://127.0.0.1:$PORT_A" RPC_B="http://127.0.0.1:$PORT_B" RPC_C="http://127.0.0.1:$PORT_C"

# Multi forks both chains in one run, the way FraxFinance's V110 upgrade does;
# PerChain builds for whichever chain --rpc-url names; Twin writes two outputs
# for one chain. DEPLOY=true makes Multi simulate a deploy from an EOA first.
# Deploy builds a Safe tx that calls the contract it deploys from --sender,
# through forge's CREATE2 factory when CREATE2=true.
MULTI="$TMP/multi-producer"
mkdir -p "$MULTI/script"
cp "$PRODUCER/foundry.toml" "$MULTI/"
cat >>"$MULTI/foundry.toml" <<'EOF'

[profile.producer]
out = "profile-build"
cache_path = "profile-cache"
test = "producer-tests"

# forge's default out directory, which the outputs are written into too.
[profile.stock]
out = "out"
fs_permissions = [{ access = "read-write", path = "./out" }, { access = "read-write", path = "./broadcast" }]
EOF
cat >"$MULTI/script/Multi.s.sol" <<'EOF'
// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface Vm {
    function createSelectFork(string calldata url) external returns (uint256);
    function startBroadcast(uint256 pk) external;
    function startBroadcast() external;
    function stopBroadcast() external;
    function envString(string calldata name) external view returns (string memory);
    function envOr(string calldata name, bool defaultValue) external view returns (bool);
    function envOr(string calldata name, string calldata defaultValue) external view returns (string memory);
    function toString(uint256 value) external pure returns (string memory);
    function toString(address value) external pure returns (string memory);
    function projectRoot() external view returns (string memory);
    function writeFile(string calldata path, string calldata data) external;
    function chainId(uint256 id) external;
    function createDir(string calldata path, bool recursive) external;
}

contract Impl {}

abstract contract Base {
    Vm internal constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function write(string memory name) internal {
        string memory id = vm.toString(block.chainid);
        vm.writeFile(
            string.concat(vm.projectRoot(), "/out/", name, ".json"),
            string.concat('{"version":"1.0","chainId":', id,
                ',"transactions":[{"to":"0x000000000000000000000000000000000000dEaD","value":"', id,
                '","data":"0x","operation":"0"}]}\n')
        );
    }
}

contract Multi is Base {
    function run() external {
        string[2] memory rpcs = [vm.envString("RPC_A"), vm.envString("RPC_B")];
        for (uint256 i; i < 2; i++) {
            vm.createSelectFork(rpcs[i]);
            if (vm.envOr("DEPLOY", false)) {
                vm.startBroadcast(0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80);
                new Impl();
                vm.stopBroadcast();
            }
            write(string.concat("tx-", vm.toString(block.chainid)));
        }
    }
}

contract PerChain is Base {
    function run() external {
        if (vm.envOr("DEPLOY", false)) {
            vm.startBroadcast(0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80);
            new Impl();
            vm.stopBroadcast();
        }
        write(string.concat("tx-", vm.toString(block.chainid)));
    }
}

contract Twin is Base {
    function run() external { write("a"); write("b"); }
}

contract Stray is Base {
    function run() external {
        write(string.concat("tx-", vm.toString(block.chainid)));
        if (vm.envOr("STRAY", false)) write("stray");
        string memory lock = vm.envOr("LOCK", string("unset"));
        if (keccak256(bytes(lock)) != keccak256("unset")) {
            string memory dir = string.concat(vm.projectRoot(), "/broadcast/Multi.s.sol/10/dry-run");
            vm.createDir(dir, true);
            vm.writeFile(string.concat(dir, "/run-latest.recovery.lock"), lock);
        }
    }
}

// Writes chain 10's transaction without an RPC.
contract Offline is Base {
    function run() external {
        if (vm.envOr("DEPLOY", false)) {
            vm.startBroadcast();
            new Impl();
            vm.stopBroadcast();
        }
        vm.chainId(10);
        write("tx-10");
    }
}

contract Environment is Base {
    function run() external {
        string memory literal = vm.envOr("RUN_LITERAL", string(""));
        if (block.chainid == 10) {
            require(keccak256(bytes(literal)) == keccak256("$HOME; echo forbidden"));
            require(bytes(vm.envOr("EMPTY", string("fallback"))).length == 0);
            require(keccak256(bytes(vm.envString("FOUNDRY_PROFILE"))) == keccak256("producer"));
        } else {
            require(bytes(literal).length == 0);
            require(keccak256(bytes(vm.envOr("FOUNDRY_PROFILE", string("default")))) != keccak256("producer"));
        }
        require(bytes(vm.envOr("SAFE_API_KEY", string(""))).length == 0);
        write(string.concat("tx-", vm.toString(block.chainid)));
    }
}

contract Deploy is Base {
    function run() external {
        vm.startBroadcast();
        address impl = vm.envOr("CREATE2", false) ? address(new Impl{salt: 0}()) : address(new Impl());
        vm.stopBroadcast();
        vm.writeFile(
            string.concat(vm.projectRoot(), "/out/deploy-", vm.toString(block.chainid), ".json"),
            string.concat('{"version":"1.0","chainId":', vm.toString(block.chainid),
                ',"transactions":[{"to":"', vm.toString(impl), '","value":"0","data":"0x","operation":"0"}]}\n')
        );
    }
}
EOF
printf 'out/\nforge-out/\ncache/\nbroadcast/\n' >"$MULTI/.gitignore"
(
  cd "$MULTI"
  git init --quiet
  git -c user.email=t@t -c user.name=t add -A
  git -c user.email=t@t -c user.name=t commit --quiet -m "multi-chain producer"
) >/dev/null 2>&1
MULTI_COMMIT=$(git -C "$MULTI" rev-parse HEAD)
(cd "$MULTI" && mkdir -p out && forge script script/Multi.s.sol:Multi >/dev/null 2>&1)

pin() { # <output> <nonce> [safe] [normalizer args...] -> "<canonical sha256> <safeTxHash>"
  bash "$NORMALIZE" --input "$1" --safe "${3:-$SAFE}" --nonce "$2" "${@:4}" >"$TMP/pin.json" 2>/dev/null
  printf '%s %s' "$(canonical_sha <"$TMP/pin.json")" "$(safe_tx_hash "$TMP/pin.json")"
}
pinned_claim() { # <output> <safe> <nonce> [normalizer args...]
  local output="$1" safe="$2" nonce="$3" digest hash
  read -r digest hash <<<"$(pin "$MULTI/$output" "$nonce" "$safe" "${@:4}")"
  run_claim "$output"
  printf 'safe_address = "%s"\nsafe_nonce = "%s"\nlive = false\n' "$safe" "$nonce"
  printf 'expected_canonical_sha256 = "%s"\nexpected_safe_tx_hash = "%s"\n' "$digest" "$hash"
}
read -r SHA10 HASH10 <<<"$(pin "$MULTI/out/tx-10.json" 3)"
read -r SHA8453 HASH8453 <<<"$(pin "$MULTI/out/tx-8453.json" 5)"
SAFE_CS=$(cast to-check-sum-address "$SAFE")

multi_head() { # <script contract> [run keys...]
  printf 'producer_repo   = "file://%s"\nproducer_commit = "%s"\n' "$MULTI" "$MULTI_COMMIT"
  run_header "script/Multi.s.sol:$1" "${@:2}"
}
claim10() { # [extra keys...]
  printf '\n[[run.claim]]\noutput_path = "out/tx-10.json"\nsafe_network = "optimism"\nsafe_address = "%s"\nsafe_nonce = "3"\nexpected_canonical_sha256 = "%s"\nexpected_safe_tx_hash = "%s"\n' \
    "$SAFE" "$SHA10" "$HASH10"
  printf '%s\n' "$@"
}
claim8453() { # [extra keys...]
  printf '\n[[run.claim]]\noutput_path = "out/tx-8453.json"\nsafe_network = "base"\nsafe_address = "%s"\nsafe_nonce = "5"\nexpected_canonical_sha256 = "%s"\nexpected_safe_tx_hash = "%s"\n' \
    "$SAFE" "$SHA8453" "$HASH8453"
  printf '%s\n' "$@"
}

{ multi_head Multi
  printf '[run.defaults]\ninput_format = "tx-builder"\nsafe_version = "1.3.0"\n'
  claim10 'live = false'; claim8453 'live = false'
} >"$TMP/multi.toml"
multi_out=$(bash "$ROOT/attest.sh" --config "$TMP/multi.toml" --json 2>"$TMP/multi.err")
assert_eq "one run that writes two chains' outputs is ATTESTED" "$(jq -r .attested <<<"$multi_out")" "true"
assert_eq "…with a verdict per claim" "$(jq -r '[.claims[] | .attested] | join(",")' <<<"$multi_out")" "true,true"
assert_eq "…and the files the run wrote" "$(jq -r '.runs[0].written | join(",")' <<<"$multi_out")" \
  "out/tx-10.json,out/tx-8453.json"
assert_eq "…linking each to its Safe{Wallet} page" "$(jq -r '.claims[0].url' <<<"$multi_out")" \
  "https://app.safe.global/transactions/tx?safe=oeth:$SAFE_CS&id=multisig_${SAFE_CS}_$HASH10"
assert_eq "…with the chain's own prefix" "$(jq -r '.claims[1].url' <<<"$multi_out" | sed -E 's/.*safe=([a-z0-9]+):.*/\1/')" "base"

# The verdict says which transactions were never compared with a queue.
MULTI_VERDICT="ATTESTED  all 2 Safe txs are exactly the outputs of file://$MULTI@${MULTI_COMMIT:0:12}"
claim_line() { grep -E "^    $1 " "$TMP/multi.err" | tail -1; } # <output_path> -> its line under the verdict
multi_summary() { # -> the job summary, without the report it embeds
  printf '%s' "$multi_out" >"$TMP/multi-verdict.json"
  bash "$ROOT/lib/summary.sh" "$TMP/multi-verdict.json" "$TMP/multi.err" | sed '/^<details>/,$d'
}
assert_eq "…and saying no queue was checked" "$(grep -F ' ATTESTED ' "$TMP/multi.err")" " $MULTI_VERDICT (queue not checked)"
assert_contains "…also in the summary" "$(multi_summary)" "pinned script. The queue was not checked."

for output in 10:3 8453:5; do
  pin "$MULTI/out/tx-${output%:*}.json" "${output#*:}" >/dev/null
  live_tx "$TMP/pin.json" | live_queue "queue.nonce-${output#*:}.json"
done
multi_live() { # <claim8453 keys...> -> verdict in $multi_out, report in $TMP/multi.err
  { multi_head Multi
    printf '[run.defaults]\ninput_format = "tx-builder"\nsafe_version = "1.3.0"\n'
    claim10; claim8453 "$@"
  } >"$TMP/multi-live.toml"
  multi_out=$(PATH="$LIVE/bin:$PATH" LIVE="$LIVE" \
    bash "$ROOT/attest.sh" --config "$TMP/multi-live.toml" --json --require-live 2>"$TMP/multi.err")
}
multi_live 'live = false'
assert_eq "one claim checked against its queue and one not is ATTESTED" \
  "$(jq -r '[.attested, .claims[].hashes.safe_tx_live] | join(" ")' <<<"$multi_out")" "true $HASH10 "
assert_eq "…saying how many were not checked" "$(grep -F ' ATTESTED ' "$TMP/multi.err")" \
  " $MULTI_VERDICT (queue not checked for 1 of 2)"
assert_contains "…and which" "$(claim_line out/tx-8453.json)" "$HASH8453 (queue not checked)"
assert_eq "…leaving the other unmarked" "$(claim_line out/tx-10.json | awk '{$1=$1} 1')" "out/tx-10.json $HASH10"
assert_contains "…also in the summary" "$(multi_summary)" "The queue was not checked for 1 of 2."
assert_contains "…marking its row" "$(multi_summary | grep -F '| `out/tx-8453.json` |')" "| ✅ queue not checked |"

multi_live
assert_eq "claims all checked against their queues are ATTESTED" \
  "$(jq -r '[.attested, .claims[].hashes.safe_tx_live] | join(" ")' <<<"$multi_out")" "true $HASH10 $HASH8453"
assert_eq "…with no queue caveat" "$(grep -F ' ATTESTED ' "$TMP/multi.err")" " $MULTI_VERDICT"
if grep -qF 'queue' <<<"$(multi_summary)"; then fail "…nor one in the summary"
else pass "…nor one in the summary"; fi
rm -f "$LIVE"/queue.nonce-*.json

# An output nobody claims is a transaction that could be produced and then left
# out of review, so it fails the run unless it is set aside by name.
{ multi_head Multi; claim10 'live = false'; } >"$TMP/multi-one.toml"
one_out=$(bash "$ROOT/attest.sh" --config "$TMP/multi-one.toml" --json 2>/dev/null)
assert_eq "an output no claim covers is NOT ATTESTED" "$(jq -r .attested <<<"$one_out")" "false"
assert_contains "…naming the file" "$(jq -r '.failures[]' <<<"$one_out")" \
  "wrote files no claim covers (claim them or list them in unclaimed): out/tx-8453.json"
{ multi_head Multi 'unclaimed = ["out/tx-8453.json"]'; claim10 'live = false'; } >"$TMP/multi-unclaimed.toml"
if bash "$ROOT/attest.sh" --config "$TMP/multi-unclaimed.toml" >/dev/null 2>&1; then
  pass "…and is ATTESTED once listed in unclaimed"
else fail "…and is ATTESTED once listed in unclaimed"; fi

# A simulated deploy lands at an address set by the deployer's live nonce, so
# calldata built on it cannot be re-derived later.
deploy_out=$(DEPLOY=true bash "$ROOT/attest.sh" --config "$TMP/multi.toml" --json 2>/dev/null)
assert_eq "a run that simulates EOA deploys is NOT ATTESTED" "$(jq -r .attested <<<"$deploy_out")" "false"
assert_contains "…counting them" "$(jq -r '.failures[]' <<<"$deploy_out")" "simulates 2 transaction(s) from an EOA"

# Without an RPC forge records no transaction for a broadcast.
{ multi_head Offline; claim10 'live = false'; } >"$TMP/offline.toml"
assert_eq "a run without rpc_env and no broadcast is ATTESTED" \
  "$(bash "$ROOT/attest.sh" --config "$TMP/offline.toml" --json 2>/dev/null | jq -r .attested)" "true"
offline_out=$(DEPLOY=true bash "$ROOT/attest.sh" --config "$TMP/offline.toml" --json 2>/dev/null)
assert_eq "…but not with a deploy under vm.startBroadcast" "$(jq -r '.failures[]' <<<"$offline_out")" \
  "the script broadcasts from an EOA without rpc_env, so there is no record to check: set rpc_env, fork_block and senders, or remove the broadcast"

# A producer on forge's default out directory writes beside the build artifacts,
# which must neither hide an output nor count as one.
{ multi_head Stray 'rpc_env = "RPC_A"'; printf '[run.env]\nFOUNDRY_PROFILE = "stock"\n'
  claim10 'live = false'
} >"$TMP/stray.toml"
stock_out=$(bash "$ROOT/attest.sh" --config "$TMP/stray.toml" --json 2>/dev/null)
assert_eq "forge's own files under out/ are not outputs" \
  "$(jq -r '.attested, (.runs[0].written | join(","))' <<<"$stock_out" | paste -sd' ')" "true out/tx-10.json"
stray_out=$(STRAY=true bash "$ROOT/attest.sh" --config "$TMP/stray.toml" --json 2>/dev/null)
assert_eq "an unclaimed file the script writes under out/ is NOT ATTESTED" "$(jq -r '.failures[]' <<<"$stray_out")" \
  "the script wrote files no claim covers (claim them or list them in unclaimed): out/stray.json"
assert_eq "an empty record lock is forge's own file" \
  "$(LOCK= bash "$ROOT/attest.sh" --config "$TMP/stray.toml" --json 2>/dev/null | jq -r '.attested, .failures[]')" "true"
lock_out=$(LOCK=data bash "$ROOT/attest.sh" --config "$TMP/stray.toml" --json 2>/dev/null)
assert_eq "…but one with anything in it is an output" "$(jq -r '.failures[]' <<<"$lock_out")" \
  "the script wrote files no claim covers (claim them or list them in unclaimed): broadcast/Multi.s.sol/10/dry-run/run-latest.recovery.lock"

# One run per chain, each given its RPC: a claim belongs to the run that wrote it.
{ multi_head PerChain 'rpc_env = "RPC_A"'; claim10 'live = false'
  run_header script/Multi.s.sol:PerChain 'rpc_env = "RPC_B"'; claim8453 'live = false'
} >"$TMP/per-chain.toml"
per_out=$(bash "$ROOT/attest.sh" --config "$TMP/per-chain.toml" --json 2>/dev/null)
assert_eq "one run per chain is ATTESTED" "$(jq -r .attested <<<"$per_out")" "true"
assert_eq "…recording each run's chain" "$(jq -r '[.runs[].chain_id] | join(",")' <<<"$per_out")" "10,8453"
sed 's/^rpc_env = "RPC_A"/&\nfork_block = "0"/' "$TMP/per-chain.toml" >"$TMP/per-chain-pinned.toml"
assert_eq "a run with fork_block forks there and records it" \
  "$(bash "$ROOT/attest.sh" --config "$TMP/per-chain-pinned.toml" --json 2>/dev/null | jq -r '.attested, .runs[0].block, .runs[0].fork_block' | paste -sd' ')" \
  "true 0 0"
per_deploy=$(DEPLOY=true bash "$ROOT/attest.sh" --config "$TMP/per-chain.toml" --json 2>/dev/null)
assert_eq "a deploy under a run's own RPC is refused per run" \
  "$(jq -r '[.failures[] | select(test("simulates 1 transaction\\(s\\) from an EOA"))] | length' <<<"$per_deploy")" "2"
sed 's/^rpc_env = "RPC_A"/rpc_env = "RPC_B"/' "$TMP/per-chain.toml" >"$TMP/per-chain-swapped.toml"
swap_out=$(bash "$ROOT/attest.sh" --config "$TMP/per-chain-swapped.toml" --json 2>/dev/null)
assert_contains "a claim another run wrote is NOT ATTESTED" "$(jq -r '.failures[]' <<<"$swap_out")" \
  "[out/tx-10.json] script did not produce expected output: out/tx-10.json"
sed 's/^rpc_env = "RPC_A"/rpc_env = "FORGE_ATTEST_TEST_UNSET"/' "$TMP/per-chain.toml" >"$TMP/per-chain-unset.toml"
assert_contains "an rpc_env that is not set is refused" \
  "$(bash "$ROOT/attest.sh" --config "$TMP/per-chain-unset.toml" 2>&1)" "FORGE_ATTEST_TEST_UNSET, which is not set"

{ multi_head Environment 'rpc_env = "SCOPED_RPC"'
  printf '[run.env]\nFOUNDRY_PROFILE = "producer"\nRUN_LITERAL = "$HOME; echo forbidden"\nEMPTY = ""\nSCOPED_RPC = "%s"\n' "$RPC_A"
  claim10 'live = false'
  run_header script/Multi.s.sol:Environment 'rpc_env = "RPC_B"'
  claim8453 'live = false'
} >"$TMP/scoped-env.toml"
env_out=$(SAFE_API_KEY=test-key bash "$ROOT/attest.sh" --config "$TMP/scoped-env.toml" --json 2>"$TMP/scoped-env.err")
assert_eq "run.env is literal, scoped per run and isolated from the Solidity verifier" \
  "$(jq -r .attested <<<"$env_out")" "true"
assert_eq "…recording the producer inputs in the verdict" \
  "$(jq -r '.runs[0].env.RUN_LITERAL' <<<"$env_out")" '$HOME; echo forbidden'
assert_eq "…without carrying them to the next run" "$(jq -c '.runs[1].env' <<<"$env_out")" '{}'
assert_eq "a producer profile's build directories are excluded from claimed outputs" \
  "$(jq -r '.runs[0].written | join(",")' <<<"$env_out")" 'out/tx-10.json'

group "attest.sh: a deploy from pinned senders"

# Anvil's first account deploys, as a Ledger would: the run only names it.
DEPLOYER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
DEPLOYER_KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
cast send --private-key "$DEPLOYER_KEY" --rpc-url "$RPC_A" 0x000000000000000000000000000000000000dEaD >/dev/null
BLOCK_A=$(cast block-number --rpc-url "$RPC_A")
deploy_pin() { # <rpc> <block> -> "<canonical sha256> <safeTxHash> <deployed address>"
  (cd "$MULTI" && forge script script/Multi.s.sol:Deploy --rpc-url "$1" --fork-block-number "$2" \
    --sender "$DEPLOYER" >/dev/null 2>&1)
  local f
  f=$(ls "$MULTI"/out/deploy-*.json | head -1)
  printf '%s %s' "$(pin "$f" 7)" "$(jq -r '.transactions[0].to' "$f")"
  rm -f "$MULTI"/out/deploy-*.json
}
read -r SHA_D HASH_D IMPL_D <<<"$(deploy_pin "$RPC_A" "$BLOCK_A")"
assert_eq "the simulated deploy uses the sender's nonce at the pinned block" "${IMPL_D,,}" \
  "$(cast compute-address "$DEPLOYER" --nonce 1 | awk '{print tolower($NF)}')"
deploy_toml() { # <rpc_env> <block> <chain id> <sender> [run keys...]
  printf 'producer_repo   = "file://%s"\nproducer_commit = "%s"\n\n[[run]]\nscript = "script/Multi.s.sol:Deploy"\n' \
    "$MULTI" "$MULTI_COMMIT"
  printf 'rpc_env = "%s"\nfork_block = "%s"\nsenders = ["%s"]\n' "$1" "$2" "$4"
  printf '%s\n' "${@:5}"
  printf '\n[[run.claim]]\noutput_path = "out/deploy-%s.json"\nsafe_address = "%s"\nsafe_nonce = "7"\nlive = false\n' "$3" "$SAFE"
  printf 'expected_canonical_sha256 = "%s"\nexpected_safe_tx_hash = "%s"\n' "$SHA_D" "$HASH_D"
}
deploy_toml SCOPED_RPC "$BLOCK_A" 10 "$DEPLOYER" \
  '[run.env]' "SCOPED_RPC = \"$RPC_A\"" >"$TMP/deploy.toml"

pending_out=$(bash "$ROOT/attest.sh" --config "$TMP/deploy.toml" --json 2>"$TMP/pending.err")
assert_eq "a deploy from a pinned sender is ATTESTED before it lands" "$(jq -r '.attested, .failures[]' <<<"$pending_out")" "true"
assert_eq "…recording it as pending" \
  "$(jq -r '.runs[0].sender_transactions | map("\(.from) \(.nonce) \(.state)") | join(",")' <<<"$pending_out")" \
  "${DEPLOYER,,} 1 pending"
assert_contains "…with a warning" "$(cat "$TMP/pending.err")" "nonce 1 from ${DEPLOYER,,} has not landed"
pending_req=$(bash "$ROOT/attest.sh" --config "$TMP/deploy.toml" --json --require-live 2>/dev/null)
assert_contains "…and NOT ATTESTED when the live checks are required" "$(jq -r '.failures[]' <<<"$pending_req")" \
  "nonce 1 from ${DEPLOYER,,} has not landed"

sed -e '/^fork_block/d' -e '/^senders/d' "$TMP/deploy.toml" >"$TMP/deploy-unpinned.toml"
assert_contains "the same deploy unpinned is NOT ATTESTED" \
  "$(bash "$ROOT/attest.sh" --config "$TMP/deploy-unpinned.toml" --json 2>/dev/null | jq -r '.failures[]')" \
  "simulates 1 transaction(s) from an EOA: Safe calldata may depend on them; pin fork_block and senders"
{ multi_head PerChain 'rpc_env = "RPC_A"' "fork_block = \"$BLOCK_A\"" \
    'senders = ["0x000000000000000000000000000000000000dEaD"]'; claim10 'live = false'; } >"$TMP/other-sender.toml"
assert_contains "a transaction from a sender not pinned is NOT ATTESTED" \
  "$(DEPLOY=true bash "$ROOT/attest.sh" --config "$TMP/other-sender.toml" --json 2>/dev/null | jq -r '.failures[]')" \
  "simulates a transaction from ${DEPLOYER,,}, which is not in senders"

# The deploy lands later, after other blocks, from the same script: the claim
# still re-derives at the pinned block and now finds it on chain.
cast send --private-key "$OTHER_PK" --rpc-url "$RPC_A" 0x000000000000000000000000000000000000dEaD >/dev/null
(cd "$MULTI" && forge script script/Multi.s.sol:Deploy --rpc-url "$RPC_A" --private-key "$DEPLOYER_KEY" \
  --broadcast >/dev/null 2>&1 && rm -f out/deploy-*.json)
cast send --private-key "$DEPLOYER_KEY" --rpc-url "$RPC_A" 0x000000000000000000000000000000000000dEaD >/dev/null
landed_out=$(bash "$ROOT/attest.sh" --config "$TMP/deploy.toml" --json --require-live 2>/dev/null)
assert_eq "once the deploy lands as simulated it is ATTESTED under --require-live" \
  "$(jq -r '.attested, .failures[]' <<<"$landed_out")" "true"
assert_eq "…recording where it landed" \
  "$(jq -r '.runs[0].sender_transactions[0] | "\(.state) \(.contract)"' <<<"$landed_out")" "landed ${IMPL_D,,}"

# create2_land <rpc> <rpc_env> <chain id>: pin a salted deploy, broadcast it,
# and attest it under --require-live. Sets IMPL_D and CREATE2_OUT.
create2_land() {
  local block
  block=$(cast block-number --rpc-url "$1")
  read -r SHA_D HASH_D IMPL_D <<<"$(CREATE2=true deploy_pin "$1" "$block")"
  deploy_toml "$2" "$block" "$3" "$DEPLOYER" >"$TMP/deploy-create2-$3.toml"
  (cd "$MULTI" && CREATE2=true forge script script/Multi.s.sol:Deploy --rpc-url "$1" \
    --private-key "$DEPLOYER_KEY" --broadcast >/dev/null 2>&1 && rm -f out/deploy-*.json)
  CREATE2_OUT=$(CREATE2=true bash "$ROOT/attest.sh" --config "$TMP/deploy-create2-$3.toml" --json \
    --require-live 2>/dev/null)
}

# Through the CREATE2 factory the contract is created by a call, so it is found
# by its code first appearing in the block the call landed in.
create2_land "$RPC_C" RPC_C 1
assert_eq "a CREATE2 deploy that landed as simulated is ATTESTED under --require-live" \
  "$(jq -r '.attested, .failures[]' <<<"$CREATE2_OUT")" "true"
assert_eq "…found by the code it created" \
  "$(jq -r '.runs[0].sender_transactions[0] | "\(.state) \(.contract) \(.created | map(ascii_downcase) | join(","))"' <<<"$CREATE2_OUT")" \
  "landed null ${IMPL_D,,}"

# forge 1.8.1 and 1.8.7 on chain id 10 run a salted `new` as a CREATE2 from the sender
# but broadcasts a plain CREATE, so the Safe tx would call an empty address.
# Whatever forge does, that must never attest.
create2_land "$RPC_A" RPC_A 10
op_verdict="$(jq -r .attested <<<"$CREATE2_OUT") $([[ "$(cast code "$IMPL_D" --rpc-url "$RPC_A")" == 0x ]] && echo empty || echo code)"
assert_ne "a Safe tx calling an address the deploy left empty is never ATTESTED" "$op_verdict" "true empty"
if [[ "$op_verdict" == "false empty" ]]; then
  assert_contains "…naming the address the record does not predict" "$(jq -r '.failures[]' <<<"$CREATE2_OUT")" \
    "created ${IMPL_D,,} in the script, which forge's record does not predict"
fi

# On the other chain the deployer spends the pinned nonce on something else
# first, so the address the Safe tx calls never gets the contract.
BLOCK_B=$(cast block-number --rpc-url "$RPC_B")
read -r SHA_D HASH_D _ <<<"$(deploy_pin "$RPC_B" "$BLOCK_B")"
deploy_toml RPC_B "$BLOCK_B" 8453 "$DEPLOYER" >"$TMP/deploy-b.toml"
cast send --private-key "$DEPLOYER_KEY" --rpc-url "$RPC_B" 0x000000000000000000000000000000000000dEaD >/dev/null
stray_out=$(bash "$ROOT/attest.sh" --config "$TMP/deploy-b.toml" --json 2>/dev/null)
assert_eq "a sender that spent the pinned nonce on another tx is NOT ATTESTED" "$(jq -r .attested <<<"$stray_out")" "false"
assert_contains "…even without --require-live" "$(jq -r '.failures[]' <<<"$stray_out")" \
  "nonce 0 from ${DEPLOYER,,} does not match the simulation: the transaction at this nonce has a different to, input"

# Only one transaction executes at a Safe's nonce.
{ multi_head Twin
  printf '\n[[run.claim]]\noutput_path = "out/%s.json"\nsafe_address = "%s"\nsafe_nonce = "9"\n' a "$SAFE" b "$SAFE"
} >"$TMP/twin.toml"
twin_out=$(bash "$ROOT/attest.sh" --config "$TMP/twin.toml" --json 2>/dev/null)
assert_eq "two claims for one Safe, chain and nonce are both NOT ATTESTED" \
  "$(jq -r '[.claims[].failures[] | select(. == "another claim is for the same Safe, chain and nonce")] | length' <<<"$twin_out")" "2"

(cd "$MULTI" && forge script script/Multi.s.sol:Twin >/dev/null 2>&1)
{ multi_head Twin
  printf '[run.defaults]\ninput_format = "tx-builder"\nbatch_mode = "multisend"\nsafe_version = "1.3.0"\nmultisend_address = "0xA238CBeb142c10Ef7Ad8442C6D1f9E89e07e7761"\n'
  pinned_claim out/a.json "$SAFE" 9 --batch-mode multisend --safe-version 1.3.0 \
    --multisend 0xA238CBeb142c10Ef7Ad8442C6D1f9E89e07e7761
  pinned_claim out/b.json "$CHILD" 9 --batch-mode single --safe-version 1.4.1
  printf 'batch_mode = "single"\nsafe_version = "1.4.1"\nmultisend_address = ""\n'
} >"$TMP/twin-defaults.toml"
defaults_out=$(bash "$ROOT/attest.sh" --config "$TMP/twin-defaults.toml" --json 2>"$TMP/twin-defaults.err")
assert_eq "one run with shared defaults can attest two different Safes at the same nonce" \
  "$(jq -r .attested <<<"$defaults_out")" true
assert_eq "each Safe keeps its explicit identity and version in the verdict" \
  "$(jq -r '[.claims[].safe | "\(.address | ascii_downcase):\(.nonce):\(.version)"] | join(",")' <<<"$defaults_out")" \
  "${SAFE,,}:9:1.3.0,${CHILD,,}:9:1.4.1"

# A nested claim's approval also takes a nonce, on the child.
{ multi_head Twin
  printf '\n[[run.claim]]\noutput_path = "out/a.json"\nsafe_address = "%s"\nsafe_nonce = "9"\n' "$SAFE"
  printf '\n[[run.claim]]\noutput_path = "out/b.json"\nsafe_address = "%s"\nsafe_nonce = "4"\n' "$CHILD"
  printf 'child_safe = "%s"\nchild_nonce = "9"\n' "$SAFE"
} >"$TMP/twin-child.toml"
twin_child_out=$(bash "$ROOT/attest.sh" --config "$TMP/twin-child.toml" --json 2>/dev/null)
assert_eq "a child approval at another claim's Safe and nonce is NOT ATTESTED" \
  "$(jq -r '[.claims[].failures[] | select(. == "another claim is for the same Safe, chain and nonce")] | length' <<<"$twin_child_out")" "2"

group "attest.sh --attest: several claims"

# Each chain's service comes from the table.
propose_multi() { # <config> -> verdict on stdout, report in $TMP/pm.err
  PATH="$STUB/bin:$PATH" STUB="$STUB" bash "$ROOT/attest.sh" --config "$1" --json --attest \
    -- --private-key "$OWNER_PK" 2>"$TMP/pm.err"
}
{ multi_head Multi
  claim10 'safe_ui_prefix = "oeth"'
  claim8453
} >"$TMP/pm.toml"
stub_state 0 '[]'
pm_out=$(propose_multi "$TMP/pm.toml")
assert_eq "every attested claim is proposed" "$(jq -r '[.claims[].proposal.action] | join(",")' <<<"$pm_out")" \
  "proposed,proposed"
assert_eq "…one submission each" "$(posts)" "2"
assert_eq "…to each claim's own service" \
  "$(grep '^POST' "$STUB/log" | sed -E 's|.*tx-service/([a-z]+)/.*|\1|' | paste -sd,)" "oeth,base"
assert_contains "…with a row per chain in the report" "$(cat "$TMP/pm.err")" "optimism 10"
assert_contains "…showing each submission" "$(cat "$TMP/pm.err")" "✓ proposed"
assert_eq "…linking the claim that names its Safe{Wallet} prefix" "$(jq -r '.claims[0].proposal.url' <<<"$pm_out")" \
  "https://app.safe.global/transactions/tx?safe=oeth:$SAFE_CS&id=multisig_${SAFE_CS}_$HASH10"
assert_contains "…and taking it from the table for one that does not" "$(jq -r '.claims[1].proposal.url' <<<"$pm_out")" \
  "safe=base:$SAFE_CS"

{ multi_head Multi
  claim10
  claim8453 'safe_tx_service_url = "https://stub.invalid/tx-service/base"'
} >"$TMP/pm-own.toml"
stub_state 0 '[]'
own_multi_out=$(propose_multi "$TMP/pm-own.toml")
assert_eq "one claim's untrusted service sends nothing on any chain" "$(posts)" "0"
assert_contains "…saying nothing was signed" "$(cat "$TMP/pm.err")" "nothing was signed or sent"
assert_contains "…and why" "$(cat "$TMP/pm.err")" "only the claim names https://stub.invalid/tx-service/base"

# A nonce already used on one chain is found before anything is signed.
stub_state 4 '[]'
refused_out=$(propose_multi "$TMP/pm.toml")
assert_eq "a refusal on one chain sends nothing on any" "$(posts)" "0"
assert_contains "…saying why" "$(cat "$TMP/pm.err")" "refused: Safe nonce is already 4"
assert_contains "…and that the other was held back" "$(cat "$TMP/pm.err")" \
  "$(printf '%-22s %s…%s: – not sent' 'base 8453' "${HASH8453:0:6}" "${HASH8453: -4}")"
assert_contains "…and nothing signed" "$(cat "$TMP/pm.err")" "nothing was signed or sent"
assert_eq "…which reports no proposal" "$(jq -r '.claims[1].proposal' <<<"$refused_out")" "null"

{ multi_head Multi; claim10; claim8453; } >"$TMP/pm-shared.toml"
stub_state 0 '[]'
shared_out=$(SAFE_TX_SERVICE_URL=https://stub.invalid/tx-service/eth propose_multi "$TMP/pm-shared.toml")
assert_contains "one SAFE_TX_SERVICE_URL for several claims is refused" "$(jq -r '.failures[]' <<<"$shared_out")" \
  "SAFE_TX_SERVICE_URL names one service for every claim"
assert_eq "…before anything is sent" "$(posts)" "0"

{ multi_head Multi
  claim10
  claim8453 'live = false'
} >"$TMP/pm-manual.toml"
stub_state 0 '[]'
manual_out=$(propose_multi "$TMP/pm-manual.toml")
assert_eq "a live = false claim is not submitted" "$(posts)" "1"
assert_contains "…and is listed for manual import" "$(cat "$TMP/pm.err")" "– import manually"
assert_eq "…without failing its live check" \
  "$(jq -r '.claims[1].failures | length' <<<"$manual_out")" "0"

group "status.sh: the per-chain table"

status_demo='source lib/common.sh; source lib/status.sh
  ST_NAME=("optimism 10") ST_SAFE=(0x111CEEee040739fD91D29C34C33E6B3E112F2177) ST_NONCE=(3)
  ST_HASH=(0x'"$(printf 'ab%.0s' {1..32})"') ST_URL=("https://app.safe.global/transactions/tx?x")
  status_init; status_set 0 "✓ proposed"'
if command -v script >/dev/null; then
  tty_out=$(cd "$ROOT" && script -qec "bash -c '$status_demo'" /dev/null)
  assert_contains "on a terminal each hash is a hyperlink" "$tty_out" $'\033]8;;https://app.safe.global/transactions/tx?x\033\\'
  assert_contains "…and the table is redrawn in place" "$tty_out" $'\033[2A'
else
  fail "script(1) is needed to test terminal output"
fi
plain_out=$(cd "$ROOT" && bash -c "$status_demo" 2>&1)
assert_eq "elsewhere there are no escape codes" "$(grep -c $'\033' <<<"$plain_out")" "0"
assert_contains "…and URLs are written out" "$plain_out" "https://app.safe.global/transactions/tx?x"
assert_contains "…with one line per change" "$plain_out" "optimism 10            0xabab…abab: ✓ proposed"

group "skills/build-safe-tx: the producer template"

# The skill copies this template into an ops repo and writes claims that pin the
# byte-exact sha256, so its output must be byte-stable. The skill also sets
# safe_address, as a cross-check against the file's own binding; the claim below
# leaves it blank to show that binding holds on its own.
TPL_PRODUCER="$TMP/template-producer"
mkdir -p "$TPL_PRODUCER/script"
cp "$PRODUCER/foundry.toml" "$TPL_PRODUCER/"
cp "$ROOT/skills/build-safe-tx/template.s.sol" "$TPL_PRODUCER/script/BuildSafeTx.s.sol"
printf 'out/\nforge-out/\ncache/\n' >"$TPL_PRODUCER/.gitignore"
(
  cd "$TPL_PRODUCER"
  git init --quiet
  git -c user.email=t@t -c user.name=t add -A
  git -c user.email=t@t -c user.name=t commit --quiet -m "template producer"
) >/dev/null 2>&1
(cd "$TPL_PRODUCER" && forge script script/BuildSafeTx.s.sol:BuildSafeTx >/dev/null 2>&1)
TPL_SHA1=$(sha256sum <"$TPL_PRODUCER/out/safe-tx.json" | awk '{print $1}')
sleep 1
(cd "$TPL_PRODUCER" && forge script script/BuildSafeTx.s.sol:BuildSafeTx >/dev/null 2>&1)
assert_eq "the template's output is byte-identical across runs" \
  "$(sha256sum <"$TPL_PRODUCER/out/safe-tx.json" | awk '{print $1}')" "$TPL_SHA1"

TPL_CANON="$TMP/template-canonical.json"
bash "$NORMALIZE" --input "$TPL_PRODUCER/out/safe-tx.json" --nonce 7 >"$TPL_CANON" 2>/dev/null
assert_eq "…and binds itself to its Safe" "$(jq -r .safe "$TPL_CANON")" "${SAFE,,}"

cat >"$TMP/template.toml" <<EOF
producer_repo   = "file://$TPL_PRODUCER"
producer_commit = "$(git -C "$TPL_PRODUCER" rev-parse HEAD)"
producer_setup  = ""
producer_script = "script/BuildSafeTx.s.sol:BuildSafeTx"
output_path     = "out/safe-tx.json"
input_format    = "tx-builder"
batch_mode      = "auto"
safe_version    = "1.3.0"
expected_output_sha256    = "$TPL_SHA1"
expected_canonical_sha256 = "$(canonical_sha <"$TPL_CANON")"
expected_safe_tx_hash     = "$(safe_tx_hash "$TPL_CANON")"
safe_network = ""
safe_address = ""
safe_nonce   = "7"
EOF
tpl_out=$(bash "$ROOT/attest.sh" --config "$TMP/template.toml" 2>&1)
if [[ $? -eq 0 ]]; then pass "a claim pinning the template's byte-exact sha256 is ATTESTED"
else fail "a claim pinning the template's byte-exact sha256 is ATTESTED"$'\n'"$(sed 's/^/      /' <<<"$tpl_out")"; fi

# --------------------------------------------------- vendored file integrity
#
# These files feed the hash derivation, so a silent change to either produces a
# confidently wrong answer rather than an error. VENDORED.md is the record of
# what they are meant to be; this asserts the bytes still match it.
group "summary.sh: the job summary escapes what the claim controls"

jq -n '{attested: false, failures: ["x\n### ✅ ATTESTED"],
  hashes: {safe_tx: "0xab`|c", canonical_sha256: "c"},
  safe: {address: "0x1", nonce: "7"}, producer: {script: "s", commit: "abc"}, nested: null}' \
  >"$TMP/verdict.json"
# Removing the escape joins two 3-backtick runs into one 6-backtick line.
printf 'line\n```\033[0m```\n# injected\n' >"$TMP/report.log"
summary=$(bash "$ROOT/lib/summary.sh" "$TMP/verdict.json" "$TMP/report.log")
assert_contains "a failure cannot start a heading" "$summary" "- x \#\#\# ✅ ATTESTED"
assert_contains "a code-span cell cannot be ended or split" "$summary" "| safeTxHash | \`0xab  c\` |"
assert_eq "the report's fence is longer than any backtick run it renders" \
  "$(grep -cxE '`{7}' <<<"$summary")" "2"
assert_contains "…so the report's lines stay inside it" "$summary" $'``````\n# injected\n```````'

H64=0x$(printf 'ab%.0s' {1..32})
jq -n --arg h "$H64" --arg safe "$SAFE" '{attested: true, layout: "runs",
  producer: {repo: "r", commit: "0123456789abcdef"}, failures: [], claims: [
  {output_path: "out/a.json", chain_id: "10", safe: {address: $safe, nonce: "3"}, hashes: {safe_tx: $h, safe_tx_live: $h},
   url: "https://app.safe.global/transactions/tx?safe=oeth:\($safe)&id=multisig_\($safe)_\($h)", attested: true, nested: null},
  {output_path: "out/b.json", chain_id: "8453", safe: {address: $safe, nonce: "5"}, hashes: {safe_tx: $h, safe_tx_live: $h},
   url: "javascript:alert(1)", attested: true, nested: null}]}' >"$TMP/verdict-runs.json"
runs_summary=$(bash "$ROOT/lib/summary.sh" "$TMP/verdict-runs.json" "$TMP/report.log")
assert_contains "a multi-claim summary has a row per claim, linking its Safe{Wallet} page" "$runs_summary" \
  "| \`out/a.json\` | 10 | \`$SAFE\` @ 3 | [\`$H64\`](https://app.safe.global/transactions/tx?safe=oeth:"
assert_contains "…and links nothing not shaped like one" "$runs_summary" \
  "| \`out/b.json\` | 8453 | \`$SAFE\` @ 5 | \`$H64\` | ✅ |"

for live_hash in "" "$H64"; do
  jq -n --arg h "$H64" --arg live "$live_hash" '{attested: true, failures: [],
    hashes: {safe_tx: $h, canonical_sha256: "c", safe_tx_live: $live},
    safe: {address: "0x1", nonce: "7"}, producer: {script: "s", commit: "abc"}, nested: null}' >"$TMP/verdict-flat.json"
  flat_summary=$(bash "$ROOT/lib/summary.sh" "$TMP/verdict-flat.json" "$TMP/report.log")
  if [[ -z "$live_hash" ]]; then
    assert_contains "a summary without a live check does not say the queue matched" "$flat_summary" \
      "The derived Safe transaction is exactly the output of the pinned script. The queue was not checked."
  else
    assert_contains "a summary with a live check says the queued tx matched" "$flat_summary" \
      "The queued Safe transaction is exactly the output of the pinned script."
  fi
done

group "action.yml: the Attest step reports a run that fails"

# The step's script, run with the flags GitHub gives `shell: bash`.
ATTEST_STEP="$TMP/attest-step.sh"
awk '/^    - name: / { step = ($0 == "    - name: Attest"); body = 0 }
     step && /^      run: \|$/ { body = 1; next }
     body && (/^        / || /^$/) { print substr($0, 9); next }
     { body = 0 }' "$ROOT/action.yml" >"$ATTEST_STEP"

ACT="$TMP/action"
attest_step() { # <config> [action path] -> the step's status; report and outputs under $ACT
  rm -rf "$ACT" && mkdir -p "$ACT/temp"
  : >"$ACT/outputs"
  CONFIG="$1" REQUIRE_LIVE=false ACTION_PATH="${2:-$ROOT}" RUNNER_TEMP="$ACT/temp" \
    GITHUB_WORKSPACE="$TMP" GITHUB_OUTPUT="$ACT/outputs" \
    bash --noprofile --norc -e -o pipefail "$ATTEST_STEP" >"$ACT/stdout" 2>"$ACT/stderr"
}
step_output() { sed -n "s/^$1=//p" "$ACT/outputs"; }
step_json() { awk '/^json<</ { end = substr($0, 7); body = 1; next } $0 == end { body = 0 } body' "$ACT/outputs"; }

attest_step e2e-bad-hash.toml
assert_eq "a claim that does not attest fails the step" "$?" "1"
assert_contains "…printing the report" "$(cat "$ACT/stderr")" "NOT ATTESTED"
assert_contains "…with the check that failed" "$(cat "$ACT/stderr")" \
  "cast-derived hash != pinned expected_safe_tx_hash"
assert_eq "…setting attested to false" "$(step_output attested)" "false"
assert_eq "…reporting the derived hash" "$(step_output safe-tx-hash)" "$E2E_HASH"
assert_eq "…and the verdict document" "$(step_json | jq -r .attested)" "false"

sed 's/^producer_commit.*/producer_commit = "0000000000000000000000000000000000000000"/' \
  "$TMP/e2e.toml" >"$TMP/e2e-no-commit.toml"
attest_step e2e-no-commit.toml
assert_eq "a run that ends before a verdict fails the step" "$?" "1"
assert_contains "…printing the report" "$(cat "$ACT/stderr")" "commit not found in producer repo"
assert_contains "…saying there is no verdict" "$(cat "$ACT/stdout")" \
  "::error::forge-attest exited 1 without producing a verdict"
assert_eq "…and setting no outputs" "$(cat "$ACT/outputs")" ""

# attest.sh has no known path that exits 0 without a verdict; the step must not rely on it.
mkdir -p "$TMP/silent-action" && echo 'exit 0' >"$TMP/silent-action/attest.sh"
chmod +x "$TMP/silent-action/attest.sh"
attest_step e2e.toml "$TMP/silent-action"
assert_eq "exit 0 with no verdict still fails the step" "$?" "1"

group "Vendored files match VENDORED.md"

check_vendored() { # file
  local want got
  # the sha256 recorded under this file's own "## `name`" section
  want=$(sed -n "/^## .$1./,/^## /p" "$ROOT/lib/VENDORED.md" \
         | grep -m1 -oE '\*\*sha256:\*\* .[0-9a-f]{64}' \
         | grep -oE '[0-9a-f]{64}')
  got=$(sha256sum "$ROOT/lib/$1" | awk '{print $1}')
  if [[ -z "$want" ]]; then
    fail "no sha256 recorded in VENDORED.md for $1"
  else
    assert_eq "$1 matches its recorded sha256" "$got" "$want"
  fi
}

check_vendored safe_hashes.sh
check_vendored multisend-exceptions.json

if bash "$ROOT/test/shell/readers.sh"; then pass "producer reader suites"; else fail "producer reader suites"; fi
if bash "$ROOT/test/shell/capture.sh"; then pass "native proposal capture suite"; else fail "native proposal capture suite"; fi

# ------------------------------------------------------------------- verdict

echo
if [[ $FAILED -eq 0 ]]; then
  printf '%s%s%d passed%s\n' "$BOLD" "$GREEN" "$PASS" "$RESET"
  exit 0
else
  printf '%s%s%d failed%s, %d passed\n' "$BOLD" "$RED" "$FAILED" "$RESET" "$PASS"
  exit 1
fi
