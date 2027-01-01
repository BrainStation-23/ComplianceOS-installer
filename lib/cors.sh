#!/usr/bin/env bash
# lib/cors.sh - which origins may call the Supabase gateway from a browser.
#
# Upstream's gateway accepts any origin, and the services behind it (Auth,
# PostgREST, Storage) add CORS headers of their own, which the gateway passes
# on. Only the console needs the API from a browser, so the gateway gets a
# patched copy of its configuration: the console's origins are allowed, and
# for Envoy the services' own headers are dropped.
#
# The copy is mounted over upstream's file by a generated Compose overlay
# registered in COMPOSE_FILE (Design-Decisions #28), so `update supabase` can
# re-sync upstream's file, and supabase_apply_config renders the copy again
# from it. When upstream's file no longer looks as expected, the overlay is
# dropped and the gateway keeps upstream's configuration: a stricter origin
# list is not worth a gateway that doesn't start.
#
# Edge functions answer CORS themselves, and are left alone.
# shellcheck shell=bash

CORS_OVERLAY="docker-compose.sentinel-cors.yml"

# More origins to allow, comma-separated; persisted in installer.env.
CORS_EXTRA_ORIGINS=""

_cors_overlay_path() { printf '%s/%s' "$SUPABASE_DIR" "$CORS_OVERLAY"; }

