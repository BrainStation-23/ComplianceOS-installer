#!/usr/bin/env bash
# frontend_build_image passes the release it builds as APP_VERSION, APP_COMMIT
# and APP_BUILD_DATE (#50): a temporary git checkout with release tags, against
# a fake `docker build` that records its arguments.
set -uo pipefail

ROOT="${1:-$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "${ROOT}/lib/common.sh"
source "${ROOT}/lib/container_logs.sh"
source "${ROOT}/lib/repo.sh"
source "${ROOT}/lib/frontend.sh"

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
matches() {  # matches <desc> <regex> <actual>
    if [[ "$3" =~ $2 ]]; then
        printf 'PASS  %s\n' "$1"; pass=$((pass+1))
    else
        printf 'FAIL  %s\n        expected to match: [%s]\n        actual: [%s]\n' "$1" "$2" "$3"
        fail=$((fail+1))
    fi
}

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
APP_DIR="${T}/app"; APP_PORT=3000; APP_IMAGE_NAME="sentinel-ops"; SO_LOG_FILE=""
DEPLOY_KEY="${T}/deploy_key"
BUILD_ARGS="${T}/build-args"

frontend_provision_build_files() { :; }
frontend_registry_preflight() { :; }
# The host's own memory must not decide the result; see test_build_memory.sh.
frontend_memory_preflight() { :; }
docker() { [[ "$1" == "build" ]] && printf '%s\n' "$@" >"$BUILD_ARGS"; return 0; }

g() { git -C "$APP_DIR" -c user.name=t -c user.email=t@t -c core.autocrlf=false -c tag.gpgSign=false -c commit.gpgSign=false "$@"; }
commit() { printf '%s\n' "$1" >>"${APP_DIR}/file"; g add file; g commit -qm "$1"; }

# The value of --build-arg NAME=... from the last build.
build_arg() { sed -n "s/^$1=//p" "$BUILD_ARGS"; }

build() {
    rm -f "$BUILD_ARGS"
    if frontend_build_image >/dev/null 2>&1; then printf 'ok'; else printf 'failed'; fi
}

mkdir -p "$APP_DIR"
g init -q
commit one

# --- No tags: a bare SHA ----------------------------------------------------------
sha="$(g rev-parse --short HEAD)"
check "build without tags succeeds"            "ok"     "$(build)"
check "APP_VERSION is the SHA without tags"    "$sha"   "$(build_arg APP_VERSION)"
check "APP_COMMIT is the image tag's commit"   "$sha"   "$(build_arg APP_COMMIT)"
matches "APP_BUILD_DATE is a UTC ISO-8601 time" '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$(build_arg APP_BUILD_DATE)"
check "the port is still passed"               "3000"   "$(build_arg APP_PORT)"

# --- On a release tag -------------------------------------------------------------
g tag -a v1.1.0 -m v1.1.0
build >/dev/null
check "APP_VERSION on an exact tag"            "v1.1.0" "$(build_arg APP_VERSION)"

# Tags that are not releases are ignored.
commit two
g tag not-a-release
commit three
build >/dev/null
sha="$(g rev-parse --short HEAD)"
matches "APP_VERSION after the tag is vX-N-g<sha>" "^v1\\.1\\.0-2-g${sha}[0-9a-f]*$" "$(build_arg APP_VERSION)"
check "APP_COMMIT follows HEAD"                "$sha"   "$(build_arg APP_COMMIT)"

# No --dirty: an untracked or modified file does not change the version.
printf 'x\n' >>"${APP_DIR}/file"
build >/dev/null
matches "a modified checkout is not marked dirty" "^v1\\.1\\.0-2-g[0-9a-f]+$" "$(build_arg APP_VERSION)"
g checkout -q -- file

# --- git describe fails -----------------------------------------------------------
app_git() { return 128; }
check "build still runs when describe fails"   "ok"     "$(build)"
check "APP_VERSION is empty when describe fails" "APP_VERSION=" "$(grep '^APP_VERSION=' "$BUILD_ARGS")"
check "APP_COMMIT falls back to unknown"       "unknown" "$(build_arg APP_COMMIT)"

# --- The fallback Dockerfile declares them ------------------------------------------
for arg in APP_VERSION APP_COMMIT APP_BUILD_DATE; do
    check "assets/app/Dockerfile declares ${arg}" "1" "$(grep -c "^ARG ${arg}\$" "${ROOT}/assets/app/Dockerfile")"
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
