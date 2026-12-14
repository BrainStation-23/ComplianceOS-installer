#!/usr/bin/env bash
# sentinel-ops seed demo (#31): the SQL it sends, its refusals, what it prints
# and records, the pending-migration check, and that nothing but `seed demo`
# and `install --with-demo-data` can reach it.
#
# psql and the database queries are shell functions; no Docker needed.
set -uo pipefail

ROOT="${1:-$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "${ROOT}/lib/common.sh"
source "${ROOT}/lib/config.sh"
source "${ROOT}/lib/database.sh"
source "${ROOT}/lib/commands/seed.sh"
source "${ROOT}/lib/commands/install.sh"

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
lacks() {  # lacks <desc> <needle> <haystack>
    if [[ "$3" != *"$2"* ]]; then
        printf 'PASS  %s\n' "$1"; pass=$((pass+1))
    else
        printf 'FAIL  %s\n        expected not to contain: [%s]\n        actual: [%s]\n' "$1" "$2" "$3"
        fail=$((fail+1))
    fi
}

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
APP_DIR="${T}/app"; STATE_DIR="${T}/state"; STATE_FILE="${STATE_DIR}/state.env"
SO_LOG_FILE="${T}/installer.log"; : >"$SO_LOG_FILE"
SITE_URL="https://demo.example"; APP_BRANCH="dev"
SEEDS="${APP_DIR}/supabase/seeds/demo"; MIGS="${APP_DIR}/supabase/migrations"
mkdir -p "${SEEDS}/fixtures" "$MIGS"

# --- Fakes ------------------------------------------------------------------------
SENT="${T}/sent.sql"        # what psql received
PSQL_OUT=""; PSQL_RC=0
MARKER="${T}/marker"        # app_settings demo_seed: "<version> <device_count>"
RECORDED=""                 # schema_migrations versions

_db_container() { printf 'cid'; }
db_psql() { cat >"$SENT"; printf '%s\n' "$PSQL_OUT"; return "$PSQL_RC"; }
db_query() {
    case "$1" in
        *"->>'version'"*)      [[ -f "$MARKER" ]] && cut -d' ' -f1 "$MARKER" ;;
        *"->>'device_count'"*) [[ -f "$MARKER" ]] && cut -d' ' -f2 "$MARKER" ;;
    esac
}
_migrations_recorded_versions() { printf '%s\n' "$RECORDED"; }

reset_state() { rm -rf "$STATE_DIR"; : >"$SO_LOG_FILE"; }

# --- The SQL sent to psql -------------------------------------------------------------
printf -- '-- guard\n' >"${SEEDS}/000_guard.sql"
printf -- '-- devices\n' >"${SEEDS}/020_devices.sql"
printf -- '-- identities\n' >"${SEEDS}/010_identities.sql"
printf -- '-- touch\n' >"${SEEDS}/touch.sql"
printf '# readme\n' >"${SEEDS}/README.md"
printf '{"os":"windows"}\n' >"${SEEDS}/fixtures/inventory-windows.json"

sql="$(_seed_demo_sql 40 "o'brien@example.com" 'Pw-1!')"
first="$(head -n 1 <<<"$sql")"
check   "the confirmation comes first"          "SET sentinel.seed_confirm = 'demo';" "$first"
contains "the device count is set"              "SET sentinel.seed_devices = '40';" "$sql"
contains "the admin email is quoted for SQL"    "SET sentinel.seed_admin_email = 'o''brien@example.com';" "$sql"
contains "the password is set"                  "SET sentinel.seed_admin_password = 'Pw-1!';" "$sql"
contains "a fixture becomes a setting, - as _"  "set_config('sentinel.fx_inventory_windows', \$fx\${\"os\":\"windows\"}" "$sql"
contains "the fixture's output is discarded"    '$fx$, false) \g /dev/null' "$sql"
check   "numbered files run in filename order"  "-- guard|-- identities|-- devices" \
        "$(grep -E '^-- (guard|identities|devices|touch)$' <<<"$sql" | paste -sd'|')"
lacks   "touch.sql is not part of a seed"       "-- touch" "$sql"
lacks   "the README is not sent"                "# readme" "$sql"

# --- Pending migrations ---------------------------------------------------------------
mig() { printf 'select 1;\n' >"${MIGS}/$1"; }
mig 20260101000000_a.sql; mig 20260201000000_b.sql
RECORDED=$'20260101000000\n20260201000000'
check "no ledger: nothing pending when every file is recorded" "" "$(migrations_pending)"
RECORDED="20260101000000"
check "no ledger: an unrecorded file is pending" "20260201000000" "$(migrations_pending)"

