#!/usr/bin/env bash
#
# propose.sh: sign an attested SafeTx and submit it to the Safe Transaction
#             Service. Proposes it when nothing is queued at its nonce, adds a
#             confirmation when this exact hash is already queued, and refuses
#             when anything else is queued at that nonce.
#
# Usage:  propose.sh --canonical <safe-tx.json> --hash <safeTxHash> --network <name>
#                    [--service-url <base>] [--origin <text>] [--preflight]
#                    -- <cast wallet flags, e.g. --ledger>
# Output: KEY=VALUE lines on stdout, human log on stderr:
#           PROPOSE_ACTION=proposed|confirmed|already-confirmed
#           PROPOSE_SENDER=0x...
#         With --preflight it stops before signing, and PROPOSE_ACTION is what a
#         full run would do. Nothing is sent.
#
# Env:    SAFE_API_KEY         sent as a Bearer token, only over https and only to
#                              Safe's service or SAFE_TX_SERVICE_URL
#         SAFE_TX_SERVICE_URL  service base without `/api`, used when
#                              --service-url is not given (self-hosted, tests)
#
# Keys never pass through this script: signing is `cast wallet sign` with the
# caller's wallet flags. The typed data is built from the canonical form and the
# signature is checked against --hash before anything is sent, so cast's EIP-712
# encoder is a third derivation of the same hash.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

exec 3>&1 1>&2

canonical="" hash="" network="" origin="forge-attest"
service_url="" preflight=0
WALLET=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --canonical) canonical="$2"; shift 2 ;;
    --hash)      hash=$(lc "$2"); shift 2 ;;
    --network)   network="$2"; shift 2 ;;
    --origin)    origin="$2"; shift 2 ;;
    --service-url) service_url="$2"; shift 2 ;;
    --preflight) preflight=1; shift ;;
    --) shift; WALLET=("$@"); break ;;
    *) die "propose.sh: unknown argument: $1" ;;
  esac
done

