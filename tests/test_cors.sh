#!/usr/bin/env bash
# Exercise the gateway's allowed origins (#54): which ones are listed, the
# patched Envoy and Kong configuration, the Compose overlay, and that an
# unknown upstream layout leaves the gateway alone.
#
# The patched files were also run in envoyproxy/envoy:v1.39.6 and
# kong/kong:3.9.5, in front of
# real Auth, PostgREST and Storage containers: another origin gets no CORS
# headers from any of them, the application's does. Changing the origin list
# alone is not enough: the services then answer "*" themselves.
set -uo pipefail

ROOT="${1:-$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "${ROOT}/lib/common.sh"
source "${ROOT}/lib/supabase.sh"
source "${ROOT}/lib/cors.sh"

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

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
SO_LOG_FILE=""
export SUPABASE_DIR="$T"
ENV="${T}/.env"; OVERLAY="${T}/${CORS_OVERLAY}"
APP_PORT=41820; CORS_EXTRA_ORIGINS=""
SITE_URL="https://console.example.com"; SUPABASE_PUBLIC_URL="https://api.example.com"
API_EXTERNAL_URL="$SUPABASE_PUBLIC_URL"

# --- origins ---------------------------------------------------------------------
check "a path is dropped"            "https://a.example"      "$(cors_origin 'https://A.example/login')"
check "a port is kept"               "http://10.0.0.5:41820"  "$(cors_origin 'http://10.0.0.5:41820')"
check "a default port is dropped"    "https://a.example"      "$(cors_origin 'https://a.example:443')"
check "an IPv6 host"                 "http://[fd00::1]:8000"  "$(cors_origin 'http://[fd00::1]:8000')"
check "a wildcard isn't an origin"   ""                       "$(cors_origin '*')"
check "quotes can't get in"          ""                       "$(cors_origin 'https://a"b.example')"
check "a domain install" "https://console.example.com https://api.example.com" "$(cors_origins | paste -sd' ')"
CORS_EXTRA_ORIGINS="https://b.example, nonsense,https://console.example.com"
check "extra origins, once each, without a bad one" \
    "https://console.example.com https://api.example.com https://b.example" "$(cors_origins 2>/dev/null | paste -sd' ')"
CORS_EXTRA_ORIGINS=""
check "without a domain, this host too" \
    "http://10.0.0.5:41820 http://10.0.0.5:8000 http://localhost:41820 http://127.0.0.1:41820" \
    "$(SITE_URL=http://10.0.0.5:41820 SUPABASE_PUBLIC_URL=http://10.0.0.5:8000 cors_origins | paste -sd' ')"