# A ledger whose baseline (v1.1.0) covers release 1.0.0 (a, b): a server built
# from the baseline records only the baseline and later versions.
mig 20260301000000_c.sql
cat >"${APP_DIR}/supabase/releases.json" <<'JSON'
{"format":1,"releases":[
 {"version":"1.0.0","tag":"v1.0.0","baseline":null,"migrations":[
   {"version":"20260101000000","file":"20260101000000_a.sql","blob":"x"},
   {"version":"20260201000000","file":"20260201000000_b.sql","blob":"x"}]},
 {"version":"1.1.0","tag":"v1.1.0","migrations":[
   {"version":"20260301000000","file":"20260301000000_c.sql","blob":"x"}],
  "baseline":{"file":"20260201000001_baseline.sql","version":"20260201000001","covers_through":"1.0.0","fingerprint":"f"}}]}
JSON
RECORDED=$'20260201000001\n20260301000000'
check "ledger: versions a recorded baseline covers are not pending" "" "$(migrations_pending)"
RECORDED=$'20260101000000\n20260201000000'
check "ledger: an unrecorded release and its baseline are pending" \
      "20260201000001,20260301000000" "$(migrations_pending | paste -sd,)"
_migrations_recorded_versions() { return 1; }
if migrations_pending >/dev/null 2>&1; then r=ok; else r=failed; fi
check "an unreadable database fails the check" "failed" "$r"
_migrations_recorded_versions() { printf '%s\n' "$RECORDED"; }
RECORDED=$'20260201000001\n20260301000000'

# --- seed_demo_run ----------------------------------------------------------------------
run() {  # run <devices> <email>; sets OUT and RC
    RC=0; rm -f "$SENT"
    OUT="$(seed_demo_run "$@" 2>&1)" || RC=$?
}

reset_state; rm -f "$MARKER"; PSQL_RC=0; PSQL_OUT="seeding 000_guard.sql"
# The marker appears once the seed has run (psql runs in a pipeline subshell).
db_psql() { cat >"$SENT"; printf '%s\n' "$PSQL_OUT"; printf '1 40\n' >"$MARKER"; return "$PSQL_RC"; }
run 40 admin@example.com
password="$(sed -n 's/^.*Password for all three: \([^[:space:]]*\).*$/\1/p' <<<"$OUT" | sed 's/\x1b\[[0-9;]*m//g')"
check   "a fresh seed succeeds"                    "0" "$RC"
contains "it prints the admin to sign in as"       "admin@example.com" "$OUT"
check   "the password has every character class"   "yes" \
        "$([[ ${#password} -ge 20 && "$password" =~ [a-z] && "$password" =~ [A-Z] && "$password" =~ [0-9] && "$password" =~ [^a-zA-Z0-9] ]] && echo yes || echo no)"
contains "psql got that password"                  "seed_admin_password = '${password}'" "$(cat "$SENT")"
lacks   "the password is not in the log"           "$password" "$(cat "$SO_LOG_FILE")"
lacks   "the password is not in state"             "$password" "$(cat "$STATE_FILE")"
check   "state records the device count"           "40" "$(state_get DEMO_SEED_DEVICES)"
check   "state records the seed version"           "1" "$(state_get DEMO_SEED_VERSION)"
check   "state records the time"                   "yes" "$([[ -n "$(state_get DEMO_SEED_AT)" ]] && echo yes || echo no)"
contains "status shows the server holds demo data" "40 devices, seed version 1" "$(seed_demo_status_line)"

# A second run: the inserts keep the first run's password, so none is printed.
reset_state
run 40 admin@example.com
check   "a re-run succeeds"                        "0" "$RC"
lacks   "a re-run prints no password"              "Password for all three" "$OUT"
contains "a re-run says the users are unchanged"   "unchanged" "$OUT"

# The guard refuses: non-zero, its reason shown, nothing recorded.
reset_state; rm -f "$MARKER"; PSQL_RC=3
db_psql() { cat >"$SENT"; printf '%s\n' "$PSQL_OUT"; return "$PSQL_RC"; }
PSQL_OUT='psql:<stdin>:40: ERROR:  demo seed refused: this database already has 2 real user profile(s). Seed only an empty database (supabase db reset first).
CONTEXT:  PL/pgSQL function inline_code_block line 12 at RAISE'
run 40 admin@example.com
check   "a refusal fails"                          "1" "$RC"
contains "the guard's reason is shown"             "this database already has 2 real user profile(s)" "$OUT"
lacks   "a refusal prints no password"             "Password for all three" "$OUT"
check   "a refusal records nothing"                "" "$(state_get DEMO_SEED_AT)"

