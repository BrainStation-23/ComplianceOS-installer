#!/usr/bin/env bash
# lib/common.sh - logging, error handling and shared helpers.
# shellcheck shell=bash

SO_INSTALLER_VERSION="1.0.0"

# ---------------------------------------------------------------------------
# Colours (disabled when not a TTY, when NO_COLOR is set, or when piped)
# ---------------------------------------------------------------------------
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'
else
    C_RESET=""; C_BOLD=""; C_DIM=""
    C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_CYAN=""
fi

SO_LOG_FILE="${SO_LOG_FILE:-}"
SO_ASSUME_YES="${SO_ASSUME_YES:-false}"
SO_CURRENT_PHASE=""

# Symbols. Fall back to ASCII on terminals that cannot render UTF-8.
if [[ "${LC_ALL:-}${LANG:-}" == *[Uu][Tt][Ff]* ]]; then
    SYM_OK="✓"; SYM_FAIL="✗"; SYM_ARROW="→"
else
    SYM_OK="[ok]"; SYM_FAIL="[x]"; SYM_ARROW="->"
fi

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

# Append a line to the log file, without colour codes.
_log_to_file() {
    [[ -n "$SO_LOG_FILE" ]] || return 0
    local dir
    dir="$(dirname "$SO_LOG_FILE")"
    [[ -d "$dir" ]] || mkdir -p "$dir" 2>/dev/null || return 0
    # 2>/dev/null comes first on purpose: redirections are applied left to
    # right, so with the append first its own "Permission denied" would be
    # written to the terminal before stderr had been silenced. Logging is
    # best-effort - a log that cannot be written must stay quiet about it.
    printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" 2>/dev/null >>"$SO_LOG_FILE" || true
}

log_info()  { printf '%s[INFO]%s  %s\n' "$C_BLUE"   "$C_RESET" "$*";     _log_to_file "[INFO]  $*"; }
log_ok()    { printf '%s[OK]%s    %s\n' "$C_GREEN"  "$C_RESET" "$*";     _log_to_file "[OK]    $*"; }
log_warn()  { printf '%s[WARN]%s  %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; _log_to_file "[WARN]  $*"; }
log_error() { printf '%s[ERROR]%s %s\n' "$C_RED"    "$C_RESET" "$*" >&2; _log_to_file "[ERROR] $*"; }

log_debug() {
    _log_to_file "[DEBUG] $*"
    [[ "${SO_DEBUG:-false}" == "true" ]] || return 0
    printf '%s[DEBUG] %s%s\n' "$C_DIM" "$*" "$C_RESET" >&2
}

# A named failure boundary. Every major phase opens one so that a failure can
# report which phase died rather than only a line number.
phase_begin() {
    SO_CURRENT_PHASE="$1"
    printf '\n%s%s %s%s\n' "$C_BOLD$C_CYAN" "$SYM_ARROW" "$1" "$C_RESET"
    _log_to_file "=== PHASE BEGIN: $1 ==="
}

phase_end() {
    _log_to_file "=== PHASE OK: ${SO_CURRENT_PHASE} ==="
    SO_CURRENT_PHASE=""
}

die() {
    log_error "$*"
    if [[ -n "$SO_CURRENT_PHASE" ]]; then
        log_error "Failed during phase: ${SO_CURRENT_PHASE}"
    fi
    if [[ -n "$SO_LOG_FILE" ]]; then
        printf '\n%sFull log: %s%s\n' "$C_DIM" "$SO_LOG_FILE" "$C_RESET" >&2
    fi
    exit 1
}

banner() {
    printf '%s========================================%s\n' "$C_BOLD" "$C_RESET"
    printf '%s        %s%s\n' "$C_BOLD" "$1" "$C_RESET"
    printf '%s========================================%s\n' "$C_BOLD" "$C_RESET"
}

section() {
    local underline
    underline="$(printf '%*s' "${#1}" '' | tr ' ' '-')"
    printf '\n%s%s%s\n%s\n' "$C_BOLD" "$1" "$C_RESET" "$underline"
}

# Status line used by `sentinel-ops status`, e.g. "PostgreSQL   OK Healthy".
status_line() {
    local label="$1" state="$2" text="$3" colour=""
    case "$state" in
        ok)   colour="$C_GREEN";  text="$SYM_OK $text" ;;
        bad)  colour="$C_RED";    text="$SYM_FAIL $text" ;;
        warn) colour="$C_YELLOW"; text="! $text" ;;
    esac
    printf '%-18s %s%s%s\n' "$label" "$colour" "$text" "$C_RESET"
}

