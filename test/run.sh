#!/usr/bin/env bash
# Backup/restore scenarios against the services of test/compose.yml; started by ./dev test.
set -euo pipefail
# Keeps errexit inside $(...), e.g. in backup_and_check.
shopt -s inherit_errexit

export COMPOSE_FILE="${COMPOSE_FILE:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/compose.yml}"
export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-postgres-backup-test}"

BUCKET="backups"
ALL_SCENARIOS=(
    plain_roundtrip
    encrypted_roundtrip
    legacy_plain_restore_with_key
    encrypted_restore_without_key_fails
    encrypted_restore_wrong_key_fails
    restore_sql_error_fails
    legacy_missing_owner_restore
    restore_invalid_on_error_stop_fails
)

log() {
    echo "--- $*"
}

psql_in() {
    local db="$1"
    shift
    docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d "$db" -Atq "$@"
}

seed_source() {
    psql_in source <<'SQL'
DROP TABLE IF EXISTS orders;
DROP TABLE IF EXISTS customers;
CREATE TABLE customers (
    id serial PRIMARY KEY,
    name text NOT NULL,
    city text
);
CREATE TABLE orders (
    id serial PRIMARY KEY,
    customer_id int NOT NULL REFERENCES customers(id),
    amount numeric(10, 2) NOT NULL,
    note text
);
INSERT INTO customers (name, city) VALUES
    ('Müller GmbH', 'Würzburg'),
    ('O''Brien & Söhne', NULL),
    ('Tab	and "quotes"', 'Köln');
INSERT INTO orders (customer_id, amount, note)
SELECT 1 + (g % 3), g * 1.25, 'order ' || g FROM generate_series(1, 500) AS g;
SQL
}

reset_target() {
    docker compose exec -T db dropdb -U postgres --if-exists target
    docker compose exec -T db createdb -U postgres target
}

fingerprint() {
    psql_in "$1" <<'SQL'
SELECT 'customers', count(*), md5(coalesce(string_agg(c::text, '|' ORDER BY id), '')) FROM customers c;
SELECT 'orders', count(*), md5(coalesce(string_agg(o::text, '|' ORDER BY id), '')) FROM orders o;
SELECT 'customers_id_seq', last_value FROM customers_id_seq;
SELECT 'orders_id_seq', last_value FROM orders_id_seq;
SQL
}

run_backup() {
    local s3_path="$1"
    shift
    docker compose run --rm -e POSTGRES_BACKUP_AWS_S3_PATH="$s3_path" "$@" backup
}

run_restore() {
    local s3_path="$1" dumpfile="$2"
    shift 2
    docker compose run --rm \
        -e POSTGRES_RESTORE_AWS_S3_PATH="$s3_path" \
        -e POSTGRES_RESTORE_DUMPFILE="$dumpfile" \
        "$@" restore
}

# Prints the single object name below the path; fails on zero or several.
single_object() {
    local s3_path="$1" listing
    listing="$(docker compose run --rm -T s3-cli s3 ls "s3://$BUCKET/$s3_path/" | awk '{print $4}')"
    if [ "$(printf '%s\n' "$listing" | grep -c .)" -ne 1 ]; then
        echo "expected exactly one object below s3://$BUCKET/$s3_path/, got: [$listing]" >&2
        return 1
    fi
    echo "$listing"
}

# Uploads stdin as is, bypassing the backup image (hand-made or legacy dumps).
upload_object() {
    docker compose run --rm -T s3-cli s3 cp - "s3://$BUCKET/$1"
}

# Plain dump as the old image made it: with owners and grants, uploaded as plain gzip.
legacy_dump() {
    docker compose exec -T db pg_dump -U postgres -d source
}

legacy_object_name() {
    echo "$(date +"%Y%m%d_%H%M%S")_dump_db_source.sql.gz"
}

fetch_raw_object() {
    docker compose run --rm -T s3-cli s3 cp "s3://$BUCKET/$1" -
}

