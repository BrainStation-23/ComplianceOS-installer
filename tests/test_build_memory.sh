#!/usr/bin/env bash
# Exercise the memory check before the image build, the hint after a build that
# ran out of memory, and what auto-update does about either. Docker, git and
# the host's memory are replaced with shell functions.
set -uo pipefail

ROOT="${1:-$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "${ROOT}/lib/common.sh"
source "${ROOT}/lib/config.sh"
source "${ROOT}/lib/disk.sh"
source "${ROOT}/lib/frontend.sh"
source "${ROOT}/lib/commands/update.sh"
source "${ROOT}/lib/commands/autoupdate.sh"

pass=0; fail=0
check() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        printf 'PASS  %s\n' "$desc"; pass=$((pass+1))
    else
        printf 'FAIL  %s\n        expected: [%s]\n        actual:   [%s]\n' "$desc" "$expected" "$actual"
        fail=$((fail+1))
    fi
}
has() { grep -qF -- "$1" <<<"$2" && printf 'yes' || printf 'no'; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
config_set_paths "${T}/root"
config_make_dirs
config_save
SO_LOG_FILE=""
G=1073741824

# --- Reading the memory -----------------------------------------------------
printf 'MemTotal: 8000000 kB\nMemFree: 100 kB\nMemAvailable: 2000 kB\nSwapTotal: 9000 kB\nSwapFree: 1000 kB\n' >"${T}/meminfo"
check "available RAM plus free swap" "$((3000*1024))" "$(frontend_available_memory_bytes "${T}/meminfo")"
printf 'MemAvailable: 2000 kB\n' >"${T}/meminfo"
check "no swap line: RAM alone"      "$((2000*1024))" "$(frontend_available_memory_bytes "${T}/meminfo")"
printf 'MemTotal: 8000000 kB\nSwapFree: 1000 kB\n' >"${T}/meminfo"
check "no MemAvailable: unknown"     "" "$(frontend_available_memory_bytes "${T}/meminfo")"
check "unreadable meminfo: unknown"  "" "$(frontend_available_memory_bytes "${T}/missing")"

check "the default minimum is 4.5 GiB" "$((G*9/2))" "$(frontend_min_memory_bytes)"
BUILD_MIN_MEMORY_GB=6
check "a whole number works too"       "$((G*6))"   "$(frontend_min_memory_bytes)"
BUILD_MIN_MEMORY_GB="lots"
check "a non-number falls back to 4.5" "$((G*9/2))" "$(frontend_min_memory_bytes 2>/dev/null)"
BUILD_MIN_MEMORY_GB=4.5

# --- Stubs --------------------------------------------------------------------
# FREE_FILE holds the free memory in bytes; the docker stub fails the build with
# BUILD_OUTPUT when that is set, and counts its calls.
FREE_FILE="${T}/free"; CALLS="${T}/calls"; BUILD_OUTPUT=""
frontend_available_memory_bytes() { cat "$FREE_FILE"; }
free_memory() { printf '%s' "$1" >"$FREE_FILE"; }
APP_PORT=3000; APP_IMAGE_NAME="sentinel-ops"; SO_BUILD_RETRY_DELAY=0
repo_short_commit() { printf 'abc1234'; }
frontend_app_version() { printf 'v1.0.0'; }
frontend_provision_build_files() { :; }
frontend_registry_preflight() { :; }
docker() {
    [[ "$1" == "build" ]] || return 0
    printf 'x' >>"$CALLS"
    [[ -z "$BUILD_OUTPUT" ]] || { printf '%s\n' "$BUILD_OUTPUT"; return 1; }
}
calls() { wc -c <"$CALLS" | tr -d ' '; }
build() { : >"$CALLS"; OUT="$(frontend_build_image 2>&1)"; RC=$?; }

# --- The check before a build -------------------------------------------------
free_memory "$((G*9/2))"; build
check "exactly the minimum: builds"       "0/1" "${RC}/$(calls)"

free_memory "$((G*3))"; build
check "too little: stops before building" "75/0" "${RC}/$(calls)"
check "says how much is free and needed"  "yes" "$(has '3.0 GiB of memory free (RAM and swap), 4.5 GiB needed' "$OUT")"
for cmd in "sudo dd if=/dev/zero of=/swapfile-sentinel-ops" "sudo chmod 600 /swapfile" \
           "sudo mkswap /swapfile" "sudo swapon /swapfile" "sudo tee -a /etc/fstab"; do
    check "gives the command: ${cmd}"     "yes" "$(has "$cmd" "$OUT")"
done
check "names the setting"                 "yes" "$(has "BUILD_MIN_MEMORY_GB in ${CONFIG_FILE}" "$OUT")"

BUILD_MIN_MEMORY_GB=0; build
check "0 turns the check off"             "0/1" "${RC}/$(calls)"
BUILD_MIN_MEMORY_GB=4.5

free_memory ""; build
check "unreadable memory does not block"  "0/1" "${RC}/$(calls)"

# --- The hint after a failed build ----------------------------------------------
free_memory "$((G*8))"
hint() { BUILD_OUTPUT="$1"; build; printf '%s/%s/%s' "$RC" "$(calls)" "$(has 'The build ran out of memory.' "$OUT")"; }

# BuildKit prints the failing RUN's source, which holds the app's own message.
# shellcheck disable=SC2016  # literal Dockerfile source
RUN_SOURCE='ERROR: failed to solve: process "/bin/sh -c bun run build || { code=$?; if [ \"$code\" = 137 ] || [ \"$code\" = 134 ]; then echo \"ERROR: the build ran out of memory (exit $code).\" >&2; fi; exit \"$code\"; }" did not complete successfully'
check "exit 137: hint, no retry"          "1/1/yes" "$(hint "${RUN_SOURCE}: exit code: 137")"
check "exit 134: hint, no retry"          "1/1/yes" "$(hint "${RUN_SOURCE}: exit code: 134")"
check "the classic builder's wording"     "1/1/yes" "$(hint "The command '/bin/sh -c bun run build' returned a non-zero code: 137")"
check "the Dockerfile's own message"      "1/1/yes" "$(hint 'ERROR: the build ran out of memory (exit 137). It needs about 4.5 GB free')"
check "Node's heap limit"                 "1/1/yes" "$(hint 'FATAL ERROR: Reached heap limit Allocation failed - JavaScript heap out of memory')"
check "BuildKit's OOM wording"            "1/1/yes" "$(hint 'ResourceExhausted: process "/bin/sh -c bun run build" did not complete successfully: cannot allocate memory')"
check "not retried even with a network error in the log" "1/1/yes" "$(hint $'connection reset by peer\nexit code: 137')"
check "an ordinary failure of the same RUN gets no hint" "1/1/no" "$(hint "${RUN_SOURCE}: exit code: 1")"
check "nor does exit code 1370"           "1/1/no"  "$(hint 'exit code: 1370')"
BUILD_OUTPUT="exit code: 137"; build
check "docker's error comes before the hint" "yes" \
    "$([[ "$OUT" == *"docker build failed"*"The build ran out of memory."*"sudo swapon"* ]] && printf yes || printf no)"
BUILD_OUTPUT=""

# --- Auto-update ----------------------------------------------------------------
# The real cycle and the real `update app`, up to the build.
A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
deploy_key_prepare() { :; }
deploy_key_known_hosts() { :; }
_autoupdate_remote_commit() { printf '%s' "$B"; }
disk_room_for_update() { :; }
update_lock_acquire() { :; }
require_root() { :; }
_update_preflight() { :; }
_update_require_supabase_healthy() { :; }
repo_update() { printf 'x' >>"${T}/fetched"; free_memory "$FREE_AT_BUILD"; }
repo_validate() { :; }
app_env_generate() { :; }

# cycle <free when it starts> <free when the build starts>
cycle() {
    free_memory "$1"; FREE_AT_BUILD="$2"
    state_set APP_COMMIT "$A"
    state_set AUTO_UPDATE_SKIP_COMMIT ""
    : >"${T}/fetched"; : >"$CALLS"
    OUT="$( (_autoupdate_run_cycle) 2>&1 )"; RC=$?
}
result() { state_get AUTO_UPDATE_LAST_RESULT; }
held() { state_get AUTO_UPDATE_SKIP_COMMIT none; }

cycle "$((G*3))" "$((G*3))"
check "low memory: the update does not start" "1/0/0" "${RC}/$(wc -c <"${T}/fetched" | tr -d ' ')/$(calls)"
check "and the commit is not held"         "none" "$(held)"
check "the result says why" \
    "skipped: low memory (3.0 GiB of memory free (RAM and swap), 4.5 GiB needed)" "$(result)"
check "the log says how to fix it"         "yes" "$(has 'sudo swapon' "$OUT")"

cycle "$((G*8))" "$((G*3))"
check "low memory only once the build is due: not built" "1/0" "${RC}/$(calls)"
check "and still not held"                 "none" "$(held)"
check "the result says so" "skipped: low memory when the build was due" "$(result)"

BUILD_OUTPUT="exit code: 137"
cycle "$((G*8))" "$((G*8))"
check "a build that did run out of memory is held, like any failed build" "1/1/${B}" "${RC}/$(calls)/$(held)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
