#!/usr/bin/env bash
# deploy_migrations with the app's release ledger (#44): a temporary git
# checkout with release tags and supabase/releases.json, against a fake
# `docker exec psql` that records which migrations ran.
set -uo pipefail

ROOT="${1:-$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "${ROOT}/lib/common.sh"
source "${ROOT}/lib/database.sh"
source "${ROOT}/lib/commands/status.sh"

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
contains() {  # contains <desc> <needle> <haystack>
    if [[ "$3" == *"$2"* ]]; then
        printf 'PASS  %s\n' "$1"; pass=$((pass+1))
    else
        printf 'FAIL  %s\n        expected to contain: [%s]\n        actual: [%s]\n' "$1" "$2" "$3"
        fail=$((fail+1))
    fi
}

T="$(mktemp -d)"
export SUPABASE_DIR="$T" STATE_DIR="${T}/state" APP_DIR="${T}/app"
MIGS="${APP_DIR}/supabase/migrations"
printf 'POSTGRES_PASSWORD=secret\nPOSTGRES_DB=postgres\n' >"${T}/.env"
APPLIED="${T}/applied"   # recorded versions
RAN="${T}/ran"           # versions whose SQL ran, in order
SO_MIGRATION_LOCK_TIMEOUT=15s; SO_MIGRATION_LOCK_RETRIES=0; SO_MIGRATION_RETRY_DELAY=0

_db_container() { printf 'cid'; }

docker() {
    local sql
    sql="$(cat)"
    case "$sql" in
        "SHOW server_version_num;") printf '150008\n' ;;
        *has_parameter_privilege*)  printf 't\n' ;;
        *"to_regclass('cron.job')"*) printf 'f\n' ;;
        *"end of recorded list"*) cat "$APPLIED"; printf -- '-- end of recorded list --\n' ;;
        *"end of pending list"*)
            local v
            for v in $(grep -oE "\('[0-9]+'\)" <<<"$sql" | tr -d "()'"); do
                grep -qxF "$v" "$APPLIED" || printf '%s\n' "$v"
            done
            printf -- '-- end of pending list --\n'
            ;;
        *"INSERT INTO supabase_migrations.schema_migrations"*)
            local v
            v="$(sed -nE "s/.*VALUES \('([0-9]+)'.*/\1/p" <<<"$sql")"
            printf '%s\n' "$v" >>"$APPLIED"; printf '%s\n' "$v" >>"$RAN"
            ;;
        *"count(*) FROM supabase_migrations"*) grep -c . "$APPLIED" ;;
    esac
    return 0
}

g() { git -C "$APP_DIR" -c user.name=t -c user.email=t@t -c tag.gpgSign=false -c commit.gpgSign=false "$@"; }
mig() { printf -- '-- %s\nselect 1;\n' "$1" >"${MIGS}/$1"; }