# --- Envoy -----------------------------------------------------------------------
envoy_fixture() {
    cat <<'EOF'
                    cors:
                      allow_origin_string_match:
                        - safe_regex:
                            regex: ".*"
                      allow_methods: "GET"
                    routes:
                      - name: studio
                        cors:
                          allow_origin_string_match:
                            - safe_regex:
                                regex: 'https?://localhost'
              http_filters:
                - name: envoy.filters.http.cors
                  typed_config:
                    '@type': Cors

                - name: envoy.filters.http.basic_auth
                  typed_config: {}
EOF
}
_reset() {
    rm -rf "${T:?}"/*; mkdir -p "${T}/volumes/api/envoy"
    printf 'COMPOSE_FILE=docker-compose.yml\nANON_KEY=x\n' >"$ENV"
    printf 'services:\n  api-gw:\n    volumes:\n      - ./volumes/api/envoy/lds.template.yaml:/etc/envoy/lds.template.yaml:ro\n' >"${T}/docker-compose.yml"
    envoy_fixture >"${T}/volumes/api/envoy/lds.template.yaml"
}
_reset
cors_apply_config >/dev/null 2>&1
COPY="${T}/volumes/api/sentinel-cors.envoy.yml"
check "Envoy allows the application" "1" "$(grep -c '^                        - exact: "https://console.example.com"$' "$COPY")"
check "Envoy no longer allows everything" "0" "$(grep -cF 'regex: ".*"' "$COPY")"
check "a route's own policy is kept" "1" "$(grep -cF "regex: 'https?://localhost'" "$COPY")"
check "the services' headers are dropped right after the cors filter" \
    "envoy.filters.http.cors sentinel.cors envoy.filters.http.basic_auth" \
    "$(sed -n '/http_filters:/,$p' "$COPY" | sed -n 's/^ *- name: //p' | paste -sd' ')"
check "upstream's file is untouched" "$(envoy_fixture)" "$(cat "${T}/volumes/api/envoy/lds.template.yaml")"
check "the overlay is registered" "docker-compose.yml:${CORS_OVERLAY}" "$(env_get "$ENV" COMPOSE_FILE)"
check "the overlay mounts the copy" "1" \
    "$(grep -c '^      - ./volumes/api/sentinel-cors.envoy.yml:/etc/envoy/lds.template.yaml:ro$' "$OVERLAY")"
before="$(_cors_fingerprint)"
cors_apply_config >/dev/null 2>&1
check "re-apply is a no-op" "$before" "$(_cors_fingerprint)"

# The URLs change through supabase_apply_config (domain set, network enable).
SITE_URL="https://new.example.com"
supabase_apply_config >/dev/null 2>&1
check "a new domain replaces the old one" "1 0" \
    "$(grep -c 'https://new.example.com' "$COPY") $(grep -c 'https://console.example.com' "$COPY")"
SITE_URL="https://console.example.com"

# --- an upstream layout this doesn't know ----------------------------------------
sed -i 's/regex: "\.\*"/regex: "^.*$"/' "${T}/volumes/api/envoy/lds.template.yaml"
cors_apply_config >/dev/null 2>&1
check "unknown layout: still succeeds" "0" "$?"
check "unknown layout: the overlay is dropped" "docker-compose.yml absent" \
    "$(env_get "$ENV" COMPOSE_FILE) $([[ -f "$OVERLAY" ]] && printf present || printf absent)"
_reset; : >"${T}/docker-compose.yml"
cors_apply_config >/dev/null 2>&1
check "unknown gateway: nothing is registered" "docker-compose.yml" "$(env_get "$ENV" COMPOSE_FILE)"

# --- Kong ------------------------------------------------------------------------
_reset
printf 'services:\n  kong:\n    volumes:\n      - ./volumes/api/kong.yml:/home/kong/temp.yml:ro,z\n' >"${T}/docker-compose.yml"
printf '    plugins:\n      - name: cors\n  - name: rest\n    plugins:\n      - name: cors\n      - name: key-auth\n  - name: own\n    plugins:\n      - name: cors\n        config:\n          origins: [x]\n' >"${T}/volumes/api/kong.yml"
cors_apply_config >/dev/null 2>&1
COPY="${T}/volumes/api/sentinel-cors.kong.yml"
check "Kong: each plain cors plugin gets the origins" "2" "$(grep -c '^            - "https://console.example.com"$' "$COPY")"
check "Kong: one with settings keeps them" "1" "$(grep -c '^          origins: \[x\]$' "$COPY")"
check "Kong: the overlay names its service" "1" "$(grep -c '^  kong:$' "$OVERLAY")"
# upstream's override runs Kong as api-gw, in place of Envoy
envoy_compose=$'services:\n  api-gw:\n    volumes:\n      - ./x:/etc/envoy/lds.template.yaml:ro\n'
printf '%s' "$envoy_compose" >"${T}/docker-compose.yml"
env_set "$ENV" COMPOSE_FILE "docker-compose.yml:docker-compose.kong.yml"
cors_apply_config >/dev/null 2>&1
check "Kong as an override: mounted into api-gw, after it" \
    "1 1 docker-compose.yml:docker-compose.kong.yml:${CORS_OVERLAY}" \
    "$(grep -c '^  api-gw:$' "$OVERLAY") $(grep -c ':/home/kong/temp.yml:ro$' "$OVERLAY") $(env_get "$ENV" COMPOSE_FILE)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