# ---------------------------------------------------------------------------
# Command execution
# ---------------------------------------------------------------------------

have_cmd() { command -v "$1" >/dev/null 2>&1; }

# Run a command, capturing output into the log file. On failure the tail of the
# output is shown so the operator sees the real error, not just an exit code.
# The full output is also left in SO_LAST_OUTPUT for callers that need to
# classify a failure (see is_network_error).
SO_LAST_OUTPUT=""
run_logged() {
    local desc="$1"; shift
    local out rc=0
    log_debug "exec: $*"
    out="$("$@" 2>&1)" || rc=$?
    SO_LAST_OUTPUT="$out"
    if [[ -n "$SO_LOG_FILE" ]]; then
        printf '%s\n' "$out" 2>/dev/null >>"$SO_LOG_FILE" || true
    fi
    if (( rc != 0 )); then
        log_error "$desc failed (exit $rc)"
        printf '%s\n' "$out" | tail -n 30 >&2
        return "$rc"
    fi
    return 0
}

# True when command output reads like a transient DNS or network failure
# rather than a real error in what was being run: is_network_error <text>
is_network_error() {
    grep -qiE 'i/o timeout|no such host|temporary failure in name resolution|server misbehaving|TLS handshake timeout|connection reset by peer|connection refused|network is unreachable|context deadline exceeded|failed to fetch anonymous token|failed to do request' <<<"$1"
}

# True when a build's output says it ran out of memory: 137 is the kernel's OOM
# killer, 134 is Node's own heap limit. On any failure BuildKit also prints the
# source of the failing RUN, and the app's Dockerfile has its own out-of-memory
# message in there, so the patterns only match text a real shortage produces.
# is_memory_error <text>
is_memory_error() {
    grep -qiE 'code:? (134|137)([^0-9]|$)|ran out of memory \(exit 13[47]\)|FATAL ERROR:.*heap out of memory|cannot allocate memory' <<<"$1"
}

# Retry a command with a fixed delay: retry <attempts> <delay> <cmd...>
retry() {
    local attempts="$1" delay="$2"; shift 2
    local n=1
    while true; do
        if "$@"; then return 0; fi
        if (( n >= attempts )); then return 1; fi
        log_debug "attempt ${n}/${attempts} failed, retrying in ${delay}s"
        sleep "$delay"
        n=$(( n + 1 ))
    done
}

# Poll until a predicate succeeds: wait_for <timeout> <interval> <cmd...>
wait_for() {
    local timeout="$1" interval="$2"; shift 2
    local waited=0
    while (( waited < timeout )); do
        if "$@" >/dev/null 2>&1; then return 0; fi
        sleep "$interval"
        waited=$(( waited + interval ))
    done
    return 1
}

# ---------------------------------------------------------------------------
# Prompts
# ---------------------------------------------------------------------------

