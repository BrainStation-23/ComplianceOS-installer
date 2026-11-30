#!/usr/bin/env bash
# lib/smtp.sh - outbound SMTP for Supabase Auth (gotrue) emails.
#
# Upstream's self-hosted stack already wires SMTP_* and ENABLE_EMAIL_AUTOCONFIRM
# from supabase/.env into the auth container (GOTRUE_SMTP_* /
# GOTRUE_MAILER_AUTOCONFIRM). This installer previously left the upstream
# placeholders (supabase-mail / fake_*) alone, so signup confirmation and
# recovery mails fail on a fresh install unless the operator edited .env by
# hand.
#
# Two modes, both opt-in at install time (and reconfigurable later):
#
#   SMTP enabled     real host/user/pass written to supabase/.env; email
#                    confirmation stays on (ENABLE_EMAIL_AUTOCONFIRM=false)
#   Autoconfirm      no real SMTP; accounts activate without a confirmation
#                    mail (ENABLE_EMAIL_AUTOCONFIRM=true) - fine for LAN /
#                    first-boot testing
#
# The SMTP password is a real credential from the operator: entered here,
# written only to supabase/.env (chmod 600), never to installer.env, and
# never passed to run_logged.
# shellcheck shell=bash

# Non-secret config, persisted in installer.env.
ENABLE_SMTP="false"
ENABLE_EMAIL_AUTOCONFIRM="true"
SMTP_HOST=""
SMTP_PORT="587"
SMTP_USER=""
SMTP_ADMIN_EMAIL=""
SMTP_SENDER_NAME="Sentinel Ops"

# Set only for the duration of a single interactive prompt+apply in the same
# run; never persisted to installer.env and never logged.
SMTP_PASS=""

# Upstream docker/.env.example placeholders - restored when SMTP is disabled
# so auth still has something to dial (Inbucket-style supabase-mail).
_SMTP_PLACEHOLDER_HOST="supabase-mail"
_SMTP_PLACEHOLDER_PORT="2500"
_SMTP_PLACEHOLDER_USER="fake_mail_user"
_SMTP_PLACEHOLDER_PASS="fake_mail_password"
_SMTP_PLACEHOLDER_ADMIN="admin@example.com"
_SMTP_PLACEHOLDER_SENDER="fake_sender"

smtp_enabled() { [[ "$ENABLE_SMTP" == "true" ]]; }

_smtp_fingerprint() {
    printf '%s|%s|%s|%s|%s|%s|%s' \
        "$ENABLE_SMTP" "$ENABLE_EMAIL_AUTOCONFIRM" \
        "$SMTP_HOST" "$SMTP_PORT" "$SMTP_USER" \
        "$SMTP_ADMIN_EMAIL" "$SMTP_SENDER_NAME"
}

_smtp_env_value() { env_get "${SUPABASE_DIR}/.env" "$1" 2>/dev/null || true; }

# The real SMTP password already in supabase/.env, or nothing when .env still
# holds the upstream placeholder. Offered as the "keep" value at the password
# prompt, so changing the port does not mean re-typing the secret.
_smtp_existing_pass() {
    local pass
    pass="$(_smtp_env_value SMTP_PASS)"
    [[ "$pass" == "$_SMTP_PLACEHOLDER_PASS" ]] && pass=""
    printf '%s' "$pass"
}

