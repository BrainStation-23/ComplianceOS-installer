#!/usr/bin/env bash
# lib/commands/repair.sh - validate supabase/.env for known-mechanical
# mistakes (CRLF, stray whitespace around "=", duplicate keys, a trailing
# slash on a public URL), auto-fix them, re-wire Azure AD if it drifted back
# to upstream's broken default, re-apply the database grant backup restore
# needs, and restart what needs it. A container has
# already loaded its environment; editing the file alone changes nothing
# until it is recreated.
# shellcheck shell=bash

_repair_check() {
    section "supabase/.env"
    local issues
    issues="$(env_lint "${SUPABASE_DIR}/.env")"
    if [[ -z "$issues" ]]; then
        status_line "Status" "ok" "No known problems found"
    else
        status_line "Status" "warn" "Problems found"
        while IFS= read -r line; do
            printf '  - %s\n' "$line"
        done <<<"$issues"
        printf '\nRun `sentinel-ops repair apply` to fix these and restart the affected services.\n'
    fi

    # An update killed while migrating leaves its background jobs paused (#33).
    section "Background jobs"
    if [[ -s "$(_cron_paused_file)" ]]; then
        status_line "Status" "warn" "Paused by an interrupted update (job ids: $(_cron_paused_ids))"
        printf '\nRun `sentinel-ops repair apply` (or the next update) to resume them.\n'
    else
        status_line "Status" "ok" "None left paused by an update"
    fi
    _repair_check_storage
    _repair_check_container_logs
    _repair_check_database
    _repair_check_db_tuning
    return 0
}

# Without the overlay, Postgres runs with the image's laptop-sized defaults.
_repair_check_db_tuning() {
    section "Database sizing"
    if ! db_tuning_enabled; then
        status_line "Sizing" "warn" "Off (DB_TUNING=${DB_TUNING})"
        return 0
    fi
    if ! db_tuning_overlay_registered; then
        status_line "Sizing" "warn" "Overlay missing; Postgres runs with the image defaults. Run: sentinel-ops repair apply"
        return 0
    fi
    status_line "Overlay" "ok" "$(db_tuning_summary)"
    if _db_container >/dev/null 2>&1; then
        db_tuning_status
    else
        status_line "Running" "warn" "Database container not running; not checked"
    fi
}

# Without the overlay, the Supabase containers' logs grow without limit.
_repair_check_container_logs() {
    section "Container logs"
    if container_logs_overlay_registered; then
        status_line "Size limit" "ok" "Overlay registered ($(container_log_max_files) x $(container_log_max_size) per service)"
    else
        status_line "Size limit" "warn" "Overlay missing; Supabase container logs grow without limit. Run: sentinel-ops repair apply"
    fi
}

# Without the overlay, Storage is back on upstream's 50 MiB upload limit.
_repair_check_storage() {
    section "Storage"
    if storage_overlay_registered; then
        status_line "Upload limit" "ok" "Overlay registered ($(human_bytes "$(storage_file_size_limit)"))"
    else
        status_line "Upload limit" "warn" "Overlay missing; uploads are capped at 50 MiB. Run: sentinel-ops repair apply"
    fi
}

# Backup restore inside the application needs the migration role to be allowed
# to set session_replication_role; see db_ensure_replication_role_grant.
_repair_check_database() {
    section "Database"
    if ! _db_container >/dev/null 2>&1; then
        status_line "Restore grant" "warn" "Database container not running; not checked"
        return 0
    fi
    case "$(db_replication_role_status 2>/dev/null)" in
        true)        status_line "Restore grant" "ok"   "$(_db_user) may set session_replication_role" ;;
        false)       status_line "Restore grant" "warn" "Missing; backup restore will fail. Run: sentinel-ops repair apply" ;;
        unsupported) status_line "Restore grant" "warn" "PostgreSQL older than 15; backup restore will fail" ;;
        *)           status_line "Restore grant" "warn" "Could not be checked" ;;
    esac
    _status_release
}

