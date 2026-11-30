#!/usr/bin/env bash
# Exercise smtp_apply_config against a fixture .env (no Docker).
set -uo pipefail

ROOT="${1:-$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "${ROOT}/lib/common.sh"
source "${ROOT}/lib/smtp.sh"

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

T="$(mktemp -d)"
export SUPABASE_DIR="$T"
: >"${T}/.env"

# --- autoconfirm without SMTP restores placeholders ------------------------
ENABLE_SMTP="false"
ENABLE_EMAIL_AUTOCONFIRM="true"
SMTP_PASS=""
smtp_apply_config >/dev/null 2>&1
check "autoconfirm true" "true" "$(env_get "${T}/.env" ENABLE_EMAIL_AUTOCONFIRM)"
check "placeholder host" "supabase-mail" "$(env_get "${T}/.env" SMTP_HOST)"
check "placeholder port" "2500" "$(env_get "${T}/.env" SMTP_PORT)"

# --- real SMTP writes operator values; pass only when provided -------------
ENABLE_SMTP="true"
ENABLE_EMAIL_AUTOCONFIRM="false"
SMTP_HOST="smtp.example.com"
SMTP_PORT="587"
SMTP_USER="apikey"
SMTP_PASS="secret-once"
SMTP_ADMIN_EMAIL="noreply@example.com"
SMTP_SENDER_NAME="Example"
smtp_apply_config >/dev/null 2>&1
check "smtp host" "smtp.example.com" "$(env_get "${T}/.env" SMTP_HOST)"
check "smtp user" "apikey" "$(env_get "${T}/.env" SMTP_USER)"
check "smtp pass written" "secret-once" "$(env_get "${T}/.env" SMTP_PASS)"
check "autoconfirm false with smtp" "false" "$(env_get "${T}/.env" ENABLE_EMAIL_AUTOCONFIRM)"
check "from address" "noreply@example.com" "$(env_get "${T}/.env" SMTP_ADMIN_EMAIL)"

# Re-apply without a fresh password must keep the existing secret.
SMTP_PASS=""
SMTP_HOST="smtp.example.com"
smtp_apply_config >/dev/null 2>&1
check "pass preserved when not re-entered" "secret-once" "$(env_get "${T}/.env" SMTP_PASS)"

# --- disable restores placeholders but keeps autoconfirm choice ------------
ENABLE_SMTP="false"
ENABLE_EMAIL_AUTOCONFIRM="true"
SMTP_PASS=""
smtp_apply_config >/dev/null 2>&1
check "disable restores host" "supabase-mail" "$(env_get "${T}/.env" SMTP_HOST)"
check "disable keeps autoconfirm" "true" "$(env_get "${T}/.env" ENABLE_EMAIL_AUTOCONFIRM)"

rm -rf "$T"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