# Installs that predate this module, including any with SMTP hand-edited into
# supabase/.env, have no ENABLE_SMTP / ENABLE_EMAIL_AUTOCONFIRM recorded in
# installer.env. Adopt what .env actually holds, so the next apply does not
# overwrite a working mail setup with placeholders or flip autoconfirm on.
# Called from config_load; a no-op once installer.env records both keys.
smtp_adopt_existing() {
    [[ -n "${SUPABASE_DIR:-}" && -f "${SUPABASE_DIR}/.env" ]] || return 0
    local recorded="" value host
    [[ -n "${CONFIG_FILE:-}" && -f "$CONFIG_FILE" ]] && recorded="$CONFIG_FILE"

    if [[ -z "$recorded" ]] || ! grep -q '^ENABLE_EMAIL_AUTOCONFIRM=' "$recorded"; then
        value="$(_smtp_env_value ENABLE_EMAIL_AUTOCONFIRM)"
        [[ "$value" == "true" || "$value" == "false" ]] && ENABLE_EMAIL_AUTOCONFIRM="$value"
    fi

    if [[ -z "$recorded" ]] || ! grep -q '^ENABLE_SMTP=' "$recorded"; then
        host="$(_smtp_env_value SMTP_HOST)"
        if [[ -n "$host" && "$host" != "$_SMTP_PLACEHOLDER_HOST" ]]; then
            ENABLE_SMTP="true"
            SMTP_HOST="$host"
            value="$(_smtp_env_value SMTP_PORT)";        [[ -n "$value" ]] && SMTP_PORT="$value"
            value="$(_smtp_env_value SMTP_USER)";        [[ -n "$value" ]] && SMTP_USER="$value"
            value="$(_smtp_env_value SMTP_ADMIN_EMAIL)"; [[ -n "$value" ]] && SMTP_ADMIN_EMAIL="$value"
            value="$(_smtp_env_value SMTP_SENDER_NAME)"; [[ -n "$value" ]] && SMTP_SENDER_NAME="$value"
        fi
    fi
    return 0
}

# Compose interpolates $ and treats " #" as a comment in unquoted .env values,
# and operator-chosen passwords (unlike generated secrets) may contain either.
# Single quotes make Compose take the value literally.
_smtp_env_literal() {
    local value="$1"
    if [[ "$value" =~ ^[A-Za-z0-9._~+/=@:,%^*!?-]*$ ]]; then
        printf '%s' "$value"
    else
        printf "'%s'" "$value"
    fi
}

# Prompt for the server details into the SMTP_* globals. A blank password
# keeps the one already in supabase/.env. Returns 1 (with an error logged)
# when a required value is missing or unusable.
_smtp_prompt_server() {
    prompt_default SMTP_HOST         "SMTP host" "$SMTP_HOST"
    prompt_default SMTP_PORT         "SMTP port" "${SMTP_PORT:-587}"
    prompt_default SMTP_USER         "SMTP user" "$SMTP_USER"
    prompt_secret  SMTP_PASS         "SMTP password / API key" "$(_smtp_existing_pass)"
    prompt_default SMTP_ADMIN_EMAIL  "From address (SMTP_ADMIN_EMAIL)" "$SMTP_ADMIN_EMAIL"
    prompt_default SMTP_SENDER_NAME  "Sender display name" "${SMTP_SENDER_NAME:-Sentinel Ops}"

    if [[ -z "$SMTP_HOST" || -z "$SMTP_USER" || -z "$SMTP_PASS" || -z "$SMTP_ADMIN_EMAIL" ]]; then
        log_error "SMTP host, user, password and from-address are all required."
        return 1
    fi
    if ! [[ "$SMTP_PORT" =~ ^[0-9]+$ ]] || (( SMTP_PORT < 1 || SMTP_PORT > 65535 )); then
        log_error "SMTP port must be a number between 1 and 65535 (got: ${SMTP_PORT})."
        return 1
    fi
    if [[ "$SMTP_PASS" == *"'"* ]]; then
        log_error "An SMTP password containing a single quote cannot be stored safely in supabase/.env."
        return 1
    fi
    return 0
}

smtp_prompt_config() {
    section "Auth email (SMTP)"

    printf 'Signup, password recovery and invites need outbound email.\n'
    printf 'Without SMTP, enable autoconfirm so accounts work on a LAN install.\n\n'

    # Default every answer to the current state, so a re-run (or -y) keeps a
    # working configuration instead of replacing it with placeholders.
    local smtp_default="n" autoconfirm_default="y"
    smtp_enabled && smtp_default="y"
    [[ "$ENABLE_EMAIL_AUTOCONFIRM" == "true" ]] || autoconfirm_default="n"

    if confirm "Configure a real SMTP server for Auth emails?" "$smtp_default"; then
        if _smtp_prompt_server; then
            ENABLE_SMTP="true"
            # Real mail path: require confirmation emails again.
            ENABLE_EMAIL_AUTOCONFIRM="false"
            return 0
        fi
        log_warn "SMTP will not be enabled; configure it later with: sentinel-ops smtp enable"
        autoconfirm_default="y"
    fi

    ENABLE_SMTP="false"
    if confirm "Enable email autoconfirm (skip confirmation emails)?" "$autoconfirm_default"; then
        ENABLE_EMAIL_AUTOCONFIRM="true"
    else
        ENABLE_EMAIL_AUTOCONFIRM="false"
        log_warn "Autoconfirm is off and SMTP is not configured."
        log_warn "Signup/recovery will fail until you run: sentinel-ops smtp enable"
    fi
    return 0
}

