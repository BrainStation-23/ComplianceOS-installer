#!/usr/bin/env bash
# lib/commands/seed.sh - fill a demo or QA server with the app's demo data (#31).
#
#   sentinel-ops seed demo [--devices N] [--admin-email E] [--yes]
#
# The SQL belongs to the application repository (supabase/seeds/demo/, app repo
# sentinel-ops#799); this file only runs it, the way the app's own
# scripts/seed-demo.sh does: the numbered files in filename order, the fixtures
# as settings, in one transaction with ON_ERROR_STOP. Nothing is copied or
# embedded here.
#
# It never runs by itself. Only two paths reach seed_demo_run: this command and
# `install --with-demo-data` on a fresh install (tests/test_seed.sh checks the
# call sites). The database refuses as well: 000_guard.sql rolls everything back
# unless sentinel.seed_confirm is set and no real user or agent exists.
# shellcheck shell=bash

SEED_DEMO_DEFAULT_DEVICES=25
SEED_DEMO_MAX_DEVICES=2000
SEED_DEMO_DEFAULT_ADMIN="admin@sentinel.local"

_seed_demo_dir() { printf '%s/supabase/seeds/demo' "$APP_DIR"; }

# A random password for the seeded console users, with every character class
# a password policy can require (lib/hardening.sh) and well over its length.
_seed_generate_password() {
    printf 'Demo-%s-%s-9!' "$(random_token 8)" "$(random_token 4 | tr 'a-f' 'A-F')"
}