# Writes supabase/releases.json from "<version>:<file>,<file>..." arguments,
# hashing each file from the checkout (or, once retired, from its tag).
write_ledger() {
    local entries="" arg version files file v blob
    for arg in "$@"; do
        version="${arg%%:*}"; files="${arg#*:}"
        local migs=""
        for file in ${files//,/ }; do
            v="${file%%_*}"
            if [[ -f "${MIGS}/${file}" ]]; then
                blob="$(git -C "$APP_DIR" hash-object "supabase/migrations/${file}")"
            else
                blob="$(git -C "$APP_DIR" rev-parse "v${version}:supabase/migrations/${file}")"
            fi
            migs+="${migs:+,}{\"version\":\"${v}\",\"file\":\"${file}\",\"blob\":\"${blob}\"}"
        done
        entries+="${entries:+,}{\"version\":\"${version}\",\"tag\":\"v${version}\",\"migrations\":[${migs}],\"baseline\":null}"
    done
    printf '{"format":1,"releases":[%s]}\n' "$entries" | jq . >"${APP_DIR}/supabase/releases.json"
}

A=20260101000000_a.sql; B=20260201000000_b.sql; C=20260301000000_c.sql; D=20260401000000_d.sql

# v1.0.0 = A,B ; v1.1.0 = C ; then D unreleased on top.
_build_repo() {
    rm -rf "$APP_DIR"; mkdir -p "$MIGS"
    git init -q "$APP_DIR"
    git -C "$APP_DIR" config core.autocrlf false
    printf '*.sql text eol=lf\n' >"${APP_DIR}/.gitattributes"
    mig "$A"; mig "$B"; write_ledger "1.0.0:${A},${B}"
    g add -A; g commit -qm "v1.0.0"; g tag -a v1.0.0 -m v1.0.0
    mig "$C"; write_ledger "1.0.0:${A},${B}" "1.1.0:${C}"
    g add -A; g commit -qm "v1.1.0"; g tag -a v1.1.0 -m v1.1.0
}

_run() {  # _run <recorded versions...>; sets OUT and RC
    : >"$APPLIED"; : >"$RAN"
    local v; for v in "$@"; do printf '%s\n' "$v" >>"$APPLIED"; done
    RC=0
    OUT="$(deploy_migrations 2>&1)" || RC=$?
}
ran() { paste -sd, "$RAN"; }
_record() {  # _record <recorded versions...>, without deploying
    : >"$APPLIED"; : >"$RAN"
    local v; for v in "$@"; do printf '%s
' "$v" >>"$APPLIED"; done
}

# --- no ledger: exactly as before ------------------------------------------
_build_repo
g rm -q supabase/releases.json; g commit -qm "no ledger"
_run 20260101000000
check "no ledger: succeeds" "0" "$RC"
check "no ledger: applies the pending checkout files in order" "20260201000000,20260301000000" "$(ran)"
check "no ledger: no origin in the log" "" "$(grep -c 'from checkout' <<<"$OUT" | grep -v '^0$')"
check "no ledger: status shows nothing" "" "$(migrations_release_status)"

# --- up to date: nothing applied; status shows the release -----------------
_build_repo
_run 20260101000000 20260201000000 20260301000000
check "up to date: succeeds" "0" "$RC"
check "up to date: nothing applied" "" "$(ran)"
check "up to date: status" "release 1.1.0" "$(migrations_release_status)"
check "up to date: status line" "Database|ok|release 1.1.0" \
    "$(status_line() { printf '%s|%s|%s' "$@"; }; _status_release)"

# --- one release behind: the newer release's files come from the checkout --
_record 20260101000000 20260201000000
check "behind: status before" "release 1.0.0, behind: target 1.1.0" "$(migrations_release_status)"
_run 20260101000000 20260201000000
check "behind: succeeds" "0" "$RC"
check "behind: applies 1.1.0's file" "20260301000000" "$(ran)"
contains "behind: logged as from checkout" "${C} (from checkout)" "$OUT"
check "behind: status after" "release 1.1.0" "$(migrations_release_status)"

# --- a fresh database: everything, in version order ------------------------
_record
check "fresh: status before" "no release yet; target 1.1.0" "$(migrations_release_status)"
_run
check "fresh: applies every release in order" "20260101000000,20260201000000,20260301000000" "$(ran)"

# --- unreleased work on top: applied, and counted in status ----------------
mig "$D"
_run 20260101000000 20260201000000 20260301000000
check "unreleased: applied" "20260401000000" "$(ran)"
contains "unreleased: logged as unreleased" "${D} (unreleased, from checkout)" "$OUT"
check "unreleased: status" "release 1.1.0 (+1 unreleased migration)" "$(migrations_release_status)"
rm -f "${MIGS:?}/${D}"

# --- a retired file is applied from its tag -------------------------------
_build_repo
g rm -q "supabase/migrations/${A}"; g commit -qm "retire A"
_run 20260201000000 20260301000000
check "retired: succeeds" "0" "$RC"
check "retired: applies A from the tag" "20260101000000" "$(ran)"
contains "retired: logged as from v1.0.0" "${A} (from v1.0.0)" "$OUT"
_run
check "retired, fresh: every version, in order" "20260101000000,20260201000000,20260301000000" "$(ran)"
_run 20260101000000 20260201000000 20260301000000
check "retired, up to date: nothing applied" "" "$(ran)"

# --- a released file edited in the checkout: nothing applied --------------
_build_repo
printf -- '-- edited\n' >>"${MIGS}/${C}"
_run 20260101000000
check "edited checkout: fails" "1" "$RC"
check "edited checkout: nothing applied" "" "$(ran)"
contains "edited checkout: names the file" "${C} was released in v1.1.0 but differs" "$OUT"
# An edit to a file already applied isn't this run's concern.
_run 20260101000000 20260201000000 20260301000000
check "edited but applied: succeeds" "0" "$RC"

# --- a retired file whose tag doesn't match the ledger: nothing applied ---
_build_repo
g rm -q "supabase/migrations/${A}"; g commit -qm "retire A"
jq --arg f "$A" '(.releases[].migrations[] | select(.file == $f) | .blob) = "0000000000000000000000000000000000000000"' \
    "${APP_DIR}/supabase/releases.json" >"${T}/l.json" && mv "${T}/l.json" "${APP_DIR}/supabase/releases.json"
_run 20260201000000
check "tag mismatch: fails" "1" "$RC"
check "tag mismatch: nothing applied (not even C)" "" "$(ran)"
contains "tag mismatch: names the file" "${A} at v1.0.0 does not match" "$OUT"

# --- a missing tag: nothing applied ---------------------------------------
_build_repo
g rm -q "supabase/migrations/${A}"; g commit -qm "retire A"
g tag -d v1.0.0 >/dev/null
_run 20260201000000
check "missing tag: fails" "1" "$RC"
check "missing tag: nothing applied" "" "$(ran)"
contains "missing tag: says so" "the tag v1.0.0 is missing" "$OUT"

# --- an unknown format: refuses and suggests self-update ------------------
_build_repo
jq '.format = 2' "${APP_DIR}/supabase/releases.json" >"${T}/l.json" && mv "${T}/l.json" "${APP_DIR}/supabase/releases.json"
_run
check "format 2: fails" "1" "$RC"
check "format 2: nothing applied" "" "$(ran)"
contains "format 2: suggests self-update" "sentinel-ops self-update" "$OUT"
contains "format 2: status says unreadable" "unknown" "$(migrations_release_status)"

# --- a baseline: this installer refuses rather than running it ------------
_build_repo
jq '.releases[-1].baseline = {"file":"x","version":"1","covers_through":"1.0.0","fingerprint":"f"}' \
    "${APP_DIR}/supabase/releases.json" >"${T}/l.json" && mv "${T}/l.json" "${APP_DIR}/supabase/releases.json"
_run
check "baseline: fails" "1" "$RC"
check "baseline: nothing applied" "" "$(ran)"
contains "baseline: suggests self-update" "sentinel-ops self-update" "$OUT"

# --- an empty ledger (the app before its first release) -------------------
_build_repo
printf '{"format":1,"releases":[]}\n' >"${APP_DIR}/supabase/releases.json"
_run 20260101000000
check "empty ledger: applies like before" "20260201000000,20260301000000" "$(ran)"
check "empty ledger: status" "no release recorded in supabase/releases.json yet" "$(migrations_release_status)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
rm -rf "$T"
[[ $fail -eq 0 ]]