# Any other failure shows psql's output.
reset_state; PSQL_OUT='ERROR:  function public.compliance_tick(integer) does not exist'
run 40 admin@example.com
check   "a failed seed fails"                      "1" "$RC"
contains "psql's error is shown"                   "compliance_tick" "$OUT"
PSQL_RC=0; PSQL_OUT=""

# Refused before psql runs.
RECORDED="20260201000001"
run 40 admin@example.com
check   "pending migrations: refused"              "1" "$RC"
contains "pending migrations: says to update"      "sentinel-ops update app" "$OUT"
check   "pending migrations: psql never ran"       "no" "$([[ -f "$SENT" ]] && echo yes || echo no)"
RECORDED=$'20260201000001\n20260301000000'

mv "$SEEDS" "${SEEDS}.off"
run 40 admin@example.com
check   "no seed in the checkout: refused"         "1" "$RC"
contains "no seed in the checkout: says why"       "has no demo seed" "$OUT"
mv "${SEEDS}.off" "$SEEDS"

# --- Confirmation -----------------------------------------------------------------------
if _seed_demo_confirm false </dev/null >/dev/null 2>&1; then r=ok; else r=refused; fi
check "no terminal and no --yes: refused"  "refused" "$r"
: >"$SO_LOG_FILE"
if _seed_demo_confirm true </dev/null >/dev/null 2>&1; then r=ok; else r=refused; fi
check "no terminal with --yes: goes ahead" "ok" "$r"
contains "skipping the confirmation is logged" "without confirmation" "$(cat "$SO_LOG_FILE")"

# --- Arguments --------------------------------------------------------------------------
args_rc() { local rc=0; cmd_seed "$@" >/dev/null 2>&1 </dev/null || rc=$?; printf '%s' "$rc"; }
check "seed with no kind is a usage error"  "2" "$(args_rc)"
check "an unknown seed is a usage error"    "2" "$(args_rc prod)"
check "--devices 0 is refused"              "2" "$(args_rc demo --devices 0)"
check "--devices 2001 is refused"           "2" "$(args_rc demo --devices 2001)"
check "--devices abc is refused"            "2" "$(args_rc demo --devices=abc)"
check "a malformed email is refused"        "2" "$(args_rc demo --admin-email nobody)"
check "an unknown option is refused"        "2" "$(args_rc demo --force)"
check "an unknown install option is refused" "2" "$(rc=0; cmd_install --demo >/dev/null 2>&1 || rc=$?; printf '%s' "$rc")"

# --- Only `seed demo` and `install --with-demo-data` can seed ----------------------------
cd "$ROOT" || exit 1
callers="$(grep -rnE '\b(seed_demo_run|cmd_seed)\b' bin lib install.sh \
           | grep -vE '^lib/commands/seed\.sh:' \
           | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' | cut -d: -f1 | sort -u | paste -sd,)"
check "only the CLI and install call the seed" "bin/sentinel-ops,lib/commands/install.sh" "$callers"
check "install seeds only with --with-demo-data" "yes" \
      "$(awk '/if \[\[ "\$with_demo" == "true" \]\]; then/ { inside = 1 } inside && /seed_demo_run/ { found = 1 } /^    fi$/ { inside = 0 } END { print (found ? "yes" : "no") }' lib/commands/install.sh)"
check "install calls it once" "1" "$(grep -c 'seed_demo_run' lib/commands/install.sh)"
for f in lib/commands/update.sh lib/commands/autoupdate.sh lib/commands/repair.sh lib/commands/branch.sh lib/repair.sh lib/menu.sh lib/database.sh; do
    check "${f} never seeds" "0" "$(grep -cE 'seed_demo|cmd_seed|seeds/demo|seed_confirm' "$f")"
done
check "the menu never offers the demo flag" "0" "$(grep -c 'with-demo-data' lib/menu.sh)"
check "the seed files are read only by seed.sh" "lib/commands/seed.sh" \
      "$(grep -rlE 'seeds/demo|seed_confirm' bin lib install.sh | sort -u | paste -sd,)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