assert_object_is_gzip() {
    fetch_raw_object "$1" | gzip -t
}

# Fresh random libsodium key per call; never a real key.
new_key() {
    if command -v openssl >/dev/null; then
        openssl rand -base64 32
    else
        head -c 32 /dev/urandom | base64
    fi
}

# The raw object must be ciphertext: no gzip, no seed value in clear text.
assert_object_is_encrypted() {
    local raw
    raw="$(mktemp)"
    fetch_raw_object "$1" >"$raw"
    if [ ! -s "$raw" ]; then
        echo "object $1 is empty" >&2
        rm -f "$raw"
        return 1
    fi
    if gzip -t "$raw" 2>/dev/null; then
        echo "object $1 is a valid gzip, expected ciphertext" >&2
        rm -f "$raw"
        return 1
    fi
    if grep -aq 'Würzburg' "$raw"; then
        echo "object $1 contains plaintext seed data" >&2
        rm -f "$raw"
        return 1
    fi
    rm -f "$raw"
}

assert_target_is_empty() {
    local tables
    tables="$(psql_in target -c "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'")"
    if [ "$tables" != "0" ]; then
        echo "target has $tables table(s), expected none" >&2
        return 1
    fi
}

# Backs up with the given key (empty = none) and checks the stored object; prints its name.
backup_and_check() {
    local s3_path="$1" key="$2" object
    if [ -n "$key" ]; then
        run_backup "$s3_path" -e POSTGRES_BACKUP_LIBSODIUM_KEY="$key" >&2
    else
        run_backup "$s3_path" >&2
    fi
    object="$(single_object "$s3_path")"
    log "object in bucket: $object" >&2
    [[ "$object" == *.sql.gz ]] || { echo "object $object is not a .sql.gz" >&2; return 1; }
    if [ -n "$key" ]; then
        assert_object_is_encrypted "$s3_path/$object"
    else
        assert_object_is_gzip "$s3_path/$object"
    fi
    echo "$object"
}

# Runs the restore, prints its combined output and keeps it in RESTORE_OUTPUT.
capture_restore() {
    local rc=0
    RESTORE_OUTPUT="$(run_restore "$@" 2>&1)" || rc=$?
    printf '%s\n' "$RESTORE_OUTPUT"
    return $rc
}

expect_restore_failure() {
    if capture_restore "$@"; then
        echo "restore unexpectedly succeeded" >&2
        return 1
    fi
    log "restore failed as expected"
}

assert_restore_output_contains() {
    if ! grep -qF -- "$1" <<<"$RESTORE_OUTPUT"; then
        echo "restore output lacks: $1" >&2
        return 1
    fi
}

assert_target_matches_source() {
    local source_fp target_fp
    source_fp="$(fingerprint source)"
    target_fp="$(fingerprint target)"
    echo "$source_fp"
    if [ "$source_fp" != "$target_fp" ]; then
        echo "target differs from source:" >&2
        diff <(echo "$source_fp") <(echo "$target_fp") >&2 || true
        return 1
    fi
}

scenario_plain_roundtrip() {
    local s3_path="plain_roundtrip" object
    seed_source
    reset_target
    object="$(backup_and_check "$s3_path" "")"
    run_restore "$s3_path" "$object"
    assert_target_matches_source
}

scenario_encrypted_roundtrip() {
    local s3_path="encrypted_roundtrip" key object
    key="$(new_key)"
    seed_source
    reset_target
    object="$(backup_and_check "$s3_path" "$key")"
    run_restore "$s3_path" "$object" -e POSTGRES_RESTORE_LIBSODIUM_KEY="$key"
    assert_target_matches_source
}

scenario_legacy_plain_restore_with_key() {
    local s3_path="legacy_plain_restore_with_key" key object
    key="$(new_key)"
    object="$(legacy_object_name)"
    seed_source
    reset_target
    legacy_dump | gzip | upload_object "$s3_path/$object"
    assert_object_is_gzip "$s3_path/$object"
    run_restore "$s3_path" "$object" -e POSTGRES_RESTORE_LIBSODIUM_KEY="$key"
    assert_target_matches_source
}