# Write ENABLE_EMAIL_AUTOCONFIRM + SMTP_* into supabase/.env.
# Safe on every install/update: when SMTP_PASS is empty this run, an existing
# password in .env is left untouched (same rule as Azure / Turnstile secrets).
smtp_apply_config() {
    local env_file="${SUPABASE_DIR}/.env"
    [[ -f "$env_file" ]] || { log_error "Missing ${env_file}"; return 1; }

    if [[ "$ENABLE_EMAIL_AUTOCONFIRM" == "true" ]]; then
        env_set "$env_file" ENABLE_EMAIL_AUTOCONFIRM "true"
    else
        env_set "$env_file" ENABLE_EMAIL_AUTOCONFIRM "false"
    fi

    if [[ "$ENABLE_SMTP" == "true" ]]; then
        [[ -n "$SMTP_HOST" ]]        && env_set "$env_file" SMTP_HOST "$SMTP_HOST"
        [[ -n "$SMTP_PORT" ]]        && env_set "$env_file" SMTP_PORT "$SMTP_PORT"
        [[ -n "$SMTP_USER" ]]        && env_set "$env_file" SMTP_USER "$SMTP_USER"
        [[ -n "$SMTP_PASS" ]]        && env_set "$env_file" SMTP_PASS "$(_smtp_env_literal "$SMTP_PASS")"
        [[ -n "$SMTP_ADMIN_EMAIL" ]] && env_set "$env_file" SMTP_ADMIN_EMAIL "$SMTP_ADMIN_EMAIL"
        [[ -n "$SMTP_SENDER_NAME" ]] && env_set "$env_file" SMTP_SENDER_NAME "$SMTP_SENDER_NAME"
        log_ok "SMTP configuration applied (autoconfirm=${ENABLE_EMAIL_AUTOCONFIRM})"
    else
        # Keep auth bootable without a real provider: upstream placeholders.
        env_set "$env_file" SMTP_HOST        "$_SMTP_PLACEHOLDER_HOST"
        env_set "$env_file" SMTP_PORT        "$_SMTP_PLACEHOLDER_PORT"
        env_set "$env_file" SMTP_USER        "$_SMTP_PLACEHOLDER_USER"
        env_set "$env_file" SMTP_PASS        "$_SMTP_PLACEHOLDER_PASS"
        env_set "$env_file" SMTP_ADMIN_EMAIL "$_SMTP_PLACEHOLDER_ADMIN"
        env_set "$env_file" SMTP_SENDER_NAME "$_SMTP_PLACEHOLDER_SENDER"
        log_ok "Email autoconfirm=${ENABLE_EMAIL_AUTOCONFIRM} (no real SMTP)"
    fi

    chmod 600 "$env_file" 2>/dev/null || true
    return 0
}

smtp_status_lines() {
    if smtp_enabled; then
        status_line "SMTP" "ok" "Enabled (${SMTP_HOST:-?}:${SMTP_PORT:-?})"
        status_line "From" "" "${SMTP_ADMIN_EMAIL:-(not set)}"
        status_line "Sender" "" "${SMTP_SENDER_NAME:-(not set)}"
    else
        status_line "SMTP" "warn" "Not configured (placeholder supabase-mail)"
    fi
    if [[ "$ENABLE_EMAIL_AUTOCONFIRM" == "true" ]]; then
        status_line "Autoconfirm" "ok" "On (no confirmation email)"
    else
        status_line "Autoconfirm" "" "Off (confirmation email required)"
    fi
}
