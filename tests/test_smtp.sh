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

# --- passwords Compose would mangle are single-quoted ----------------------
ENABLE_SMTP="true"
SMTP_PASS='p$ss #word'
smtp_apply_config >/dev/null 2>&1
check "special pass quoted in .env" "SMTP_PASS='p\$ss #word'" "$(grep '^SMTP_PASS=' "${T}/.env")"
check "special pass reads back" 'p$ss #word' "$(env_get "${T}/.env" SMTP_PASS)"
SMTP_PASS="plain.Key-123+/="
smtp_apply_config >/dev/null 2>&1
check "plain pass unquoted" "SMTP_PASS=plain.Key-123+/=" "$(grep '^SMTP_PASS=' "${T}/.env")"

# --- legacy install: SMTP hand-edited in .env, nothing in installer.env ----
cat >"${T}/.env" <<'EOF'
ENABLE_EMAIL_AUTOCONFIRM=false
SMTP_HOST=mail.legacy.test
SMTP_PORT=465
SMTP_USER=legacy-user
SMTP_PASS=legacy-secret
SMTP_ADMIN_EMAIL=ops@legacy.test
SMTP_SENDER_NAME=Legacy
EOF
CONFIG_FILE="${T}/installer.env"
printf 'APP_PORT=3000\n' >"$CONFIG_FILE"
ENABLE_SMTP="false"; ENABLE_EMAIL_AUTOCONFIRM="true"
SMTP_HOST=""; SMTP_PORT="587"; SMTP_USER=""; SMTP_ADMIN_EMAIL=""; SMTP_PASS=""
smtp_adopt_existing
check "legacy smtp adopted" "true" "$ENABLE_SMTP"
check "legacy host adopted" "mail.legacy.test" "$SMTP_HOST"
check "legacy port adopted" "465" "$SMTP_PORT"
check "legacy autoconfirm kept off" "false" "$ENABLE_EMAIL_AUTOCONFIRM"

# Non-interactive re-run of the install prompt keeps the working setup.
SO_ASSUME_YES="true"
smtp_prompt_config >/dev/null 2>&1
check "re-run keeps smtp on" "true" "$ENABLE_SMTP"
check "re-run reuses existing pass" "legacy-secret" "$SMTP_PASS"
SMTP_PASS=""
smtp_apply_config >/dev/null 2>&1
check "re-run leaves host in .env" "mail.legacy.test" "$(env_get "${T}/.env" SMTP_HOST)"
check "re-run leaves pass in .env" "legacy-secret" "$(env_get "${T}/.env" SMTP_PASS)"

# Once installer.env records the choice, .env no longer overrides it.
printf 'ENABLE_SMTP=false\nENABLE_EMAIL_AUTOCONFIRM=true\n' >"$CONFIG_FILE"
ENABLE_SMTP="false"; ENABLE_EMAIL_AUTOCONFIRM="true"
smtp_adopt_existing
check "recorded choice wins over .env" "false" "$ENABLE_SMTP"
check "recorded autoconfirm wins" "true" "$ENABLE_EMAIL_AUTOCONFIRM"

# Fresh non-interactive install: no SMTP, autoconfirm on.
: >"${T}/.env"
ENABLE_SMTP="false"; ENABLE_EMAIL_AUTOCONFIRM="true"
smtp_prompt_config >/dev/null 2>&1
check "fresh -y: smtp off" "false" "$ENABLE_SMTP"
check "fresh -y: autoconfirm on" "true" "$ENABLE_EMAIL_AUTOCONFIRM"

# Port validation.
SMTP_HOST="h"; SMTP_USER="u"; SMTP_PASS="p"; SMTP_ADMIN_EMAIL="a@b.c"; SMTP_PORT="abc"
_smtp_prompt_server >/dev/null 2>&1
check "non-numeric port rejected" "1" "$?"

rm -rf "$T"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