scenario_encrypted_restore_without_key_fails() {
    local s3_path="encrypted_restore_without_key_fails" key object
    key="$(new_key)"
    seed_source
    reset_target
    object="$(backup_and_check "$s3_path" "$key")"
    expect_restore_failure "$s3_path" "$object"
    assert_target_is_empty
}

scenario_encrypted_restore_wrong_key_fails() {
    local s3_path="encrypted_restore_wrong_key_fails" key wrong_key object
    key="$(new_key)"
    wrong_key="$(new_key)"
    seed_source
    reset_target
    object="$(backup_and_check "$s3_path" "$key")"
    expect_restore_failure "$s3_path" "$object" -e POSTGRES_RESTORE_LIBSODIUM_KEY="$wrong_key"
    assert_target_is_empty
}

scenario_restore_sql_error_fails() {
    local s3_path="restore_sql_error_fails" object="broken.sql.gz"
    reset_target
    gzip <<'SQL' | upload_object "$s3_path/$object"
CREATE TABLE broken_restore (id int PRIMARY KEY, name text);
INSERT INTO broken_restore VALUES (1, 'kept only if the error is skipped');
THIS IS NOT SQL;
SQL
    expect_restore_failure "$s3_path" "$object"
    assert_restore_output_contains "transaction was rolled back"
    assert_target_is_empty
}

# Legacy dump owned by a role the target lacks: strict restore fails, the switch lets it through.
scenario_legacy_missing_owner_restore() {
    local s3_path="legacy_missing_owner_restore" object dump
    object="$(legacy_object_name)"
    seed_source
    reset_target
    dump="$(mktemp)"
    legacy_dump | sed 's/ OWNER TO postgres;/ OWNER TO legacy_owner;/' >"$dump"
    if ! grep -q 'OWNER TO legacy_owner;' "$dump"; then
        echo "legacy dump has no OWNER TO lines to rewrite" >&2
        rm -f "$dump"
        return 1
    fi
    gzip <"$dump" | upload_object "$s3_path/$object"
    rm -f "$dump"

    expect_restore_failure "$s3_path" "$object"
    assert_target_is_empty

    reset_target
    capture_restore "$s3_path" "$object" -e POSTGRES_RESTORE_ON_ERROR_STOP=false
    assert_restore_output_contains "WARNING: POSTGRES_RESTORE_ON_ERROR_STOP=false"
    assert_target_matches_source
}

scenario_restore_invalid_on_error_stop_fails() {
    local s3_path="restore_invalid_on_error_stop_fails"
    reset_target
    expect_restore_failure "$s3_path" "missing.sql.gz" -e POSTGRES_RESTORE_ON_ERROR_STOP=yes
    assert_restore_output_contains "POSTGRES_RESTORE_ON_ERROR_STOP must be true or false"
    if grep -q "Downloading" <<<"$RESTORE_OUTPUT"; then
        echo "restore started the download despite the invalid value" >&2
        return 1
    fi
}

scenarios=("$@")
if [ ${#scenarios[@]} -eq 0 ]; then
    scenarios=("${ALL_SCENARIOS[@]}")
fi

failed=()
for scenario in "${scenarios[@]}"; do
    log "scenario $scenario"
    # A subshell outside any if/|| keeps errexit active inside the scenario.
    set +e
    (set -e; "scenario_$scenario")
    rc=$?
    set -e
    if [ $rc -eq 0 ]; then
        log "PASS $scenario"
    else
        log "FAIL $scenario (exit $rc)"
        failed+=("$scenario")
    fi
done

if [ ${#failed[@]} -gt 0 ]; then
    log "failed scenarios: ${failed[*]}"
    exit 1
fi
log "all ${#scenarios[@]} scenario(s) passed"