[[ -f "$canonical" ]] || die "propose.sh: --canonical file not found: $canonical"
[[ "$hash" =~ ^0x[0-9a-f]{64}$ ]] || die "propose.sh: --hash must be a 32-byte hex hash"
[[ -n "$network" ]] || die "propose.sh: --network is required"
(( ${#WALLET[@]} )) || die "propose.sh: pass the signer's cast wallet flags after --, e.g. -- --ledger"
for bin in cast jq curl; do
  command -v "$bin" >/dev/null 2>&1 || die "required tool not found: $bin"
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

get() { jq -er "$1" "$canonical"; }
safe=$(cast to-check-sum-address "$(get .safe)")
chain_id=$(get .chainId)
nonce=$(get .nonce)
# 18 digits keeps the nonce comparison below inside bash's 64-bit arithmetic.
[[ "$nonce" =~ ^[0-9]{1,18}$ ]] || die "propose.sh: nonce $nonce is not a decimal of at most 18 digits"

# The canonical file must still be the one that was attested.
derive_hashes "$canonical" || die "propose.sh: cannot derive the Safe tx hash of $canonical"
[[ "$(lc "$SAFE_TX_HASH")" == "$hash" ]] \
  || die "canonical form hashes to $(lc "$SAFE_TX_HASH"), not the attested $hash"

# --- service URL --------------------------------------------------------------
base=$(service_override "$service_url")
if [[ -z "$base" ]]; then
  base=$(network_service "$network")
  [[ -n "$base" ]] || die "unknown network '$network': not in lib/safe_hashes.sh"
  net_chain=$(network_lookup CHAIN_IDS "$network")
  [[ "$net_chain" == "$chain_id" ]] \
    || die "network '$network' is chain $net_chain but the transaction is for chain $chain_id"
fi
api="$base/api"

# A claim can name the service, and on a fork PR the claim is the attacker's, so
# the key follows only a destination the claim did not choose.
api_key=""
env_url="${SAFE_TX_SERVICE_URL:-}"
if [[ "$base" == https://* ]] \
   && [[ "$base" == https://api.safe.global/* || "$base" == "${env_url%/}" ]]; then
  api_key="${SAFE_API_KEY:-}"
fi

# api <METHOD> <path> [body file] -> response body in $TMP/resp, status on stdout
api() {
  local args=(-sS --max-time 30 -o "$TMP/resp" -w '%{http_code}' -X "$1"
              -H 'accept: application/json')
  [[ -n "$api_key" ]] && args+=(-H "Authorization: Bearer $api_key")
  [[ -n "${3:-}" ]] && args+=(-H 'content-type: application/json' --data-binary "@$3")
  curl "${args[@]}" "$api$2" || true
}
expect() { # <status> <allowed...>
  local got="$1"; shift
  for want in "$@"; do [[ "$got" == "$want" ]] && return 0; done
  die "Safe Transaction Service returned HTTP $got: $(head -c 400 "$TMP/resp" 2>/dev/null | printable | tr -d '\11\12')"
}
# The service is untrusted. Each value bash evaluates or prints is checked
# against its shape first; arithmetic on a raw string runs command substitutions
# in array subscripts, and a printed string can carry terminal escapes.
shaped() { # <regex> <what> <value>
  [[ "$3" =~ $1 ]] || die "Safe Transaction Service returned a malformed $2"
}

printf '    service  : %s\n' "$base"
if [[ -z "${SAFE_API_KEY:-}" ]]; then
  warn "SAFE_API_KEY is not set: the service may reject or rate-limit requests"
elif [[ -z "$api_key" ]]; then
  warn "SAFE_API_KEY is not sent to this service: it goes only over https, to Safe's service or SAFE_TX_SERVICE_URL"
fi

# --- signer and Safe state ----------------------------------------------------
sender=$(cast to-check-sum-address "$(cast wallet address "${WALLET[@]}")")
printf '    signer   : %s\n' "$sender"

expect "$(api GET "/v1/safes/$safe/")" 200
safe_nonce=$(jq -er '.nonce | tostring' "$TMP/resp")
shaped '^[0-9]{1,18}$' nonce "$safe_nonce"
jq -e --arg s "${sender,,}" 'any(.owners[]; ascii_downcase == $s)' "$TMP/resp" >/dev/null \
  || die "$sender is not an owner of $safe"
(( nonce >= safe_nonce )) \
  || die "Safe nonce is already $safe_nonce: nonce $nonce has been used"

# A different hash at this nonce is a competing transaction (a replacement, a
# rejection, or a substitution). Its owners decide which one runs, not this tool.
expect "$(api GET "/v2/safes/$safe/multisig-transactions/?nonce=$nonce")" 200
others=$(jq -r --arg h "$hash" '.results[] | .safeTxHash | ascii_downcase | select(. != $h)' "$TMP/resp")
[[ -z "$others" ]] || while IFS= read -r other; do
  shaped '^0x[0-9a-f]{64}$' safeTxHash "$other"
done <<<"$others"
[[ -z "$others" ]] \
  || die "another transaction is already queued at nonce $nonce: $(echo $others)"
queued=$(jq -r --arg h "$hash" '[.results[] | select((.safeTxHash | ascii_downcase) == $h)] | length' "$TMP/resp")

if (( queued )); then
  if jq -e --arg h "$hash" --arg s "${sender,,}" \
       'any(.results[] | select((.safeTxHash | ascii_downcase) == $h) | .confirmations[]?; .owner | ascii_downcase == $s)' \
       "$TMP/resp" >/dev/null; then
    ok "already queued and confirmed by $sender"
    printf 'PROPOSE_ACTION=already-confirmed\nPROPOSE_SENDER=%s\n' "$sender" >&3
    exit 0
  fi
  action=confirmed
else
  action=proposed
fi
if [[ "$preflight" == 1 ]]; then
  ok "would be $action by $sender"
  printf 'PROPOSE_ACTION=%s\nPROPOSE_SENDER=%s\n' "$action" "$sender" >&3
  exit 0
fi

# --- sign ---------------------------------------------------------------------
jq --slurpfile schema "$SCRIPT_DIR/safe-tx-types.json" '{
  types: $schema[0],
  primaryType: "SafeTx",
  domain: { chainId: .chainId, verifyingContract: .safe },
  message: { to, value, data, operation, safeTxGas, baseGas, gasPrice,
             gasToken, refundReceiver, nonce }
}' "$canonical" >"$TMP/typed.json"

step "Sign with your wallet. The device should show:"
printf '    domain   : %s\n' "$DOMAIN_HASH"
printf '    message  : %s\n' "$MESSAGE_HASH"
printf '    safeTx   : %s\n' "$hash"
signature=$(cast wallet sign --data --from-file "$TMP/typed.json" "${WALLET[@]}")
cast wallet verify --address "$sender" --no-hash "$hash" "$signature" >/dev/null 2>&1 \
  || die "signature does not recover to $sender over $hash"
ok "signature recovers to $sender over the attested hash"

# --- submit -------------------------------------------------------------------
if [[ "$action" == proposed ]]; then
  # Field types follow safe-core-sdk's proposeTransaction body: operation and
  # nonce are numbers, amounts are decimal strings, addresses are checksummed.
  jq --arg to "$(cast to-check-sum-address "$(get .to)")" \
     --arg gasToken "$(cast to-check-sum-address "$(get .gasToken)")" \
     --arg refundReceiver "$(cast to-check-sum-address "$(get .refundReceiver)")" \
     --arg hash "$hash" --arg sender "$sender" --arg signature "$signature" \
     --arg origin "$origin" '{
       to: $to, value, data, operation: (.operation | tonumber),
       safeTxGas, baseGas, gasPrice, gasToken: $gasToken,
       refundReceiver: $refundReceiver, nonce: (.nonce | tonumber),
       contractTransactionHash: $hash, sender: $sender,
       signature: $signature, origin: $origin
     }' "$canonical" >"$TMP/body.json"
  expect "$(api POST "/v2/safes/$safe/multisig-transactions/" "$TMP/body.json")" 200 201
  ok "proposed $hash to $safe at nonce $nonce"
else
  jq -n --arg signature "$signature" '{signature: $signature}' >"$TMP/body.json"
  expect "$(api POST "/v1/multisig-transactions/$hash/confirmations/" "$TMP/body.json")" 200 201
  ok "added $sender's confirmation to $hash"
fi

printf 'PROPOSE_ACTION=%s\nPROPOSE_SENDER=%s\n' "$action" "$sender" >&3