# prompt_default <variable-name> <question> <default>
# Under --yes or without a TTY the default is taken silently, which keeps the
# whole installer usable from CI.
prompt_default() {
    local __var="$1" question="$2" default="$3" answer=""
    if [[ "$SO_ASSUME_YES" == "true" || ! -t 0 ]]; then
        printf '%s\n  [%s] (auto)\n' "$question" "$default"
        answer="$default"
    else
        printf '%s\n  [%s]: ' "$question" "$default"
        IFS= read -r answer || answer=""
        [[ -z "$answer" ]] && answer="$default"
    fi
    # Trim leading/trailing whitespace: a stray space picked up from a paste
    # (e.g. a hostname) is invisible at the prompt but corrupts anything this
    # value later gets concatenated into, such as Supabase's redirect-URL
    # allow list.
    answer="${answer#"${answer%%[![:space:]]*}"}"
    answer="${answer%"${answer##*[![:space:]]}"}"
    printf -v "$__var" '%s' "$answer"
}

# prompt_secret <variable-name> <question> [existing-value]
# Like prompt_default, but the answer is never echoed to the terminal and the
# caller must never pass it to run_logged or anything else that writes to
# SO_LOG_FILE. Under --yes or without a TTY, the existing value (if any) is
# kept rather than asked for, so a resumed non-interactive run does not clear
# a secret that was entered in an earlier interactive run.
prompt_secret() {
    local __var="$1" question="$2" existing="${3:-}" answer=""
    if [[ "$SO_ASSUME_YES" == "true" || ! -t 0 ]]; then
        printf '%s\n  [%s]\n' "$question" "$([[ -n "$existing" ]] && printf 'kept' || printf 'not set')"
        printf -v "$__var" '%s' "$existing"
        return 0
    fi
    printf '%s%s: ' "$question" "$([[ -n "$existing" ]] && printf ' [leave blank to keep the existing value]' || printf '')"
    IFS= read -r -s answer || answer=""
    printf '\n'
    [[ -z "$answer" ]] && answer="$existing"
    printf -v "$__var" '%s' "$answer"
}

# confirm <question> [default y|n]
confirm() {
    local question="$1" default="${2:-y}" answer="" hint
    if [[ "$default" == "y" ]]; then hint="Y/n"; else hint="y/N"; fi
    if [[ "$SO_ASSUME_YES" == "true" || ! -t 0 ]]; then
        [[ "$default" == "y" ]]
        return $?
    fi
    printf '%s [%s]: ' "$question" "$hint"
    IFS= read -r answer || answer=""
    [[ -z "$answer" ]] && answer="$default"
    [[ "$answer" =~ ^[Yy] ]]
}

# ---------------------------------------------------------------------------
# Misc helpers
# ---------------------------------------------------------------------------

require_root() {
    if [[ "$(id -u)" -ne 0 ]]; then
        log_error "This operation must run as root (or via sudo)."
        log_error "Try: sudo sentinel-ops $*"
        exit 1
    fi
}

# Read KEY=VALUE from an env-style file *without* sourcing it. Sourcing would
# execute any shell metacharacters that appear in a generated password.
env_get() {
    local file="$1" key="$2" line value
    [[ -f "$file" ]] || return 1
    line="$(grep -E "^[[:space:]]*${key}=" "$file" | tail -n 1)" || return 1
    [[ -n "$line" ]] || return 1
    value="${line#*=}"
    value="${value%$'\r'}"
    # Strip one layer of surrounding quotes if present.
    if [[ ${#value} -ge 2 && "${value:0:1}" == '"' && "${value: -1}" == '"' ]]; then
        value="${value:1:${#value}-2}"
    elif [[ ${#value} -ge 2 && "${value:0:1}" == "'" && "${value: -1}" == "'" ]]; then
        value="${value:1:${#value}-2}"
    fi
    printf '%s' "$value"
}

# Write (or replace) KEY=VALUE in an env-style file, preserving every other
# line. This is how the installer edits Supabase's .env without rewriting it.
env_set() {
    local file="$1" key="$2" value="$3" tmp
    [[ -f "$file" ]] || touch "$file"
    tmp="$(mktemp)"
    # awk rather than sed, so slashes and ampersands in the value stay literal.
    #
    # The value is passed through the environment and read via ENVIRON rather
    # than with `awk -v`: -v expands backslash escapes, which silently corrupts
    # any generated password containing a backslash.
    SO_ENV_VALUE="$value" awk -v k="$key" '
        BEGIN { v = ENVIRON["SO_ENV_VALUE"]; done = 0 }
        $0 ~ "^[[:space:]]*" k "=" { if (!done) { print k "=" v; done = 1 } ; next }
        { print }
        END { if (!done) print k "=" v }
    ' "$file" >"$tmp"
    cat "$tmp" >"$file"
    rm -f "$tmp"
}

# List the keys defined in an env-style file, one per line, in file order.
# Like env_get, this reads rather than sources the file, so a credentials file
# can be enumerated (to export each key by name) without ever executing it.
env_keys() {
    local file="$1"
    [[ -f "$file" ]] || return 1
    grep -E '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=' "$file" \
        | sed -E 's/^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=.*/\1/'
}

# Add or remove a Compose overlay in COMPOSE_FILE, the colon-separated list
# Compose reads from supabase/.env (and the mechanism upstream's own run.sh
# uses for its optional overlays). Every other entry keeps its place, and the
# file is written only when the list actually changes - so an .env that never
# had the overlay stays byte-for-byte as it was, including one with no
# COMPOSE_FILE line at all.
#
#   true     registered, moved to the end of the list
#   present  registered, left where it is if it already is (two overlays that
#            both insisted on being last would swap places on every run)
#   false    removed
# compose_file_register <env-file> <overlay> <true|present|false>
compose_file_register() {
    local env_file="$1" overlay="$2" want="$3" current entry out="" listed=()
    current="$(env_get "$env_file" COMPOSE_FILE 2>/dev/null || true)"
    if [[ "$want" == "present" ]]; then
        [[ ":${current}:" == *":${overlay}:"* ]] && return 0
        want="true"
    fi
    if [[ "$want" != "true" && ":${current}:" != *":${overlay}:"* ]]; then
        return 0
    fi
    [[ -n "$current" ]] || current="docker-compose.yml"

    IFS=':' read -r -a listed <<<"$current"
    for entry in "${listed[@]}"; do
        [[ -z "$entry" || "$entry" == "$overlay" ]] && continue
        out="${out:+${out}:}${entry}"
    done
    if [[ "$want" == "true" ]]; then
        out="${out}:${overlay}"
    fi

    [[ "$out" == "$(env_get "$env_file" COMPOSE_FILE 2>/dev/null || true)" ]] || \
        env_set "$env_file" COMPOSE_FILE "$out"
}

# A byte count for people: 4294967296 -> "4.0 GiB". Integer arithmetic only,
# so it needs neither bc nor awk's floating point.
human_bytes() {
    local n="$1" unit=0 units=(B KiB MiB GiB TiB)
    [[ "$n" =~ ^[0-9]+$ ]] || { printf '%s' "$n"; return 1; }
    local whole="$n" tenths=0
    while (( whole >= 1024 && unit < ${#units[@]} - 1 )); do
        tenths=$(( (whole % 1024) * 10 / 1024 ))
        whole=$(( whole / 1024 ))
        unit=$(( unit + 1 ))
    done
    if (( unit == 0 )); then
        printf '%s B' "$n"
    else
        printf '%s.%s %s' "$whole" "$tenths" "${units[$unit]}"
    fi
}

# Mask a secret for display: keep the first and last four characters.
mask_secret() {
    local s="$1"
    if (( ${#s} <= 12 )); then
        printf '********'
    else
        printf '%s...%s' "${s:0:4}" "${s: -4}"
    fi
}

random_token() {
    local bytes="${1:-32}"
    openssl rand -hex "$bytes" 2>/dev/null || head -c "$bytes" /dev/urandom | od -An -tx1 | tr -d ' \n'
}

# sha256 of a file's contents, printed alone (no filename). Same
# openssl-first-then-fallback shape as random_token, since sha256sum is not
# guaranteed on every minimal image the way openssl already needs to be.
file_sha256() {
    local path="$1"
    [[ -f "$path" ]] || return 1
    if have_cmd sha256sum; then
        sha256sum "$path" 2>/dev/null | cut -d' ' -f1
    else
        openssl dgst -sha256 -r "$path" 2>/dev/null | cut -d' ' -f1
    fi
}

timestamp() { date '+%Y-%m-%d-%H%M%S'; }

strip_trailing_slash() { printf '%s' "${1%/}"; }

# True when something is already listening on this port. Checked against
# 127.0.0.1 regardless of the actual bind address: a listener on 0.0.0.0 (as
# Supabase's own gateway and pooler always are) still accepts a loopback
# connection, so this one check catches both.
port_in_use() {
    local port="$1"
    if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
        exec 3>&- 2>/dev/null || true
        return 0
    fi
    return 1
}

# Extract the hostname from a URL (no scheme, no path, no port).
url_host() {
    local url="$1"
    url="${url#*://}"
    url="${url%%/*}"
    url="${url%%:*}"
    printf '%s' "$url"
}

# This host's real, LAN-reachable IPv4 address - what a browser on another
# machine on the same network must use instead of "localhost", which resolves
# to itself, not this server. Prefers the source address the kernel would use
# to reach the internet (the route it picks is never a loopback or a Docker
# bridge address, since neither owns the default route), and falls back to
# the first non-loopback, non-Docker-bridge address `hostname -I` reports.
# Prints nothing if neither works.
detect_lan_ip() {
    local ip=""

    ip="$(ip -4 route get 1.1.1.1 2>/dev/null \
            | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}')"

    if [[ -z "$ip" ]]; then
        # Docker's default bridge pool runs 172.17.0.0/16 through
        # 172.31.0.0/16; 172.16.0.0/16 itself is left alone since a real LAN
        # is free to use it.
        ip="$(hostname -I 2>/dev/null \
                | tr ' ' '\n' \
                | grep -Ev '^$|^127\.|^172\.1[7-9]\.|^172\.2[0-9]\.|^172\.3[01]\.' \
                | head -n1)"
    fi

    printf '%s' "$ip"
}

# detect_lan_ip(), or "localhost" with a warning when nothing could be
# detected. Never fails: the installer must still produce a working (if not
# LAN-reachable) default when a host has no usable address to offer.
lan_ip_or_localhost() {
    local ip
    ip="$(detect_lan_ip)"
    if [[ -z "$ip" ]]; then
        log_warn "Could not detect a LAN IPv4 address; defaulting to localhost."
        log_warn "The application will only be reachable from this host until you set the URLs by hand."
        ip="localhost"
    fi
    printf '%s' "$ip"
}
