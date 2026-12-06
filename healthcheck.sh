#!/bin/bash
# Healthcheck for cuprated: resolves the RPC endpoint from the daemon's argv
# and config file (cuprated has no CLI flags for RPC address/port and derives
# default ports from the network), then requires a 200 from /get_height over
# bash's /dev/tcp, so the image ships no HTTP client.

set -uo pipefail

TIMEOUT="${HEALTHCHECK_TIMEOUT:-5}"
DEFAULT_CONFIG="/home/cuprate/.config/cuprate/Cuprated.toml"
RPC_PATH="/get_height"

die() {
    echo "healthcheck: $*" >&2
    exit 1
}

ARGV=()
if [ -r /proc/1/cmdline ]; then
    mapfile -d '' -t ARGV < /proc/1/cmdline || ARGV=()
fi

# Handles both "--flag value" and "--flag=value"; returns 1 when absent.
get_arg() {
    local flag="$1" i
    for ((i = 0; i < ${#ARGV[@]}; i++)); do
        case "${ARGV[i]}" in
            "$flag")
                printf '%s' "${ARGV[i + 1]-}"
                return 0
                ;;
            "$flag="*)
                printf '%s' "${ARGV[i]#"$flag"=}"
                return 0
                ;;
        esac
    done
    return 1
}

has_flag() {
    local flag="$1" arg
    for arg in "${ARGV[@]}"; do
        [ "$arg" = "$flag" ] && return 0
    done
    return 1
}

CONFIG_FILE="$(get_arg --config-file || true)"
[ -n "$CONFIG_FILE" ] || CONFIG_FILE="$DEFAULT_CONFIG"

# Emits "section.key=value" for scalar assignments, comments and quotes
# stripped. Not a TOML parser: ignores arrays, inline tables and multi-line
# values. Single quotes and CRLF are tolerated so a configured port cannot
# silently fall back to the network default.
read_config() {
    awk '
        {
            line = $0
            sub(/\r$/, "", line)
            sub(/^[[:space:]]*#.*$/, "", line)
            sub(/[[:space:]]+#.*$/, "", line)
            if (line ~ /^[[:space:]]*\[[^]]+\][[:space:]]*$/) {
                section = line
                sub(/^[[:space:]]*\[/, "", section)
                sub(/\][[:space:]]*$/, "", section)
                next
            }
            if (line ~ /^[[:space:]]*[A-Za-z0-9_.-]+[[:space:]]*=/) {
                key = line
                sub(/^[[:space:]]*/, "", key)
                sub(/[[:space:]]*=.*$/, "", key)
                val = line
                sub(/^[^=]*=[[:space:]]*/, "", val)
                gsub(/^"|"$/, "", val)
                sub(/[[:space:]]+$/, "", val)
                print (section == "" ? key : section "." key) "=" val
            }
        }
    ' "$1" | tr -d "'"
}

CONFIG_LINES=""
if [ -r "$CONFIG_FILE" ]; then
    CONFIG_LINES="$(read_config "$CONFIG_FILE")"
fi

# Value of a config key, or the given default when it is absent.
cfg() {
    local line
    while IFS= read -r line; do
        case "$line" in
            "$1="*)
                printf '%s' "${line#"$1"=}"
                return 0
                ;;
        esac
    done <<< "$CONFIG_LINES"
    printf '%s' "$2"
}

# --regtest wins over --network, matching cuprated's own arg handling.
if has_flag --regtest; then
    NETWORK="fakechain"
else
    NETWORK="$(get_arg --network || true)"
fi
[ -n "$NETWORK" ] || NETWORK="$(cfg network Mainnet)"
NETWORK="$(printf '%s' "$NETWORK" | tr '[:upper:]' '[:lower:]')"

case "$NETWORK" in
    mainnet | testnet | stagenet | fakechain) ;;
    *) die "unknown network '${NETWORK}'" ;;
esac

# cuprated's default ports per network (binaries/cuprated/src/config/rpc.rs).
default_port() {
    case "$1:$NETWORK" in
        restricted:mainnet | restricted:fakechain) printf '18089' ;;
        restricted:testnet) printf '28089' ;;
        restricted:stagenet) printf '38089' ;;
        unrestricted:mainnet | unrestricted:fakechain) printf '18081' ;;
        unrestricted:testnet) printf '28081' ;;
        unrestricted:stagenet) printf '38081' ;;
    esac
}

# "Default" and 0 resolve to the network's default port.
resolve_port() { # $1 = restricted|unrestricted, $2 = configured value
    case "$2" in
        '' | *[!0-9]*) default_port "$1" ;;
        0) default_port "$1" ;;
        *) printf '%s' "$2" ;;
    esac
}

is_enabled() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
        true) return 0 ;;
        *) return 1 ;;
    esac
}

# Prefer restricted RPC, fall back to unrestricted; address and port always
# come from the same endpoint.
if is_enabled "$(cfg rpc.restricted.enable false)"; then
    KIND="restricted"
    ADDR="$(cfg rpc.restricted.address 0.0.0.0)"
    PORT="$(resolve_port restricted "$(cfg rpc.restricted.port Default)")"
elif is_enabled "$(cfg rpc.unrestricted.enable true)"; then
    KIND="unrestricted"
    ADDR="$(cfg rpc.unrestricted.address 127.0.0.1)"
    PORT="$(resolve_port unrestricted "$(cfg rpc.unrestricted.port Default)")"
else
    die "no RPC server is enabled (rpc.restricted.enable and rpc.unrestricted.enable are both false)"
fi

# Wildcard binds map to the matching loopback; any other address is used as given.
case "$ADDR" in
    '' | 0.0.0.0 | '*') IP="127.0.0.1" ;;
    :: | ::0 | '[::]') IP="::1" ;;
    *) IP="${ADDR#[}"; IP="${IP%]}" ;;
esac

case "$IP" in
    *:*) HOST="[${IP}]" ;;
    *) HOST="$IP" ;;
esac

status=""
read_rc=0
{
    printf 'GET %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n' "$RPC_PATH" "$HOST" >&3
    IFS= read -r -t "$TIMEOUT" status <&3
    read_rc=$?
} 3<>"/dev/tcp/${IP}/${PORT}" 2>/dev/null
open_rc=$?

if [ "$open_rc" -ne 0 ]; then
    die "cannot connect to ${KIND} RPC at ${HOST}:${PORT}"
fi
if [ "$read_rc" -ne 0 ]; then
    die "no response from ${KIND} RPC at ${HOST}:${PORT} within ${TIMEOUT}s"
fi

case "$status" in
    'HTTP/1.1 200'* | 'HTTP/1.0 200'*) exit 0 ;;
esac

die "${KIND} RPC at ${HOST}:${PORT} answered '${status}'"
