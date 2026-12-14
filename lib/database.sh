#!/usr/bin/env bash
# lib/database.sh - low-level database access, migrations and edge functions.
#
# Full-stack backup/restore lives in lib/backup.sh, which calls the
# _db_container/_db_user/_db_pass helpers below - it is not a database-only
# concern any more (it also archives Storage, edge functions and config).
#
# These operations are shared verbatim by first install, application update and
# full update. There is exactly one implementation of each.
# shellcheck shell=bash

# ---------------------------------------------------------------------------
# Low-level database access
# ---------------------------------------------------------------------------

_db_container() {
    local cid
    cid="$(supabase_container_id "$(supabase_db_service)")"
    [[ -n "$cid" ]] || { log_error "The Supabase database container is not running."; return 1; }
    printf '%s' "$cid"
}

_db_user() { env_get "${SUPABASE_DIR}/.env" POSTGRES_USER 2>/dev/null || printf 'postgres'; }
_db_name() { env_get "${SUPABASE_DIR}/.env" POSTGRES_DB   2>/dev/null || printf 'postgres'; }
_db_pass() { env_get "${SUPABASE_DIR}/.env" POSTGRES_PASSWORD 2>/dev/null || printf ''; }

# The bootstrap superuser of the self-hosted Supabase image. Its password is
# POSTGRES_PASSWORD, like every other role the image creates.
DB_SUPERUSER="supabase_admin"

# Run SQL from stdin inside the database container, as the given role.
_db_psql_as() {
    local user="$1"; shift
    local cid
    cid="$(_db_container)" || return 1
    # SO_DB_PGOPTIONS sets session settings (e.g. -c lock_timeout=15s)
    # without adding lines to the SQL, so psql's line numbers still match the
    # migration file.
    docker exec -i -e PGPASSWORD="$(_db_pass)" ${SO_DB_PGOPTIONS:+-e "PGOPTIONS=${SO_DB_PGOPTIONS}"} "$cid" \
        psql -U "$user" -d "$(_db_name)" -v ON_ERROR_STOP=1 "$@"
}

# Run SQL from stdin inside the database container.
db_psql() {
    _db_psql_as "$(_db_user)" "$@"
}

# Run SQL from stdin as the superuser. Reserved for the few grants the
# migration role cannot give itself; everything else runs through db_psql so
# the objects it creates stay owned by the migration role.
db_psql_superuser() {
    _db_psql_as "$DB_SUPERUSER" "$@"
}

# Run a single query and print the bare result.
db_query() {
    printf '%s' "$1" | db_psql -tAq 2>/dev/null
}

_sql_ident() { printf '"%s"' "${1//\"/\"\"}"; }

# Does the migration role hold SET on session_replication_role? Prints
# "true", "false", or "unsupported" before PostgreSQL 15, where per-parameter
# grants do not exist.
db_replication_role_status() {
    local ver
    ver="$(db_query "SHOW server_version_num;")" || return 1
    [[ "$ver" =~ ^[0-9]+$ ]] || return 1
    if (( ver < 150000 )); then
        printf 'unsupported'
        return 0
    fi
    local has
    has="$(db_query "SELECT has_parameter_privilege(current_user, 'session_replication_role', 'SET');")" || return 1
    case "$has" in
        t) printf 'true' ;;
        f) printf 'false' ;;
        *) return 1 ;;
    esac
}

# Let the migration role set session_replication_role. The application's
# restore loads tables with foreign keys and triggers suspended, and on a
# self-hosted stack the migration role (postgres) is not a superuser, so it
# needs this one grant - which only the superuser can give. Idempotent.
#
# Never fails the caller's run: a missing grant breaks backup restore inside
# the application, not the deployment, so it is reported loudly instead.
db_ensure_replication_role_grant() {
    local status
    if ! status="$(db_replication_role_status)"; then
        log_warn "Could not check whether $(_db_user) may set session_replication_role."
        return 1
    fi

    case "$status" in
        true)
            log_debug "$(_db_user) may already set session_replication_role"
            return 0
            ;;
        unsupported)
            log_warn "PostgreSQL is older than 15; cannot grant SET on session_replication_role."
            log_warn "Restoring a backup from inside the application will fail."
            return 1
            ;;
    esac

    if printf 'GRANT SET ON PARAMETER session_replication_role TO %s;\n' "$(_sql_ident "$(_db_user)")" \
            | db_psql_superuser -q >>"${SO_LOG_FILE:-/dev/null}" 2>&1 \
        && [[ "$(db_replication_role_status)" == "true" ]]; then
        log_ok "Granted $(_db_user) SET on session_replication_role (needed by backup restore)"
        return 0
    fi

    log_warn "Could not grant $(_db_user) SET on session_replication_role as ${DB_SUPERUSER}."
    log_warn "Restoring a backup from inside the application will fail until it is granted."
    log_warn "Retry with: sentinel-ops repair apply"
    return 1
}

# ---------------------------------------------------------------------------
# Migrations
#
# The tracking table is the same one the Supabase CLI uses
# (supabase_migrations.schema_migrations), so a database migrated by this
# installer stays compatible with `supabase db push` and vice versa.
# ---------------------------------------------------------------------------

_migrations_ensure_table() {
    # psql's error goes to the console and the log, not to /dev/null.
    db_psql -q <<'SQL' 2>&1 >/dev/null | tee -a "${SO_LOG_FILE:-/dev/null}" | sed 's/^/        /' >&2
SET client_min_messages = warning;
CREATE SCHEMA IF NOT EXISTS supabase_migrations;
CREATE TABLE IF NOT EXISTS supabase_migrations.schema_migrations (
    version    text NOT NULL PRIMARY KEY,
    statements text[],
    name       text
);
SQL
    return "${PIPESTATUS[0]}"
}

# The version is the leading numeric timestamp of the filename, matching the
# Supabase CLI's convention: 20240101120000_add_users.sql -> 20240101120000
_migration_version() {
    local base="$1"
    base="${base%.sql}"
    printf '%s' "${base%%_*}"
}

_migration_name() {
    local base="$1"
    base="${base%.sql}"
    if [[ "$base" == *_* ]]; then printf '%s' "${base#*_}"; else printf '%s' "$base"; fi
}

_sql_quote() { printf "%s" "${1//\'/\'\'}"; }

# Print every version that more than one migration file claims. Two files with
# one version cannot both be recorded: the second fails on the tracking row's
# primary key, however correct its SQL is.
_migration_duplicate_versions() {
    local f
    for f in "$@"; do _migration_version "$(basename "$f")"; printf '\n'; done \
        | LC_ALL=C sort | uniq -d
}

