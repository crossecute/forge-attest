#!/usr/bin/env bash
# common.sh: helpers shared by forge-attest's scripts.

COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- pretty logging (no color when not a tty) ---------------------------------
if [[ -t 1 ]]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_GREEN=$'\033[32m'
  C_RED=$'\033[31m'; C_YELLOW=$'\033[33m'; C_DIM=$'\033[2m'
else
  C_RESET=; C_BOLD=; C_GREEN=; C_RED=; C_YELLOW=; C_DIM=
fi

step() { printf '%s==>%s %s\n' "$C_BOLD" "$C_RESET" "$*"; }
ok()   { printf '  %s✓%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '  %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
fail() { printf '  %s✗%s %s\n' "$C_RED" "$C_RESET" "$*"; }
# A script that reports errors under its own name sets DIE_PREFIX after sourcing.
DIE_PREFIX="${C_RED}error:${C_RESET}"
die()  { printf '%s %s\n' "$DIE_PREFIX" "$*" >&2; exit 1; }

# The comment block that opens a script, without the shebang: its --help text.
usage() { # <script>
  awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "$1"
}

# --- minimal TOML reader ------------------------------------------------------
# Supports flat `key = "value"` / `key = value` lines and ignores comments and
# [section] headers. Values are returned verbatim (quotes stripped). Good enough
# for a small, well-known config; not a general TOML parser.
toml_get() {
  local file="$1" key="$2" rhs val
  rhs=$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$file" | head -1) || true
  [[ -n "$rhs" ]] || { echo ""; return 0; }
  rhs=${rhs#*=}
  rhs=$(printf '%s' "$rhs" | sed -E 's/^[[:space:]]+//')   # trim leading space
  if [[ "$rhs" == \"* ]]; then
    # quoted: take everything between the first pair of double quotes
    val=$(printf '%s' "$rhs" | sed -E 's/^"([^"]*)".*/\1/')
  else
    # bare: drop inline comment, trim trailing space
    val=${rhs%%#*}
    val=$(printf '%s' "$val" | sed -E 's/[[:space:]]+$//')
  fi
  printf '%s' "$val"
}

# lowercase
lc() { printf '%s' "${1,,}"; }

# canonical_safe_tx --arg <name> <value>...: the canonical SafeTx, taking `data`
# from stdin (it can exceed the 128 KiB a single argument may hold) and every
# other field as a jq --arg of the same name. Users pin the sha256 of this
# output, so the key order must not change.
canonical_safe_tx() {
  jq -Rs "$@" '{safe:$safe, chainId:$chainId, safeVersion:$safeVersion, to:$to, value:$value,
    data:., operation:$operation, safeTxGas:$safeTxGas, baseGas:$baseGas,
    gasPrice:$gasPrice, gasToken:$gasToken, refundReceiver:$refundReceiver, nonce:$nonce}'
}

# derive_hashes <canonical json>: sets DOMAIN_HASH, MESSAGE_HASH and SAFE_TX_HASH
# from derive.sh, or returns its status with all three unset, so no caller can
# read an earlier transaction's hashes.
derive_hashes() {
  local derived
  unset DOMAIN_HASH MESSAGE_HASH SAFE_TX_HASH
  derived=$(bash "$COMMON_DIR/derive.sh" "$1") || return
  eval "$derived"
}

# --- network table ------------------------------------------------------------
# Read as data from the vendored safe_hashes.sh, so the live check, propose.sh
# and the status links resolve a network name the same way.
network_lookup() { # <API_URLS|CHAIN_IDS> <network>
  sed -n -E "/^declare -A -r $1=\(/,/^\)/ s/^[[:space:]]*\[\"$2\"\]=\"(.*)\"$/\1/p" \
    "$COMMON_DIR/safe_hashes.sh"
}
# Prints the service base URL for <network>, or nothing if it is not in the table.
network_service() { # <network>
  local base base_url
  base=$(network_lookup API_URLS "$1")
  [[ -n "$base" ]] || return 0
  base_url=$(sed -n -E 's/^readonly BASE_URL="(.*)"$/\1/p' "$COMMON_DIR/safe_hashes.sh")
  [[ -n "$base_url" ]] || die "could not read BASE_URL from lib/safe_hashes.sh"
  printf '%s' "${base/\$\{BASE_URL\}/$base_url}"
}

# The service base a run uses instead of the table's, without a trailing slash:
# <url> (a claim's) or else SAFE_TX_SERVICE_URL. Prints nothing when neither is set.
service_override() { # <url>
  local url="${1:-${SAFE_TX_SERVICE_URL:-}}"
  printf '%s' "${url%/}"
}

# Whether <base> may speak for <network>: it is SAFE_TX_SERVICE_URL or Safe's
# own service for that network. A claim chooses its own URL, and a transaction's
# hash follows from public inputs, so any other service can report it as queued.
service_trusted() { # <base> <network>
  local env_url="${SAFE_TX_SERVICE_URL:-}"
  [[ -z "$1" || "$1" == "${env_url%/}" || "$1" == "$(network_service "$2")" ]]
}

# Filter for text from an untrusted source before it is printed: drops colour
# codes, then every byte outside printable ASCII except tab and newline, so the
# text cannot carry escapes that rewrite the terminal.
printable() { sed -E 's/\x1b\[[0-9;]*m//g' | LC_ALL=C tr -cd '\11\12\40-\176'; }