# The settings the seed SQL reads, then every numbered file in order. Printed
# to stdout and piped straight into psql: the password never touches disk.
#
#   _seed_demo_sql <devices> <admin email> <admin password>
_seed_demo_sql() {
    local devices="$1" email="$2" password="$3" dir fx name f
    dir="$(_seed_demo_dir)"
    printf "SET sentinel.seed_confirm = 'demo';\n"
    printf "SET sentinel.seed_devices = '%s';\n" "$devices"
    printf "SET sentinel.seed_admin_email = '%s';\n" "$(_sql_quote "$email")"
    printf "SET sentinel.seed_admin_password = '%s';\n" "$(_sql_quote "$password")"
    printf "SET client_min_messages = warning;\n"
    # The fixtures, as settings the SQL reads: psql runs in the database
    # container, where the checkout's files are not.
    for fx in "$dir"/fixtures/*.json; do
        [[ -f "$fx" ]] || continue
        name="$(basename "$fx" .json)"; name="${name//-/_}"
        printf "SELECT set_config('sentinel.fx_%s', \$fx\$%s\$fx\$, false) \\\\g /dev/null\n" "$name" "$(cat "$fx")"
    done
    while IFS= read -r f; do
        printf '\\echo seeding %s\n' "$(basename "$f")"
        cat "$f"
        printf '\n'
    done < <(find "$dir" -maxdepth 1 -name '[0-9][0-9][0-9]_*.sql' -type f | LC_ALL=C sort)
}

# Everything that must hold before the seed runs. Prints why not and fails.
_seed_demo_preflight() {
    local dir pending
    dir="$(_seed_demo_dir)"
    if ! compgen -G "${dir}/[0-9][0-9][0-9]_*.sql" >/dev/null; then
        log_error "This checkout has no demo seed (${dir} is missing or empty)."
        log_error "The branch deployed here (${APP_BRANCH:-unknown}) predates it; deploy a newer one first."
        return 1
    fi
    _db_container >/dev/null || return 1
    if ! pending="$(migrations_pending)"; then
        log_error "Could not read which migrations are applied. Nothing was seeded."
        return 1
    fi
    if [[ -n "$pending" ]]; then
        log_error "$(grep -c . <<<"$pending") migration(s) are not applied yet; the seed targets the latest schema."
        log_error "Apply them first: sentinel-ops update app"
        return 1
    fi
    return 0
}

# The operator types this server's hostname. --yes skips it only without a
# terminal (automation), and that is logged.
_seed_demo_confirm() {
    local assume_yes="$1" host answer
    host="$(hostname 2>/dev/null || uname -n)"
    if [[ ! -t 0 ]]; then
        if [[ "$assume_yes" == "true" ]]; then
            log_warn "Seeding ${host} without confirmation (--yes, no terminal)."
            return 0
        fi
        log_error "No terminal to confirm on. Run it interactively, or pass --yes from automation."
        return 1
    fi
    printf '\n%sThis fills %s with fake demo users, devices and alerts.%s\n' "$C_BOLD" "$host" "$C_RESET"
    printf 'They cannot be removed afterwards: only rebuilding the server does that.\n'
    printf 'Type the hostname (%s) to continue: ' "$host"
    IFS= read -r answer || answer=""
    if [[ "$answer" != "$host" ]]; then
        log_error "That is not this server's hostname. Nothing was seeded."
        return 1
    fi
    return 0
}

_seed_demo_marker() {
    db_query "SELECT config->>'${1}' FROM public.app_settings WHERE key = 'demo_seed';" 2>/dev/null | tr -d '\r'
}

# Run the seed. Confirmation is the caller's job.
#
#   seed_demo_run <devices> <admin email>
seed_demo_run() {
    local devices="$1" email="$2" password out rc=0 rerun="" version count refusal
    _seed_demo_preflight || return 1

    # The seed's inserts never overwrite: a second run keeps the passwords
    # and the admin email of the first one.
    [[ -n "$(_seed_demo_marker version)" ]] && rerun=1

    password="$(_seed_generate_password)"
    log_info "Seeding demo data (${devices} devices, admin ${email})..."
    out="$(_seed_demo_sql "$devices" "$email" "$password" \
            | db_psql -X -q --single-transaction 2>&1)" || rc=$?
    if [[ -n "${SO_LOG_FILE:-}" ]]; then
        printf '%s\n' "$out" >>"$SO_LOG_FILE" 2>/dev/null || true
    fi
    if (( rc != 0 )); then
        refusal="$(sed -n 's/^.*ERROR: *\(demo seed refused: .*\)$/\1/p' <<<"$out" | head -n 1)"
        if [[ -n "$refusal" ]]; then
            log_error "The database refused: ${refusal#demo seed refused: }"
            log_error "Nothing was changed. Seed only a fresh server."
        else
            log_error "The demo seed failed (exit ${rc}); nothing was changed."
            printf '%s\n' "$out" | tail -n 20 >&2
        fi
        return 1
    fi

    version="$(_seed_demo_marker version)"
    count="$(_seed_demo_marker device_count)"
    state_set DEMO_SEED_AT      "$(date -Is 2>/dev/null || date)"
    state_set DEMO_SEED_DEVICES "${count:-$devices}"
    state_set DEMO_SEED_VERSION "${version:-unknown}"
    log_ok "Demo data is in: ${count:-$devices} devices (seed version ${version:-unknown})."

    printf '\n'
    if [[ -n "$rerun" ]]; then
        printf 'This server was seeded before: the console users and their password are unchanged.\n'
    else
        state_set DEMO_SEED_ADMIN "$email"
        # Shown once and stored nowhere: not in the log, not in state.
        printf 'Sign in at %s as:\n' "${SITE_URL:-the console}"
        printf '  %s%s%s (super administrator), operator@sentinel.local, viewer@sentinel.local\n' "$C_BOLD" "$email" "$C_RESET"
        printf '  Password for all three: %s%s%s\n' "$C_BOLD" "$password" "$C_RESET"
        printf 'It is not shown again or stored anywhere. Note it now.\n'
    fi
    printf '\n'
    return 0
}

# `sentinel-ops status`: one line when this server holds demo data.
seed_demo_status_line() {
    local at
    at="$(state_get DEMO_SEED_AT '')"
    [[ -n "$at" ]] || return 0
    status_line "Demo data" "warn" \
        "seeded ${at} ($(state_get DEMO_SEED_DEVICES '?') devices, seed version $(state_get DEMO_SEED_VERSION '?'))"
}

_seed_usage() {
    cat <<'USAGE'
Usage: sentinel-ops seed demo [--devices N] [--admin-email E] [--yes]

Fill this server with the application's demo data: fake users, devices,
alerts and history. Only on a server with no real users or agents; the data
cannot be removed afterwards (rebuild the server).

  --devices N        Number of devices, 1-2000 (default 25)
  --admin-email E    The super administrator's email (default admin@sentinel.local)
  --yes              Skip typing the hostname; only without a terminal
USAGE
}

cmd_seed() {
    local what="${1:-}"
    case "$what" in
        demo) shift ;;
        help|-h|--help) _seed_usage; return 0 ;;
        "") _seed_usage; return 2 ;;
        *) log_error "Unknown seed: ${what}"; _seed_usage; return 2 ;;
    esac

    local devices="$SEED_DEMO_DEFAULT_DEVICES" email="$SEED_DEMO_DEFAULT_ADMIN"
    local assume_yes="${SO_ASSUME_YES:-false}"
    while (( $# )); do
        case "$1" in
            --devices)       devices="${2:-}"; shift 2 || shift ;;
            --devices=*)     devices="${1#*=}"; shift ;;
            --admin-email)   email="${2:-}"; shift 2 || shift ;;
            --admin-email=*) email="${1#*=}"; shift ;;
            -y|--yes)        assume_yes="true"; shift ;;
            -h|--help)       _seed_usage; return 0 ;;
            *) log_error "Unknown option: $1"; _seed_usage; return 2 ;;
        esac
    done
    if ! [[ "$devices" =~ ^[0-9]+$ ]] || (( 10#$devices < 1 || 10#$devices > SEED_DEMO_MAX_DEVICES )); then
        log_error "--devices must be a number from 1 to ${SEED_DEMO_MAX_DEVICES}."
        return 2
    fi
    devices="$((10#$devices))"
    if ! [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then
        log_error "--admin-email is not an email address: ${email}"
        return 2
    fi

    require_root seed demo
    installation_exists || die "No installation found at ${INSTALL_DIR}."
    config_load || true
    detect_compose >/dev/null 2>&1 || true

    _seed_demo_confirm "$assume_yes" || return 1
    seed_demo_run "$devices" "$email"
}
