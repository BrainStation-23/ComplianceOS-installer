#!/usr/bin/env bash
# lib/commands/smtp.sh - configure Auth SMTP / email autoconfirm after install.
# shellcheck shell=bash

_smtp_status() {
    section "Auth email (SMTP)"
    smtp_status_lines
    return 0
}

_smtp_restart_auth() {
    log_info "Recreating the auth service so it reloads supabase/.env..."
    if run_logged "restart auth" bash -c "$(_supabase_compose_cmd) up -d --force-recreate auth"; then
        wait_for 60 5 supabase_check_auth && log_ok "Auth service healthy" \
            || log_warn "Auth did not answer its health check after restarting; check: sentinel-ops logs supabase"
    else
        log_error "Could not recreate the auth service."
        return 1
    fi
    return 0
}

_smtp_enable() {
    # Force the SMTP path in the prompt (operator asked for enable).
    section "Auth email (SMTP)"
    printf 'Signup, password recovery and invites need outbound email.\n\n'
    ENABLE_SMTP="true"
    prompt_default SMTP_HOST         "SMTP host" "$SMTP_HOST"
    prompt_default SMTP_PORT         "SMTP port" "${SMTP_PORT:-587}"
    prompt_default SMTP_USER         "SMTP user" "$SMTP_USER"
    prompt_secret  SMTP_PASS         "SMTP password / API key" ""
    prompt_default SMTP_ADMIN_EMAIL  "From address (SMTP_ADMIN_EMAIL)" "$SMTP_ADMIN_EMAIL"
    prompt_default SMTP_SENDER_NAME  "Sender display name" "${SMTP_SENDER_NAME:-Sentinel Ops}"

    if [[ -z "$SMTP_HOST" || -z "$SMTP_USER" || -z "$SMTP_PASS" || -z "$SMTP_ADMIN_EMAIL" ]]; then
        log_error "SMTP host, user, password and from-address are all required."
        return 1
    fi
    ENABLE_EMAIL_AUTOCONFIRM="false"

    config_save
    smtp_apply_config || die "Could not write the SMTP configuration."
    _smtp_restart_auth || return 1

    printf '\n'
    log_ok "SMTP enabled for Auth emails."
    _smtp_status
    return 0
}

_smtp_disable() {
    ENABLE_SMTP="false"
    if confirm "Enable email autoconfirm now (recommended without SMTP)?" y; then
        ENABLE_EMAIL_AUTOCONFIRM="true"
    else
        ENABLE_EMAIL_AUTOCONFIRM="false"
        log_warn "Autoconfirm left off: signup/recovery will fail until SMTP is configured again."
    fi
    config_save
    smtp_apply_config || die "Could not update the email configuration."
    _smtp_restart_auth || return 1
    log_ok "Real SMTP disabled."
    _smtp_status
    return 0
}

_smtp_autoconfirm() {
    local want="${1:-}"
    case "$want" in
        on|true|enable)
            ENABLE_EMAIL_AUTOCONFIRM="true"
            ;;
        off|false|disable)
            ENABLE_EMAIL_AUTOCONFIRM="false"
            if ! smtp_enabled; then
                log_warn "Autoconfirm off and SMTP is not configured - Auth emails will fail."
            fi
            ;;
        *)
            log_error "Usage: sentinel-ops smtp autoconfirm on|off"
            return 2
            ;;
    esac
    config_save
    smtp_apply_config || die "Could not update ENABLE_EMAIL_AUTOCONFIRM."
    _smtp_restart_auth || return 1
    log_ok "Email autoconfirm is now ${ENABLE_EMAIL_AUTOCONFIRM}."
    return 0
}

cmd_smtp() {
    require_root smtp
    installation_exists || die "No installation found at ${INSTALL_DIR}."
    config_load || true
    detect_compose >/dev/null 2>&1 || true
    supabase_installed || die "Supabase is not installed at ${SUPABASE_DIR}."

    banner "Auth email (SMTP)"
    printf '\n'

    case "${1:-status}" in
        status)      _smtp_status ;;
        enable)      _smtp_enable ;;
        disable)     _smtp_disable ;;
        autoconfirm) _smtp_autoconfirm "${2:-}" ;;
        *)
            log_error "Unknown smtp subcommand: $1"
            printf 'Valid: status, enable, disable, autoconfirm on|off\n'
            return 2
            ;;
    esac
}