# A one-line explanation for the SQLSTATEs migrations actually hit.
_migration_hint() {
    case "$1" in
        42P07|42710|42723|42P06)
            printf '%s' "The object already exists. It was probably created outside the migrations (by hand, in Studio, or by a restore), or an earlier migration already creates it. Make the statement idempotent (IF NOT EXISTS / OR REPLACE) or drop the stray object." ;;
        42P01|42883|42704|3F000)
            printf '%s' "The migration depends on an object that does not exist yet. Check that the migration creating it sorts earlier by filename, and that it was not skipped or deleted." ;;
        42703)
            printf '%s' "A column the migration refers to does not exist - the table's live shape differs from what the migration expects." ;;
        42501)
            printf '%s' "Permission denied. Migrations run as $(_db_user), which is not a superuser on self-hosted Supabase: objects owned by supabase_admin or another role cannot be altered, and superuser-only commands are refused." ;;
        42601)
            printf '%s' "SQL syntax error - see the statement and position above." ;;
        23505)
            printf '%s' "Existing rows violate a unique constraint (or a duplicate row is being inserted). Clean the data first or make the insert conditional (ON CONFLICT)." ;;
        23502|23503|23514|23P01)
            printf '%s' "Rows already in the table violate the new constraint. Backfill or clean the data in the migration before adding it." ;;
        22*)
            printf '%s' "A value does not fit its type (format, length or range). In an ALTER COLUMN ... TYPE or a backfill this is usually existing data." ;;
        55P03|57014)
            printf '%s' "Timed out waiting for a lock or for the statement: another session held the table through every retry (see 'waiting on' above). Background jobs were paused and are resumed; wait for that session to finish, or stop it, and run the update again. SO_MIGRATION_LOCK_TIMEOUT and SO_MIGRATION_LOCK_RETRIES allow longer waits." ;;
        40P01)
            printf '%s' "Deadlock with another session on every retry. Wait for the other session (see 'waiting on' above) and run the update again." ;;
        0A000)
            printf '%s' "Feature not supported here - often an extension or command the self-hosted image does not provide." ;;
        25*)
            printf '%s' "Transaction-state problem. Each migration already runs in one transaction; remove its own BEGIN/COMMIT, and move statements that cannot run in a transaction (e.g. CREATE INDEX CONCURRENTLY) out of it." ;;
    esac
}