# scheme://host[:port] of a URL, lower-cased and without the scheme's default
# port, as a browser sends it in Origin. Nothing for anything else.
cors_origin() {
    local url="${1,,}"
    [[ "$url" =~ ^(https?)://([a-z0-9.-]+|\[[0-9a-f:]+\])(:([0-9]{1,5}))?(/.*)?$ ]] || return 1
    local scheme="${BASH_REMATCH[1]}" host="${BASH_REMATCH[2]}" port="${BASH_REMATCH[4]}"
    [[ "${scheme}:${port}" == "https:443" || "${scheme}:${port}" == "http:80" ]] && port=""
    printf '%s://%s%s' "$scheme" "$host" "${port:+:${port}}"
}

# The allowed origins, one per line: the application, the API's own (Studio),
# the extra ones, and without a domain the application on this host itself.
cors_origins() {
    local list=("$SITE_URL" "$SUPABASE_PUBLIC_URL") extra=() url origin seen=" "
    if [[ "$SITE_URL" != https://* ]]; then
        list+=("http://localhost:${APP_PORT}" "http://127.0.0.1:${APP_PORT}")
    fi
    IFS=', ' read -r -a extra <<<"$CORS_EXTRA_ORIGINS"
    for url in "${list[@]}" "${extra[@]}"; do
        [[ -n "$url" ]] || continue
        if ! origin="$(cors_origin "$url")"; then
            log_warn "Not an origin, so not allowed through the gateway: ${url}" >&2
            continue
        fi
        [[ "$seen" == *" ${origin} "* ]] && continue
        seen+="${origin} "
        printf '%s\n' "$origin"
    done
}

# The gateway's service and kind: "api-gw envoy", "api-gw kong" (upstream's
# docker-compose.kong.yml replaces Envoy under the same name) or "kong kong"
# (older releases). Read from the files, not from `compose config`, which an
# overlay for a service that is gone would break.
_cors_gateway() {
    local compose="${SUPABASE_DIR}/docker-compose.yml" listed
    listed=":$(env_get "${SUPABASE_DIR}/.env" COMPOSE_FILE 2>/dev/null || true):"
    if [[ "$listed" == *":docker-compose.kong.yml:"* ]]; then
        printf 'api-gw kong'
    elif grep -q '/etc/envoy/lds.template.yaml' "$compose" 2>/dev/null; then
        printf 'api-gw envoy'
    elif grep -q '/home/kong/temp.yml' "$compose" 2>/dev/null; then
        printf 'kong kong'
    fi
}

# Envoy: upstream's listener template on stdin, the patched one on stdout.
# Fails unless both changes were made exactly once.
cors_render_envoy() {
    awk -v origins="$1" '
        BEGIN { n = split(origins, o, "\n") }
        # the virtual host policy: the first one that allows everything
        !allowed && /^ *- safe_regex:$/ {
            held = $0; pad = $0; sub(/-.*/, "", pad)
            if ((getline line) > 0 && line ~ /^ *regex: "\.\*"$/) {
                for (i = 1; i <= n; i++) if (o[i] != "") printf "%s- exact: \"%s\"\n", pad, o[i]
                allowed = 1
            } else { print held; print line }
            next
        }
        /^ *http_filters:$/ { filters = 1; print; next }
        # right after the cors filter, so responses pass here before it
        filters && /^ *- name: / {
            filters++
            if (filters == 2 && $0 !~ /envoy\.filters\.http\.cors$/) exit 1
            if (filters == 3) {
                pad = $0; sub(/-.*/, "", pad)
                print pad "- name: sentinel.cors"
                print pad "  typed_config:"
                print pad "    \"@type\": type.googleapis.com/envoy.extensions.filters.http.lua.v3.Lua"
                print pad "    default_source_code:"
                print pad "      inline_string: |"
                print pad "        function envoy_on_request(handle)"
                print pad "          local path = handle:headers():get(\":path\") or \"\""
                print pad "          if path:sub(1, 14) == \"/functions/v1/\" then"
                print pad "            handle:streamInfo():dynamicMetadata():set(\"sentinel.cors\", \"own\", true)"
                print pad "          end"
                print pad "        end"
                print pad "        function envoy_on_response(handle)"
                print pad "          local meta = handle:streamInfo():dynamicMetadata():get(\"sentinel.cors\")"
                print pad "          if meta and meta[\"own\"] then return end"
                print pad "          handle:headers():remove(\"access-control-allow-origin\")"
                print pad "          handle:headers():remove(\"access-control-allow-credentials\")"
                print pad "        end"
                print ""
                dropped = 1
            }
        }
        { print }
        END { if (!(allowed && dropped)) exit 1 }'
}

# Kong: kong.yml on stdin, the patched one on stdout. Every cors plugin
# without settings gets the origins; one that has settings keeps them.
cors_render_kong() {
    awk -v origins="$1" '
        BEGIN { n = split(origins, o, "\n") }
        function settings(   i) {
            printf "%s  config:\n%s    origins:\n", pad, pad
            for (i = 1; i <= n; i++) if (o[i] != "") printf "%s      - \"%s\"\n", pad, o[i]
            done = 1
        }
        held { if ($0 !~ /^ *config:/) settings(); held = 0 }
        { print }
        /^ *- name: cors$/ { pad = $0; sub(/-.*/, "", pad); held = 1 }
        END { if (held) settings(); if (!done) exit 1 }'
}

# Everything cors_apply_config can change, as one string: a caller restarts the
# gateway only when it differs.
_cors_fingerprint() {
    printf '%s|%s|%s' \
        "$(env_get "${SUPABASE_DIR}/.env" COMPOSE_FILE 2>/dev/null || true)" \
        "$(cat "$(_cors_overlay_path)" 2>/dev/null || true)" \
        "$(cat "${SUPABASE_DIR}"/volumes/api/sentinel-cors.*.yml 2>/dev/null || true)"
}

# Render the gateway's configuration and register the overlay. Called from
# supabase_apply_config, so it follows every change of the URLs.
cors_apply_config() {
    local env_file="${SUPABASE_DIR}/.env" service kind source target render copy tmp origins
    [[ -f "$env_file" ]] || { log_error "Missing ${env_file}"; return 1; }
    read -r service kind <<<"$(_cors_gateway)"
    origins="$(cors_origins)"
    case "$kind" in
        envoy) source="volumes/api/envoy/lds.template.yaml"; target="/etc/envoy/lds.template.yaml"; render=cors_render_envoy ;;
        kong)  source="volumes/api/kong.yml";                target="/home/kong/temp.yml";          render=cors_render_kong ;;
    esac
    copy="volumes/api/sentinel-cors.${kind}.yml"

    tmp="$(mktemp)"
    if [[ -z "$kind" || -z "$origins" ]] \
            || ! "$render" "$origins" <"${SUPABASE_DIR}/${source}" >"$tmp" 2>/dev/null; then
        rm -f "$tmp"
        compose_file_register "$env_file" "$CORS_OVERLAY" false
        rm -f "$(_cors_overlay_path)"
        log_warn "The gateway's configuration isn't one this installer knows; it keeps accepting any origin."
        return 0
    fi
    # Written in place: a running container keeps a bind-mounted file's inode.
    cmp -s "$tmp" "${SUPABASE_DIR}/${copy}" 2>/dev/null || cat "$tmp" >"${SUPABASE_DIR}/${copy}"
    {
        printf '# Generated by sentinel-ops (lib/cors.sh). Do not edit: it is rewritten\n'
        printf '# whenever the URLs change. Set CORS_EXTRA_ORIGINS in config/installer.env.\n'
        printf 'services:\n  %s:\n    volumes:\n' "$service"
        printf '      - ./%s:%s:ro\n' "$copy" "$target"
    } >"$tmp"
    cmp -s "$tmp" "$(_cors_overlay_path)" 2>/dev/null || cat "$tmp" >"$(_cors_overlay_path)"
    rm -f "$tmp"
    chmod 644 "${SUPABASE_DIR}/${copy}"
    compose_file_register "$env_file" "$CORS_OVERLAY" present
    return 0
}

# Recreate the gateway so it reads the new configuration.
cors_restart() {
    run_logged "restart gateway" bash -c "$(_supabase_compose_cmd) up -d --force-recreate $(supabase_gateway_service)"
}
