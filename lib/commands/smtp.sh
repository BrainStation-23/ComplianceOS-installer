#!/usr/bin/env bash
# lib/commands/smtp.sh - configure Auth SMTP / email autoconfirm after install.
# shellcheck shell=bash

_smtp_status() {
    section "Auth email (SMTP)"
    smtp_status_lines
    return 0
}

_smtp_enable() {
    section "Auth email (SMTP)"
    printf 'Signup, password recovery and invites need outbound email.\n'
    if [[ -n "$(_smtp_existing_pass)" ]]; then
        printf 'Leave the password blank to keep the one already configured.\n'
    fi
    printf '\n'

    _smtp_prompt_server || return 1
    ENABLE_SMTP="true"
    ENABLE_EMAIL_AUTOCONFIRM="false"

    config_save
    smtp_apply_config || die "Could not write the SMTP configuration."
    _auth_restart "" || return 1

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
    _auth_restart "" || return 1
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
    _auth_restart "" || return 1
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