# Explain a failed migration on the console. psql ran with -f - (every message
# carries its input line), -b (the failing statement is echoed) and verbose
# errors (the SQLSTATE is included); the complete output is in the log file.
#
#   _migration_report_failure <migration file> <psql output file> <exit code>
_migration_report_failure() {
    local file="$1" out="$2" rc="$3"
    local base rel
    base="$(basename "$file")"
    rel="supabase/migrations/${base}"

    log_error "Migration failed: ${base}"

    # Not an SQL error: docker could not run psql, or the connection broke.
    # Show psql's own words; there is no statement to point at.
    if (( rc != 3 )) || ! grep -qE '^psql:<stdin>:[0-9]+: (ERROR|FATAL|PANIC):' "$out"; then
        if grep -q 'Error response from daemon' "$out"; then
            log_error "Docker could not run psql in the database container."
        elif (( rc == 2 )); then
            log_error "The connection to the database failed or was lost (did the database container restart or run out of memory?)."
        fi
        sed -n '1,20p' "$out" | sed 's/^/        /' >&2
        return 0
    fi

    # The first error, its continuation lines (DETAIL, HINT, LINE, QUERY,
    # CONTEXT ...), and the echoed STATEMENT that follows it.
    # Regexes live in variables: quoted characters inside [[ =~ ]] are
    # passed to regcomp escaped, and \< is a GNU word boundary.
    local re_err='^psql:<stdin>:([0-9]+): (ERROR|FATAL|PANIC): +(([0-9A-Z]{5}): )?'
    local re_stmt='^psql:<stdin>:[0-9]+: STATEMENT:  (.*)$'
    local re_pos='^LINE ([0-9]+):'
    local err_line="" sqlstate="" pos="" in_err=false in_stmt=false
    local msg=() stmt=() l
    while IFS= read -r l || [[ -n "$l" ]]; do
        if $in_stmt; then
            [[ "$l" == "psql:<stdin>:"* ]] && break
            stmt+=("$l"); continue
        fi
        if ! $in_err; then
            if [[ "$l" =~ $re_err ]]; then
                err_line="${BASH_REMATCH[1]}"; sqlstate="${BASH_REMATCH[4]}"
                in_err=true
                msg+=("${l#psql:<stdin>:*: }")
            fi
            continue
        fi
        if [[ "$l" =~ $re_stmt ]]; then
            stmt+=("${BASH_REMATCH[1]}"); in_stmt=true; continue
        fi
        [[ "$l" == "psql:<stdin>:"* ]] && break
        [[ "$l" == LOCATION:* ]] && continue
        # LINE n: refers to the statement itself unless an inner QUERY (from a
        # function or DO block) is being reported.
        [[ "$l" == QUERY:* ]] && pos="inner"
        if [[ -z "$pos" && "$l" =~ $re_pos ]]; then pos="${BASH_REMATCH[1]}"; fi
        msg+=("$l")
    done <"$out"

    printf '%s\n' "${msg[@]:0:25}" | sed 's/^/        /' >&2

    # psql reports the line the statement ends on; the echoed statement gives
    # its length, and so where it starts.
    local file_lines end start
    file_lines="$(awk 'END { print NR }' "$file")"
    end="$err_line"
    if (( end > file_lines )); then
        if [[ "${stmt[0]:-}" == "INSERT INTO supabase_migrations.schema_migrations"* ]]; then
            log_error "The SQL itself succeeded; recording it in supabase_migrations.schema_migrations failed."
            [[ "$sqlstate" == "23505" ]] && \
                log_error "Version $(_migration_version "$base") is already recorded - another migration file has the same version prefix. Rename one of them."
            return 0
        fi
        # The file's last statement has no ';', so psql ran it and the
        # tracking row as one statement.
        log_error "The last statement in ${rel} is missing its terminating semicolon."
    fi
    start=$(( end - ${#stmt[@]} + 1 ))
    (( ${#stmt[@]} > 0 && start >= 1 )) || start="$end"
    (( end > file_lines )) && end="$file_lines"
    (( start > end )) && start="$end"

    local mark=""
    [[ "$pos" =~ ^[0-9]+$ ]] && mark=$(( start + pos - 1 ))
    [[ -n "$mark" ]] && (( mark > end )) && mark=""

    # Show the statement - or, if it is long, a window around the error.
    local from="$start" to="$end"
    if (( to - from > 14 )); then
        if [[ -n "$mark" ]]; then from=$(( mark - 5 )); to=$(( mark + 5 )); else to=$(( from + 14 )); fi
        (( from < start )) && from="$start"
        (( to > end )) && to="$end"
    fi

    if [[ -n "$mark" ]]; then
        log_error "At ${rel}:${mark} (statement on lines ${start}-${end}):"
    else
        log_error "In ${rel}, statement on lines ${start}-${end}:"
    fi
    awk -v from="$from" -v to="$to" -v mark="${mark:-0}" \
        'NR >= from && NR <= to { printf "     %s %5d | %s\n", (NR == mark ? ">" : " "), NR, $0 }' \
        "$file" >&2
    (( to < end )) && printf '              | ... (%d more line(s))\n' $(( end - to )) >&2

    local hint
    hint="$(_migration_hint "$sqlstate")"
    [[ -n "$hint" ]] && log_error "Hint${sqlstate:+ (${sqlstate})}: ${hint}"
    return 0
}

# ---------------------------------------------------------------------------
# Background jobs and locks while migrating (#33)
#
# The application's pg_cron jobs keep writing while migrations run: the
# agent-ingest drains every minute, in one transaction of up to ~30 s per
# batch, plus the 1-minute summary jobs. A migration that needs a strong lock
# (CREATE POLICY, ALTER TABLE, an index build) on one of their tables waits
# for them, and every later query on that table - console reads, agent writes,
# the next drain - queues behind it. So:
#
#   * every active job is paused for the migrations and resumed afterwards.
#     Agents keep sending; their messages wait in pgmq and drain on resume.
#     The paused job ids are written to a state file first, so a run that is
#     killed half-way is undone by the next update (or `repair apply`);
#   * each migration runs with a lock_timeout, and one that times out on a
#     lock (or loses a deadlock) is rolled back and retried with backoff;
#   * whoever held the lock is named.
# ---------------------------------------------------------------------------

SO_MIGRATION_LOCK_TIMEOUT="${SO_MIGRATION_LOCK_TIMEOUT:-15s}"
SO_MIGRATION_LOCK_RETRIES="${SO_MIGRATION_LOCK_RETRIES:-5}"
SO_MIGRATION_RETRY_DELAY="${SO_MIGRATION_RETRY_DELAY:-5}"    # seconds, doubled per retry
SO_MIGRATION_JOB_WAIT="${SO_MIGRATION_JOB_WAIT:-120}"        # seconds

_cron_paused_file() { printf '%s/migrations-paused-cron-jobs' "${STATE_DIR:-${INSTALL_DIR:-/opt/sentinel-ops}/.state}"; }

# Run a single query as the superuser and print the bare result. cron.job
# belongs to supabase_admin, not to the migration role.
_db_query_superuser() {
    printf '%s' "$1" | db_psql_superuser -tAq 2>/dev/null
}

_cron_available() {
    [[ "$(_db_query_superuser "SELECT to_regclass('cron.job') IS NOT NULL;")" == "t" ]]
}

# Comma-separated job ids from the state file; nothing when absent or empty.
_cron_paused_ids() {
    local file
    file="$(_cron_paused_file)"
    [[ -s "$file" ]] || return 0
    grep -E '^[0-9]+$' "$file" | paste -sd, -
}

# Resume the jobs a migration run paused. Safe to call at any time: without a
# state file it does nothing. Jobs deleted in the meantime are skipped.
cron_jobs_resume_paused() {
    local file ids n
    file="$(_cron_paused_file)"
    [[ -e "$file" ]] || return 0
    ids="$(_cron_paused_ids)"
    if [[ -z "$ids" ]]; then
        rm -f "$file"
        return 0
    fi
    if ! n="$(_db_query_superuser "SELECT count(cron.alter_job(jobid, active := true)) FROM cron.job WHERE jobid IN (${ids});")" \
        || [[ -z "$n" ]]; then
        log_warn "Could not resume the background jobs paused for migrations (ids ${ids}). They stay paused; run \`sentinel-ops repair apply\` to resume them."
        return 1
    fi
    rm -f "$file"
    log_ok "Resumed ${n} background job(s)"
    return 0
}

# Job runs still in progress, one per line: "<jobname>|<pid>|<seconds>".
_cron_running_jobs() {
    _db_query_superuser "SELECT j.jobname, d.job_pid, extract(epoch FROM now() - d.start_time)::int
                           FROM cron.job_run_details d
                           JOIN cron.job j ON j.jobid = d.jobid
                           JOIN pg_stat_activity a ON a.pid = d.job_pid
                          WHERE d.status = 'running'
                          ORDER BY d.start_time;"
}

# Pause every active pg_cron job, then wait (bounded) for runs in progress.
# Returns non-zero only when jobs could not be paused; migrations then run as
# before, with the lock timeout and retries still in place.
cron_jobs_pause_for_migrations() {
    # A killed earlier run left its jobs paused: put them back first, so they
    # are recorded as active again below.
    cron_jobs_resume_paused || return 1
    _cron_available || return 0

    local ids file n
    ids="$(_db_query_superuser "SELECT jobid FROM cron.job WHERE active ORDER BY jobid;")" || {
        log_warn "Could not read the background jobs; migrating with them running."
        return 1
    }
    [[ -n "$ids" ]] || return 0

    file="$(_cron_paused_file)"
    mkdir -p "$(dirname "$file")" 2>/dev/null || true
    # Written before pausing: if this run dies after the update below, the
    # next one knows what to resume.
    if ! printf '%s\n' "$ids" >"$file"; then
        log_warn "Could not write ${file}; migrating with background jobs running."
        return 1
    fi
    if ! n="$(_db_query_superuser "SELECT count(cron.alter_job(jobid, active := false)) FROM cron.job WHERE jobid IN ($(_cron_paused_ids));")" \
        || [[ -z "$n" ]]; then
        rm -f "$file"
        log_warn "Could not pause the background jobs; migrating with them running."
        return 1
    fi
    log_info "Paused ${n} background job(s) while migrating"

    # pg_cron does not stop a run in progress. Wait for it, within a limit:
    # past it, the lock timeout below keeps a migration from queueing forever.
    local waited=0 running
    while :; do
        running="$(_cron_running_jobs)" || running=""
        [[ -z "$running" ]] && break
        if (( waited >= SO_MIGRATION_JOB_WAIT )); then
            log_warn "Background jobs still running after ${SO_MIGRATION_JOB_WAIT}s; migrating anyway:"
            _cron_print_running "$running"
            break
        fi
        if (( waited == 0 )); then
            log_info "Waiting for running background jobs to finish:"
            _cron_print_running "$running"
        fi
        sleep 2
        waited=$(( waited + 2 ))
    done
    return 0
}

_cron_print_running() {
    local name pid secs
    while IFS='|' read -r name pid secs; do
        [[ -n "$name" ]] && log_info "    ${name} (pid ${pid}, running ${secs}s)"
    done <<<"$1"
}

# The SQLSTATE of the first error in a psql output file (run with
# VERBOSITY=verbose), or nothing.
_migration_sqlstate() {
    grep -m1 -oE 'ERROR:  [0-9A-Z]{5}:' "$1" 2>/dev/null | sed -E 's/ERROR:  ([0-9A-Z]{5}):/\1/'
}

# Sessions in a transaction that hold locks on tables, oldest first: after a
# lock timeout the migration's own transaction is gone, so pg_blocking_pids()
# can't name the blocker any more, but the session that held the lock usually
# still does. Names the pg_cron job when the session is one.
_migration_report_blockers() {
    local cron_join="" cron_name="NULL"
    if _cron_available; then
        cron_join="LEFT JOIN cron.job_run_details d ON d.job_pid = a.pid AND d.status = 'running'
                    LEFT JOIN cron.job j ON j.jobid = d.jobid"
        cron_name="'pg_cron: ' || j.jobname"
    fi
    local rows
    rows="$(_db_query_superuser "SELECT a.pid,
                                        coalesce(${cron_name}, nullif(a.application_name, ''), a.backend_type, '?'),
                                        extract(epoch FROM now() - a.xact_start)::int,
                                        left(regexp_replace(coalesce(a.query, ''), '\s+', ' ', 'g'), 120)
                                   FROM pg_stat_activity a
                                   ${cron_join}
                                  WHERE a.xact_start IS NOT NULL
                                    AND a.pid <> pg_backend_pid()
                                    AND a.datname = current_database()
                                    AND EXISTS (SELECT 1 FROM pg_locks l
                                                 WHERE l.pid = a.pid AND l.granted
                                                   AND l.locktype = 'relation')
                                  ORDER BY a.xact_start
                                  LIMIT 5;")" || rows=""
    if [[ -z "$rows" ]]; then
        log_warn "    No session holds table locks now; it has finished."
        return 0
    fi
    local pid who secs query
    while IFS='|' read -r pid who secs query; do
        [[ -n "$pid" ]] && log_warn "    waiting on pid ${pid} (${who}, ${secs}s): ${query}"
    done <<<"$rows"
}

# The versions of the given migration files that are not recorded yet, one per
# line, worked out by the database.
#
# This used to read every recorded version and compare in the shell. On some
# servers that read came back without a few rows now and then, so a migration
# applied long ago looked pending: its SQL ran again and only the tracking
# row's primary key stopped it, failing the update on a different file each
# time. Asking the database for what is missing returns only pending versions,
# and the end marker shows the answer arrived whole; an incomplete answer is
# read again. _apply_pending_migrations still checks each version in its own
# transaction before running it.
_migrations_pending_versions() {
    local marker="-- end of pending list --"
    local values="" f v
    for f in "$@"; do
        v="$(_migration_version "$(basename "$f")")"
        values+="${values:+,}('$(_sql_quote "$v")')"
    done
    local sql="SELECT v FROM (
                   SELECT f.v, 0 AS o FROM (VALUES ${values}) AS f(v)
                    WHERE NOT EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations m WHERE m.version = f.v)
                   UNION ALL SELECT '${marker}', 1) x
               ORDER BY o, v;"
    local out attempt
    for attempt in 1 2 3; do
        out="$(db_query "$sql")" || out=""
        if [[ "$(tail -n 1 <<<"$out")" == "$marker" ]]; then
            sed '$d' <<<"$out"
            return 0
        fi
        log_warn "Reading the pending migrations returned an incomplete answer ($(grep -c . <<<"$out") line(s)); reading again (${attempt}/3)."
        _log_to_file "[DEBUG] incomplete pending-migration answer: ${out}"
    done
    log_error "Could not read which migrations are pending: the database's answer was incomplete 3 times. Nothing was applied."
    return 1
}

# ---------------------------------------------------------------------------
# Release ledger (#44, app repo sentinel-ops#934/#935)
#
# The app ships supabase/releases.json: for each release, the migrations it
# contained (version, file, git blob SHA). Released migrations are immutable,
# and once a baseline covers old releases their files leave the checkout and
# stay reachable through the release tags. The installer therefore applies:
#
#   - every ledger version not recorded in schema_migrations: from the
#     checkout when the file is there (its blob must match the ledger), else
#     from `git show <tag>:supabase/migrations/<file>` (the blob is checked);
#   - every checkout file the ledger doesn't list (unreleased work on a
#     server tracking dev).
#
# No ledger (an older checkout, or `branch set` to an old branch): exactly the
# behaviour before the ledger. Everything is checked before anything is
# applied.
# ---------------------------------------------------------------------------

SO_LEDGER_FORMAT=1

_ledger_file() { printf '%s/supabase/releases.json' "$APP_DIR"; }

# 0: the ledger exists and this installer understands it. 1: there is none.
# 2: it exists but can't be used (message logged).
_ledger_check() {
    local file format
    file="$(_ledger_file)"
    [[ -f "$file" ]] || return 1
    if ! format="$(jq -er '.format' "$file" 2>/dev/null)"; then
        log_error "supabase/releases.json is not valid JSON or has no format; nothing was applied."
        return 2
    fi
    if [[ "$format" != "$SO_LEDGER_FORMAT" ]]; then
        log_error "supabase/releases.json has format ${format}; this installer understands format ${SO_LEDGER_FORMAT}."
        log_error "Update the installer first: sudo sentinel-ops self-update. Nothing was applied."
        return 2
    fi
    return 0
}

# Baselines (#45, app repo sentinel-ops#936). A release entry's `baseline`
# ({file, version, covers_through, fingerprint}) is one migration that builds
# what every migration up to release `covers_through` builds; its version sorts
# right after the last of them. Versions a recorded baseline covers count as
# recorded. Then, for each baseline not recorded:
#
#   - fresh database (no table in public, no ledger version recorded): the
#     newest baseline runs as a file and the versions it covers are skipped,
#     so nothing is read from tags;
#   - otherwise it is adopted at its place in version order, after the covered
#     versions still missing were applied: its row is recorded without running
#     its SQL. Before that, supabase/baselines/fingerprint.sql (from the tag of
#     the release that recorded the baseline) is compared with the recorded
#     fingerprint, but only when no later migration is recorded: the
#     fingerprint describes the schema of release `covers_through` exactly. A
#     mismatch warns and doesn't block (recording a row can't cause drift).
#
# Covered rows are never deleted: a rollback to an older image must still find
# every version it knows.
SO_LEDGER_JQ_DEFS='
def recorded_set: $rec | split("\n") | map(select(length > 0)) | map({(.): true}) | add // {};
def baselines: . as $l
  | [range(0; $l.releases | length) as $j | $l.releases[$j] | select(.baseline != null)
     | .baseline + {tag, k: ([range(0; $l.releases | length)
                              | select($l.releases[.].version == $l.releases[$j].baseline.covers_through)] | first)}];
def covered($b): . as $l
  | if $b.k == null then [] else [range(0; $b.k + 1) | $l.releases[.] | (.migrations[].version), (.baseline // empty | .version)] end;
def satisfied($r): . as $l
  | (($r | keys) + [baselines[] | select($r[.version]) | . as $b | $l | covered($b)[]]) | map({(.): true}) | add // {};
'

# The plan for the baselines, one tab-separated line each:
#   error    <message>
#   baseline <file>                       every baseline file the ledger names
#   have     <version>                    recorded, or covered by a baseline
#   fresh    <file> <version>             run this baseline as a file
#   adopt    <file> <version> <tag> <covers_through> <fingerprint or empty>
#
#   _ledger_plan <recorded versions file> <1 if the database is empty>
_ledger_plan() {
    jq -r --arg rec "$(cat "$1")" --arg fresh "$2" "${SO_LEDGER_JQ_DEFS}"'
        recorded_set as $r
        | baselines as $bs
        | satisfied($r) as $have
        | ([.releases[] | (.migrations[].version), (.baseline // empty | .version)] | all($r[.] | not)) as $none
        | ($fresh == "1" and ($bs | length) > 0 and $none) as $isfresh
        | ($r | keys) as $rk
        | ($bs[] | select(.k == null)
            | "error\tThe baseline \(.file) (\(.tag)) covers release \(.covers_through), which supabase/releases.json does not list."),
          ($bs[] | "baseline\t\(.file)"),
          ($have | keys[] | "have\t\(.)"),
          (if $isfresh then
              $bs[-1] as $n | "fresh\t\($n.file)\t\($n.version)", (covered($n)[] | "have\t\(.)")
           else
              $bs[] | select($have[.version] | not) | . as $b
              | "adopt\t\(.file)\t\(.version)\t\(.tag)\t\(.covers_through)\t\(if any($rk[]; . > $b.version) then "" else .fingerprint end)"
           end)' "$(_ledger_file)" | tr -d '\r'
}

# 0 when the database has no table in public (a fresh install). Unreadable
# counts as not empty: the baseline then isn't run, and nothing is lost.
_db_is_empty() {
    local n
    n="$(db_query "SELECT count(*) FROM pg_catalog.pg_tables WHERE schemaname = 'public';")" || return 1
    [[ "$(tr -d '\r' <<<"$n")" == "0" ]]
}

# One line per released migration, in ledger order: <tag>\t<version>\t<file>\t<blob>
_ledger_rows() {
    # tr: jq builds for Windows end lines with CRLF.
    jq -r '.releases[] | .tag as $t | .migrations[] | [$t, .version, .file, .blob] | @tsv' "$(_ledger_file)" \
        | tr -d '\r'
}

# The git blob SHAs of checkout files (paths relative to APP_DIR, one per
# line on stdin), hashed through .gitattributes like the commit's own blobs.
_ledger_hash_checkout() {
    git -C "$APP_DIR" hash-object --stdin-paths
}

# Build the list of files to consider for migration. Prints one path per line:
# the checkout's files plus, for ledger versions whose file was retired, a copy
# taken from the release tag into <tmpdir>. Fails, with the reason logged,
# before anything is applied: a released file edited in the checkout, a tag
# that is missing, or a tag whose file doesn't match the ledger.
#
#   _ledger_candidates <migrations dir> <tmpdir> <recorded versions file> <1 if the database is empty>
#
# Writes "<file>\t<origin>" lines to <tmpdir>/origins for the apply log, and
# the baselines to record without running them to <tmpdir>/adopt
# ("<file>\t<version>\t<tag>\t<covers_through>\t<fingerprint>").
_ledger_candidates() {
    local dir="$1" tmp="$2" recorded="$3" empty="${4:-0}"
    local rows plan tag version file blob rel actual
    rows="$(_ledger_rows)" || { log_error "Could not read supabase/releases.json."; return 1; }
    plan="$(_ledger_plan "$recorded" "$empty")" || { log_error "Could not read the baselines in supabase/releases.json."; return 1; }

    : >"${tmp}/origins"; : >"${tmp}/adopt"
    local -A listed=() have=() is_baseline=()
    local check_paths=() check_blobs=() check_tags=() bad=0
    local kind a b c d e
    while IFS=$'\t' read -r kind a b c d e; do
        case "$kind" in
            error) log_error "$a"; bad=1 ;;
            baseline) listed["$a"]=1; is_baseline["$a"]=1 ;;
            have) have["$a"]=1 ;;
            fresh)
                if [[ -f "${dir}/${a}" ]]; then
                    printf '%s\n' "${dir}/${a}"
                    printf '%s\tbaseline, on an empty database\n' "$a" >>"${tmp}/origins"
                else
                    log_error "The baseline ${a} is not in the checkout; a fresh database is built from it."
                    bad=1
                fi
                ;;
            adopt)
                # Only its version and name are needed: retired baselines are
                # stood in for by an empty file of the same name.
                if [[ -f "${dir}/${a}" ]]; then printf '%s\n' "${dir}/${a}"; else : >"${tmp}/${a}"; printf '%s\n' "${tmp}/${a}"; fi
                printf '%s\t%s\t%s\t%s\t%s\n' "$a" "$b" "$c" "$d" "$e" >>"${tmp}/adopt"
                printf '%s\tbaseline of release %s, recorded without running it\n' "$a" "$d" >>"${tmp}/origins"
                ;;
        esac
    done <<<"$plan"

    while IFS=$'\t' read -r tag version file blob; do
        [[ -n "$file" ]] || continue
        listed["$file"]=1
        [[ -n "${have[$version]:-}" ]] && continue
        if [[ -f "${dir}/${file}" ]]; then
            check_paths+=("supabase/migrations/${file}")
            check_blobs+=("$blob")
            check_tags+=("$tag")
            printf '%s\tfrom checkout\n' "$file" >>"${tmp}/origins"
            continue
        fi
        # Retired from the checkout: take it from its release tag.
        rel="supabase/migrations/${file}"
        if ! git -C "$APP_DIR" rev-parse -q --verify "refs/tags/${tag}^{commit}" >/dev/null 2>&1; then
            log_error "${file} (release ${tag}) is not in the checkout, and the tag ${tag} is missing."
            log_error "Fetch the release tags (git -C ${APP_DIR} fetch --tags origin) and run the update again."
            bad=1; continue
        fi
        actual="$(git -C "$APP_DIR" rev-parse -q --verify "${tag}:${rel}" 2>/dev/null)" || actual=""
        if [[ "$actual" != "$blob" ]]; then
            log_error "${file} at ${tag} does not match supabase/releases.json (blob ${actual:-missing}, recorded ${blob})."
            bad=1; continue
        fi
        git -C "$APP_DIR" cat-file blob "$actual" >"${tmp}/${file}" || { bad=1; continue; }
        printf '%s\n' "${tmp}/${file}"
        printf '%s\tfrom %s\n' "$file" "$tag" >>"${tmp}/origins"
    done <<<"$rows"

    if (( ${#check_paths[@]} > 0 )); then
        local hashes i
        hashes="$(printf '%s\n' "${check_paths[@]}" | _ledger_hash_checkout)" || {
            log_error "Could not hash the migration files in ${APP_DIR}."; return 1; }
        mapfile -t hashes <<<"$hashes"
        for (( i = 0; i < ${#check_paths[@]}; i++ )); do
            if [[ "${hashes[i]:-}" != "${check_blobs[i]}" ]]; then
                log_error "$(basename "${check_paths[i]}") was released in ${check_tags[i]} but differs from it in ${APP_DIR}."
                log_error "Released migrations never change; the checkout was edited by hand. Inspect it with: git -C ${APP_DIR} status"
                bad=1
            fi
        done
    fi
    (( bad == 0 )) || { log_error "Nothing was applied."; return 1; }

    # The checkout's files: released ones not yet recorded were checked
    # above; unreleased ones (not in the ledger) are used as they are.
    local f base
    while IFS= read -r f; do
        base="$(basename "$f")"
        # Baselines were listed above when this database needs them.
        [[ -n "${is_baseline[$base]:-}" ]] && continue
        [[ -n "${listed[$base]:-}" ]] || printf '%s\tunreleased, from checkout\n' "$base" >>"${tmp}/origins"
        printf '%s\n' "$f"
    done < <(find "$dir" -maxdepth 1 -name '*.sql' -type f)
}

# The recorded migration versions, one per line. Fails if they can't be read.
_migrations_recorded_versions() {
    local marker="-- end of recorded list --" out attempt
    for attempt in 1 2 3; do
        out="$(db_query "SELECT v FROM (SELECT version AS v, 0 AS o FROM supabase_migrations.schema_migrations UNION ALL SELECT '${marker}', 1) x ORDER BY o, v;")" || out=""
        if [[ "$(tail -n 1 <<<"$out")" == "$marker" ]]; then
            sed '$d' <<<"$out" | tr -d '\r'
            return 0
        fi
    done
    return 1
}

# The database's release, for status and repair check. Never fails a deploy:
# prints a one-line description, or nothing when there is no ledger.
#
#   "release 1.0.0 (+2 unreleased migrations)"
#   "release 1.0.0, behind: target 1.2.0"
#   "no release yet; target 1.0.0"
migrations_release_status() {
    _ledger_check >/dev/null 2>&1
    case "$?" in
        1) return 0 ;;
        2) printf 'unknown (supabase/releases.json not readable by this installer)'; return 0 ;;
    esac
    local recorded
    recorded="$(_migrations_recorded_versions 2>/dev/null)" || { printf 'unknown (database not readable)'; return 0; }
    # Versions a recorded baseline covers count as recorded (a server built
    # from the baseline has only its row), and a baseline's own as released.
    jq -r --arg rec "$recorded" "${SO_LEDGER_JQ_DEFS}"'
        ($rec | split("\n") | map(select(length > 0))) as $r
        | satisfied(recorded_set) as $have
        | .releases as $rels
        | ([$rels[] | (.migrations[].version), (.baseline // empty | .version)] | map({(.): true}) | add // {}) as $released
        | ($rels | length) as $n
        | if $n == 0 then "no release recorded in supabase/releases.json yet"
          else
            # The release before the first one with a version not recorded.
            ([range(0; $n) | select(any($rels[.].migrations[]; $have[.version] | not))] | first) as $k
            | (if $k == null then $n - 1 elif $k == 0 then null else $k - 1 end) as $at
            | ($r | map(select($released[.] | not)) | length) as $extra
            | (if $at == null then "no release yet" else "release \($rels[$at].version)" end) as $where
            | if $at == $n - 1 then
                $where + (if $extra > 0 then " (+\($extra) unreleased migration\(if $extra == 1 then "" else "s" end))" else "" end)
              else
                $where + (if $at == null then "; target " else ", behind: target " end) + $rels[$n - 1].version
              end
          end' "$(_ledger_file)" 2>/dev/null | tr -d '\r'
}

# Apply every pending migration, in filename order.
#
# Each migration runs in a single transaction together with the row that
# records it, so a failed migration leaves neither partial schema changes nor a
# bogus tracking entry. Background jobs are paused for the duration (#33).
deploy_migrations() {
    local dir="${APP_DIR}/supabase/migrations"
    [[ -d "$dir" ]] || { log_error "No migrations directory at ${dir}"; return 1; }

    _db_container >/dev/null || return 1

    if ! _migrations_ensure_table; then
        log_error "Could not create the migration tracking table."
        return 1
    fi

    # Before the early return below, so an already-current database still gets
    # it. Not fatal: see db_ensure_replication_role_grant.
    db_ensure_replication_role_grant || true

    # Background jobs a killed earlier run left paused, also when nothing is
    # pending now (#33).
    cron_jobs_resume_paused || true

    local files=() f ledger_rc=0 ledger_tmp=""
    _ledger_check || ledger_rc=$?
    (( ledger_rc == 2 )) && return 1
    if (( ledger_rc == 0 )); then
        # With a ledger, retired migrations come from their release tags and
        # released files are checked against their recorded blobs.
        local recorded
        recorded="$(mktemp)"
        if ! _migrations_recorded_versions >"$recorded"; then
            log_error "Could not read which migrations are recorded. Nothing was applied."
            rm -f "$recorded"; return 1
        fi
        ledger_tmp="$(mktemp -d)"
        local listing empty=0
        _db_is_empty && empty=1
        if ! listing="$(_ledger_candidates "$dir" "$ledger_tmp" "$recorded" "$empty")"; then
            rm -rf "$recorded" "$ledger_tmp"; return 1
        fi
        rm -f "$recorded"
        while IFS= read -r f; do [[ -n "$f" ]] && files+=("$f"); done < <(
            # Sorted by file name (the version), wherever the file lives.
            while IFS= read -r f; do [[ -n "$f" ]] && printf '%s\t%s\n' "$(basename "$f")" "$f"; done <<<"$listing" \
                | LC_ALL=C sort -t $'\t' -k1,1 | cut -f2-)
        SO_MIGRATION_ORIGINS="${ledger_tmp}/origins"
        SO_MIGRATION_ADOPT="${ledger_tmp}/adopt"
    else
        while IFS= read -r f; do files+=("$f"); done < <(find "$dir" -maxdepth 1 -name '*.sql' -type f | LC_ALL=C sort)
    fi
    local rc=0
    _deploy_migration_files "${files[@]}" || rc=$?
    SO_MIGRATION_ORIGINS=""; SO_MIGRATION_ADOPT=""
    [[ -n "$ledger_tmp" ]] && rm -rf "$ledger_tmp"
    return "$rc"
}

# Where each file came from, for the apply log ("<file>\t<origin>" lines);
# empty without a ledger.
SO_MIGRATION_ORIGINS=""

_migration_origin() {
    [[ -n "$SO_MIGRATION_ORIGINS" && -f "$SO_MIGRATION_ORIGINS" ]] || return 0
    awk -F'\t' -v f="$1" '$1 == f { printf " (%s)", $2; exit }' "$SO_MIGRATION_ORIGINS"
}

# Baselines to record without running them ("<file>\t<version>\t<tag>\t
# <covers_through>\t<fingerprint>" lines); empty without a ledger.
SO_MIGRATION_ADOPT=""

# Written when a baseline's fingerprint didn't match: "<release>\t<lines file>".
# status and repair check show it; a later match removes it.
_schema_differs_file() { printf '%s/schema-differs' "${STATE_DIR:-${INSTALL_DIR:-/opt/sentinel-ops}/.state}"; }

# The adopt line for a file, or nothing.
_migration_adopt_row() {
    [[ -n "$SO_MIGRATION_ADOPT" && -f "$SO_MIGRATION_ADOPT" ]] || return 0
    awk -F'\t' -v f="$1" '$1 == f { print; exit }' "$SO_MIGRATION_ADOPT"
}

# Compare the schema with a baseline's recorded fingerprint. Never fails:
# warns, and keeps the lines for a diff against a build of the release.
#
#   _baseline_compare <version> <tag> <covers_through> <fingerprint>
_baseline_compare() {
    local version="$1" tag="$2" release="$3" want="$4" sql lines got state
    if [[ -z "$want" ]]; then
        log_info "  Fingerprint not compared: this database already has migrations newer than release ${release}."
        return 0
    fi
    # The fingerprint was taken with the release's own fingerprint.sql.
    sql="$(git -C "$APP_DIR" show "${tag}:supabase/baselines/fingerprint.sql" 2>/dev/null)" \
        || sql="$(cat "${APP_DIR}/supabase/baselines/fingerprint.sql" 2>/dev/null)" || sql=""
    if [[ -z "$sql" ]]; then
        log_warn "  Fingerprint not compared: supabase/baselines/fingerprint.sql is in neither ${tag} nor the checkout."
        return 0
    fi
    lines="$(mktemp)"
    if ! db_psql -X -q -At <<<"$sql" >"$lines" 2>>"${SO_LOG_FILE:-/dev/null}"; then
        log_warn "  Fingerprint not compared: running fingerprint.sql failed (see ${SO_LOG_FILE:-the log})."
        rm -f "$lines"; return 0
    fi
    got="sha256:$(sha256sum <"$lines" | cut -d' ' -f1)"
    state="$(_schema_differs_file)"
    if [[ "$got" == "$want" ]]; then
        log_ok "  Schema matches release ${release} (fingerprint ${want:7:12})"
        rm -f "$lines" "$state"
        return 0
    fi
    local keep
    keep="$(dirname "$state")/schema-${release}.lines"
    mkdir -p "$(dirname "$state")" 2>/dev/null
    mv "$lines" "$keep" 2>/dev/null || keep="$lines"
    printf '%s\t%s\n' "$release" "$keep" >"$state" 2>/dev/null
    log_warn "  The schema differs from release ${release}: fingerprint ${got:7:12}, recorded ${want:7:12}."
    log_warn "  It differed before this update: recording the baseline changes no schema. Recorded anyway."
    log_warn "  The schema's lines are in ${keep}; diff them with the output of supabase/baselines/fingerprint.sql on a fresh install of ${release}."
    _log_to_file "[WARN] schema differs from release ${release}: got ${got}, recorded ${want}, lines in ${keep}"
    return 0
}

# Record a baseline without running it, on a database that already has what it
# builds. One transaction; an existing row is left alone.
#
#   _migration_adopt <file> <version> <name>
_migration_adopt() {
    local base="$1" version="$2" name="$3" row tag release fingerprint
    row="$(_migration_adopt_row "$base")"
    IFS=$'\t' read -r _ _ tag release fingerprint <<<"$row"
    _baseline_compare "$version" "$tag" "$release" "$fingerprint"
    printf "INSERT INTO supabase_migrations.schema_migrations (version, name, statements) VALUES ('%s', '%s', '{}') ON CONFLICT (version) DO NOTHING;\n" \
        "$(_sql_quote "$version")" "$(_sql_quote "$name")" \
        | db_psql --single-transaction -q 2>&1 >/dev/null | tee -a "${SO_LOG_FILE:-/dev/null}" | sed 's/^/        /' >&2
    return "${PIPESTATUS[1]}"
}

# The pending part of deploy_migrations: the files given, in order.
_deploy_migration_files() {
    local files=("$@") f
    if (( ${#files[@]} == 0 )); then
        log_warn "No migration files found in ${APP_DIR}/supabase/migrations"
        return 0
    fi

    # Two files sharing a version would leave one silently unapplied: the
    # first is recorded, and the second then looks already applied.
    local dups
    dups="$(_migration_duplicate_versions "${files[@]}")"
    if [[ -n "$dups" ]]; then
        log_error "Several migration files share a version prefix; each version must be unique:"
        local v
        while IFS= read -r v; do
            for f in "${files[@]}"; do
                [[ "$(_migration_version "$(basename "$f")")" == "$v" ]] && printf '        %s\n' "$(basename "$f")" >&2
            done
        done <<<"$dups"
        log_error "Give one file of each pair a new, later version (keep the one already applied) and retry. Nothing was applied."
        return 1
    fi

    local pending_versions
    pending_versions="$(_migrations_pending_versions "${files[@]}")" || return 1

    local pending=() base version
    for f in "${files[@]}"; do
        base="$(basename "$f")"
        version="$(_migration_version "$base")"
        if grep -qxF -- "$version" <<<"$pending_versions"; then
            pending+=("$f")
        else
            log_debug "already applied: ${base}"
        fi
    done

    if (( ${#pending[@]} == 0 )); then
        log_ok "Database schema up to date (${#files[@]} migrations already applied)"
        return 0
    fi

    cron_jobs_pause_for_migrations || true
    log_info "Applying ${#pending[@]} pending migration(s)..."
    local rc=0
    _apply_pending_migrations "${pending[@]}" || rc=$?
    # Whatever happened above. A failure here leaves the state file for the
    # next update or `repair apply`.
    cron_jobs_resume_paused || true
    return "$rc"
}

# Apply the given migration files in order; stops at the first failure.
_apply_pending_migrations() {
    local count=0 skipped=0 out rc f base version attempt sqlstate delay
    out="$(mktemp)"
    for f in "$@"; do
        base="$(basename "$f")"
        version="$(_migration_version "$base")"
        local name
        name="$(_migration_name "$base")"

        log_info "  ${base}$(_migration_origin "$base")"
        if [[ -n "$(_migration_adopt_row "$base")" ]]; then
            if ! _migration_adopt "$base" "$version" "$name"; then
                log_error "Could not record the baseline ${base}. Applied before the failure: ${count} migration(s)."
                rm -f "$out"; return 1
            fi
            count=$(( count + 1 ))
            continue
        fi
        attempt=0; sqlstate=""
        while :; do
            # -f - makes psql prefix each message with the input line, -b
            # echoes the failing statement, and verbose errors carry the
            # SQLSTATE. A lock wait longer than the timeout fails the
            # transaction (55P03) instead of queueing everyone behind it.
            rc=0
            {
                # On the file's first line, so psql's line numbers still match
                # the file: if the version is already recorded, stop before any
                # of its SQL runs (SOMIG) instead of running it again.
                printf 'DO $so_guard$ BEGIN IF EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = %s%s%s) THEN RAISE EXCEPTION %sAlready recorded%s USING ERRCODE = %sSOMIG%s; END IF; END $so_guard$; ' \
                    "'" "$(_sql_quote "$version")" "'" "'" "'" "'" "'"
                cat "$f"
                printf '\nINSERT INTO supabase_migrations.schema_migrations (version, name) VALUES (%s%s%s, %s%s%s);\n' \
                    "'" "$(_sql_quote "$version")" "'" "'" "$(_sql_quote "$name")" "'"
            } | SO_DB_PGOPTIONS="-c lock_timeout=${SO_MIGRATION_LOCK_TIMEOUT}" \
                db_psql --single-transaction -q -b -v VERBOSITY=verbose -f - >"$out" 2>&1 || rc=$?

            if [[ -s "$out" ]]; then
                _log_to_file "[DEBUG] psql output for ${base} (exit ${rc}, attempt $(( attempt + 1 ))):"
                [[ -n "$SO_LOG_FILE" ]] && sed 's/^/    /' "$out" 2>/dev/null >>"$SO_LOG_FILE"
            fi
            (( rc == 0 )) && break

            sqlstate="$(_migration_sqlstate "$out")"
            [[ "$sqlstate" == "SOMIG" ]] && break
            [[ "$sqlstate" == "55P03" || "$sqlstate" == "40P01" ]] || break
            if (( attempt >= SO_MIGRATION_LOCK_RETRIES )); then
                log_error "  Still blocked after ${SO_MIGRATION_LOCK_RETRIES} retries:"
                _migration_report_blockers
                break
            fi
            attempt=$(( attempt + 1 ))
            delay=$(( SO_MIGRATION_RETRY_DELAY * (1 << (attempt - 1)) ))
            if [[ "$sqlstate" == "55P03" ]]; then
                log_warn "  A lock was not free within ${SO_MIGRATION_LOCK_TIMEOUT}; rolled back, retry ${attempt}/${SO_MIGRATION_LOCK_RETRIES} in ${delay}s"
            else
                log_warn "  Deadlock with another session; rolled back, retry ${attempt}/${SO_MIGRATION_LOCK_RETRIES} in ${delay}s"
            fi
            _migration_report_blockers
            sleep "$delay"
        done

        if (( rc != 0 )) && [[ "$sqlstate" == "SOMIG" ]]; then
            log_warn "  Already recorded; skipped without running it."
            skipped=$(( skipped + 1 ))
            continue
        fi

        if (( rc != 0 )); then
            _migration_report_failure "$f" "$out" "$rc"
            log_error "The transaction was rolled back; the database is unchanged by this migration."
            log_error "Applied before the failure: ${count} migration(s)."
            [[ -n "$SO_LOG_FILE" ]] && log_error "Full psql output: ${SO_LOG_FILE}"
            rm -f "$out"
            return 1
        fi
        count=$(( count + 1 ))
    done
    rm -f "$out"

    log_ok "Applied ${count} migration(s)"
    (( skipped > 0 )) && log_warn "${skipped} migration(s) listed as pending were already recorded and were skipped."
    return 0
}

migrations_applied_count() {
    db_query "SELECT count(*) FROM supabase_migrations.schema_migrations;" 2>/dev/null || printf '?'
}

# The versions deploy_migrations would still apply, one per line; nothing when
# the schema is current. Fails when the database can't be read. Checkout files,
# plus with a ledger every released version and baseline, minus what is
# recorded or covered by a recorded baseline: a count of rows against files
# would be wrong on a server built from a baseline.
migrations_pending() {
    local dir="${APP_DIR}/supabase/migrations" recorded want have ledger_rc=0 rec_file f
    recorded="$(_migrations_recorded_versions)" || return 1
    want="$(find "$dir" -maxdepth 1 -name '*.sql' -type f 2>/dev/null \
            | while IFS= read -r f; do _migration_version "$(basename "$f")"; printf '\n'; done)"
    _ledger_check >/dev/null 2>&1 || ledger_rc=$?
    (( ledger_rc == 2 )) && return 1
    if (( ledger_rc == 0 )); then
        want+=$'\n'"$(jq -r '.releases[] | (.migrations[].version), (.baseline // empty | .version)' "$(_ledger_file)" | tr -d '\r')"
        rec_file="$(mktemp)"
        printf '%s\n' "$recorded" >"$rec_file"
        have="$(_ledger_plan "$rec_file" 0 | awk -F'\t' '$1 == "have" { print $2 }')" || { rm -f "$rec_file"; return 1; }
        rm -f "$rec_file"
    else
        have="$recorded"
    fi
    LC_ALL=C comm -23 <(grep . <<<"$want" | LC_ALL=C sort -u) <(grep . <<<"$have" | LC_ALL=C sort -u)
}

# ---------------------------------------------------------------------------
# Edge functions
#
# On a self-hosted stack the edge runtime serves whatever is mounted at
# supabase/volumes/functions. Deploying therefore means syncing the repository's
# functions into that volume and restarting the runtime - `supabase functions
# deploy` targets the hosted platform and does not apply here.
# ---------------------------------------------------------------------------

_functions_service() {
    local s
    for s in functions edge-runtime deno-relay; do
        if supabase_compose config --services 2>/dev/null | grep -qx "$s"; then
            printf '%s' "$s"; return 0
        fi
    done
    printf 'functions'
}

deploy_functions() {
    local src="${APP_DIR}/supabase/functions"
    local dest="${SUPABASE_DIR}/volumes/functions"

    [[ -d "$src" ]] || { log_error "No functions directory at ${src}"; return 1; }
    mkdir -p "$dest"

    # Enumerate the functions: every immediate subdirectory holding an entry
    # point. Directories starting with _ are shared code, not functions.
    local names=() d base
    while IFS= read -r d; do
        base="$(basename "$d")"
        [[ "$base" == _* ]] && continue
        if [[ -f "${d}/index.ts" || -f "${d}/index.js" || -f "${d}/mod.ts" ]]; then
            names+=("$base")
        fi
    done < <(find "$src" -mindepth 1 -maxdepth 1 -type d | LC_ALL=C sort)

    if (( ${#names[@]} == 0 )); then
        log_warn "No deployable edge functions found in ${src}"
    else
        log_info "Deploying ${#names[@]} edge function(s): ${names[*]}"
    fi

    # The stack ships a `main` bootstrap function that routes requests to the
    # others. It is infrastructure, not application code, so it is preserved.
    local preserved=""
    if [[ -d "${dest}/main" && ! -d "${src}/main" ]]; then
        preserved="$(mktemp -d)"
        cp -a "${dest}/main" "${preserved}/main"
    fi

    # Replace the application functions wholesale so a function deleted from
    # the repository also disappears from the deployment.
    local keep
    for d in "$dest"/*/; do
        [[ -d "$d" ]] || continue
        keep="$(basename "$d")"
        [[ "$keep" == "main" ]] && continue
        rm -rf "$d"
    done

    cp -a "${src}/." "${dest}/" || { log_error "Could not copy functions into ${dest}"; return 1; }

    if [[ -n "$preserved" && -d "${preserved}/main" && ! -d "${dest}/main" ]]; then
        cp -a "${preserved}/main" "${dest}/main"
    fi
    [[ -n "$preserved" ]] && rm -rf "$preserved"

    # Restart the runtime so it picks up the new code.
    local svc
    svc="$(_functions_service)"
    log_info "Restarting the edge runtime (${svc})..."
    if ! run_logged "restart ${svc}" bash -c \
        "$(_supabase_compose_cmd) up -d --force-recreate ${svc}"; then
        log_error "Could not restart the edge runtime."
        return 1
    fi

    # Confirm it actually came back up; a syntax error in a function can stop
    # the runtime from booting at all.
    if ! wait_for 60 3 supabase_service_running "$svc"; then
        log_error "The edge runtime did not stay running after deployment."
        docker logs --tail 40 "$(supabase_container_id "$svc")" 2>&1 | tail -n 40 >&2 || true
        return 1
    fi

    state_set APP_FUNCTIONS "${names[*]:-none}"
    log_ok "Edge functions deployed"
    return 0
}