_repair_apply() {
    local env_file="${SUPABASE_DIR}/.env"
    local changed="false"

    # Background jobs an interrupted update left paused (#33).
    if [[ -s "$(_cron_paused_file)" ]]; then
        cron_jobs_resume_paused || log_warn "Background jobs are still paused; is the database running?"
    fi

    if env_repair_file "$env_file"; then
        changed="true"
        log_ok "Fixed formatting/value problems in supabase/.env (backup saved alongside it)"
    else
        log_ok "supabase/.env: no known problems found"
    fi

    if [[ "$ENABLE_AZURE_AD" == "true" ]]; then
        local compose="${SUPABASE_DIR}/docker-compose.yml"
        local before
        before="$(cat "$compose" 2>/dev/null || true)"
        azure_patch_compose || log_warn "Azure AD wiring could not be re-applied; see the warning above."
        if [[ -f "$compose" && "$before" != "$(cat "$compose")" ]]; then
            changed="true"
            log_ok "Re-wired Azure AD sign-in in docker-compose.yml"
        fi
    fi

    # The same drift for auth hardening: a reset COMPOSE_FILE silently drops the
    # overlay, and a hand-edited installer.env needs applying.
    local before_hardening
    before_hardening="$(_hardening_fingerprint)"
    hardening_apply_config >/dev/null || log_warn "The auth hardening configuration could not be re-applied."
    if [[ "$before_hardening" != "$(_hardening_fingerprint)" ]]; then
        changed="true"
        log_ok "Re-applied the auth hardening configuration"
    fi

    # An installation that predates the storage overlay, or whose COMPOSE_FILE
    # was reset, is back on upstream's 50 MiB upload limit. Only storage reads
    # it, so only storage needs recreating.
    local before_storage restart_storage="false"
    before_storage="$(_storage_fingerprint)"
    storage_apply_config >/dev/null || log_warn "The storage upload limit could not be re-applied."
    if [[ "$before_storage" != "$(_storage_fingerprint)" ]]; then
        restart_storage="true"
        log_ok "Re-applied the storage upload limit ($(human_bytes "$(storage_file_size_limit)"))"
    fi

    # An installation that predates the origin list, a reset COMPOSE_FILE or a
    # hand-edited CORS_EXTRA_ORIGINS. Only the gateway reads it.
    local before_cors restart_gateway="false"
    before_cors="$(_cors_fingerprint)"
    cors_apply_config || log_warn "The gateway's allowed origins could not be re-applied."
    if [[ "$before_cors" != "$(_cors_fingerprint)" ]]; then
        restart_gateway="true"
        log_ok "Re-applied the gateway's allowed origins"
    fi

    # Where Logflare stores its logs: a reset COMPOSE_FILE drops the backend
    # overlay and silently sends the logs back to this server. Only while
    # Logflare is on - the overlay cannot be listed without upstream's.
    local before_backend restart_stack="false"
    if [[ "$ENABLE_LOGFLARE" == "true" ]] && logflare_overlay_registered; then
        before_backend="$(env_get "$env_file" COMPOSE_FILE 2>/dev/null || true)|$(cat "$(_logflare_backend_overlay_path)" 2>/dev/null || true)"
        logflare_apply_backend || log_warn "The Logflare log storage could not be re-applied."
        if [[ "$before_backend" != "$(env_get "$env_file" COMPOSE_FILE 2>/dev/null || true)|$(cat "$(_logflare_backend_overlay_path)" 2>/dev/null || true)" ]]; then
            restart_stack="true"
            log_ok "Re-applied the Logflare log storage ($(logflare_backend))"
        fi
    fi
    logflare_retention_sync >/dev/null || log_warn "The Logflare retention timer could not be installed."

    # Logging is part of a container's definition, so it takes recreating the
    # containers - `up -d` recreates only those whose logging changed.
    local before_logs
    before_logs="$(_container_logs_fingerprint)"
    container_logs_apply_config >/dev/null || log_warn "The container log limits could not be re-applied."
    if [[ "$before_logs" != "$(_container_logs_fingerprint)" ]]; then
        restart_stack="true"
        log_ok "Re-applied the container log limits ($(container_log_max_files) x $(container_log_max_size) per service)"
    fi

    # An installation that predates the sizing overlay, a reset COMPOSE_FILE or
    # a resized host. Only Postgres and PostgREST read it; Postgres restarts
    # once and keeps its data (it is on a volume).
    local before_tuning restart_db="false"
    before_tuning="$(_db_tuning_fingerprint)"
    db_tuning_apply_config >/dev/null || log_warn "The database sizing could not be re-applied."
    if [[ "$before_tuning" != "$(_db_tuning_fingerprint)" ]]; then
        restart_db="true"
        log_ok "Re-applied the database sizing ($(db_tuning_summary))"
    elif db_tuning_enabled && _db_container >/dev/null 2>&1 && ! db_tuning_live_matches; then
        # The overlay is right but Postgres never restarted onto it.
        restart_db="true"
    fi

    # A database grant takes effect immediately; it needs no restart.
    if _db_container >/dev/null 2>&1; then
        db_ensure_replication_role_grant || true
    else
        log_warn "The database container is not running; skipped the backup restore grant."
    fi

    # Recreating the stack also recreates storage with its new limit.
    if [[ "$restart_stack" == "true" ]]; then
        log_info "Recreating the Supabase containers so the log limits take effect..."
        if supabase_restart && supabase_health_check 180; then
            log_ok "Supabase recreated with the container log limits"
        else
            log_warn "Supabase is not fully healthy after recreating it; check: sentinel-ops status"
        fi
    else
        if [[ "$restart_storage" == "true" ]]; then
            if storage_restart; then
                log_ok "Storage restarted with the new upload limit"
            else
                log_warn "Could not restart storage automatically; restart Supabase manually: sentinel-ops update supabase"
            fi
        fi
        if [[ "$restart_gateway" == "true" ]]; then
            if cors_restart; then
                log_ok "Gateway restarted with the new allowed origins"
            else
                log_warn "Could not restart the gateway automatically; restart Supabase manually: sentinel-ops update supabase"
            fi
        fi
        if [[ "$restart_db" == "true" ]]; then
            log_info "Recreating Postgres and PostgREST with the new sizing (Postgres restarts once)..."
            if db_tuning_restart && supabase_health_check 180; then
                log_ok "Postgres and PostgREST recreated with the new sizing"
            else
                log_warn "Supabase is not fully healthy after recreating Postgres; check: sentinel-ops status"
            fi
        fi
    fi

    if [[ "$changed" != "true" ]]; then
        [[ "$restart_storage" == "true" || "$restart_stack" == "true" || "$restart_db" == "true" || "$restart_gateway" == "true" ]] || log_info "Nothing to restart."
        return 0
    fi

    log_info "Restarting the services that read supabase/.env so the fixes take effect..."
    if run_logged "restart gateway/auth" bash -c \
            "$(_supabase_compose_cmd) up -d --force-recreate $(supabase_gateway_service) auth"; then
        wait_for 60 5 supabase_check_auth && log_ok "Auth healthy" \
            || log_warn "Auth did not answer its health check; check: sentinel-ops logs supabase"
    else
        log_warn "Could not restart automatically; restart Supabase manually: sentinel-ops update supabase"
    fi
    return 0
}

cmd_repair() {
    require_root repair
    installation_exists || die "No installation found at ${INSTALL_DIR}."
    config_load || true
    detect_compose >/dev/null 2>&1 || true
    supabase_installed || die "Supabase is not installed at ${SUPABASE_DIR}."

    banner "Repair"
    printf '\n'

    case "${1:-check}" in
        check) _repair_check ;;
        apply) _repair_apply ;;
        *)
            log_error "Unknown repair subcommand: $1"
            printf 'Valid: check, apply\n'
            return 2
            ;;
    esac
}
