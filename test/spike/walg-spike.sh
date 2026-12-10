#!/usr/bin/env bash
# Spike: does `wal-g st put` with WALG_LIBSODIUM_KEY store ciphertext, and does `st get` return the file unchanged?
# Started by ./dev spike; the S3 settings come from test/compose.yml.
set -euo pipefail

WORK="$(mktemp -d)"
ORIGINAL="$WORK/original.sql.gz"
KEY="$(openssl rand -base64 32)"
WRONG_KEY="$(openssl rand -base64 32)"
PREFIX_PATH="${WALG_S3_PREFIX#s3://"$SPIKE_BUCKET"/}"
failures=()

section() {
    echo
    echo "=== $*"
}

# Runs a command, prints it with its output and exit code, never aborts the script.
probe() {
    local rc=0
    echo "\$ $*"
    "$@" 2>&1 | sed 's/^/    /' || rc=${PIPESTATUS[0]}
    echo "    -> exit $rc"
    return 0
}

exit_code_of() {
    local rc=0
    "$@" >/dev/null 2>&1 || rc=$?
    echo "$rc"
}

with_key() {
    WALG_LIBSODIUM_KEY="$KEY" WALG_LIBSODIUM_KEY_TRANSFORM=base64 "$@"
}

with_wrong_key() {
    WALG_LIBSODIUM_KEY="$WRONG_KEY" WALG_LIBSODIUM_KEY_TRANSFORM=base64 "$@"
}

# Plain S3 GET with SigV4, bypassing wal-g, so the stored bytes are seen as they are.
s3_raw_get() {
    curl -fsS --aws-sigv4 "aws:amz:$AWS_REGION:s3" --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" \
        -H "x-amz-content-sha256: UNSIGNED-PAYLOAD" -o "$2" "$AWS_ENDPOINT/$SPIKE_BUCKET/$1"
}

s3_list_keys() {
    curl -fsS --aws-sigv4 "aws:amz:$AWS_REGION:s3" --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" \
        -H "x-amz-content-sha256: UNSIGNED-PAYLOAD" \
        "$AWS_ENDPOINT/$SPIKE_BUCKET?list-type=2&prefix=$PREFIX_PATH/$1" |
        grep -o '<Key>[^<]*</Key>' | sed -e 's/<Key>//' -e 's/<\/Key>//'
}

expect() {
    local label="$1"
    shift
    if "$@"; then
        echo "    CHECK ok: $label"
    else
        echo "    CHECK FAILED: $label"
        failures+=("$label")
    fi
}

section "setup"
wal-g --version
sha256sum /usr/local/bin/wal-g
echo "random key generated (base64, 32 bytes), not printed"
{
    echo "-- sample dump"
    for i in $(seq 1 2000); do echo "INSERT INTO t VALUES ($i, 'row $i');"; done
} | gzip -9 >"$ORIGINAL"
file "$ORIGINAL"
sha256sum "$ORIGINAL"

section "help: st put / st get"
probe wal-g st put --help
probe wal-g st get --help

section "(a) st put with key, default compression vs --no-compress"
probe with_key wal-g st put "$ORIGINAL" enc-default/original.sql.gz
probe with_key wal-g st put --no-compress "$ORIGINAL" enc-nocompress/original.sql.gz
echo "object keys below $PREFIX_PATH/ (raw S3 listing):"
s3_list_keys enc-default/ | sed 's/^/    /'
s3_list_keys enc-nocompress/ | sed 's/^/    /'
ENC_KEY="$(s3_list_keys enc-nocompress/ | head -n1)"
ENC_DEFAULT_KEY="$(s3_list_keys enc-default/ | head -n1)"
expect "encrypted --no-compress object exists" test -n "$ENC_KEY"

section "(b) raw object fetched without wal-g"
for object in "$ENC_KEY" "$ENC_DEFAULT_KEY"; do
    raw="$WORK/raw-$(echo "$object" | tr '/' '_')"
    probe s3_raw_get "$object" "$raw"
    probe file "$raw"
    probe ls -l "$ORIGINAL" "$raw"
    probe gzip -t "$raw"
    expect "raw $object is not gzip" test "$(exit_code_of gzip -t "$raw")" -ne 0
    expect "raw $object differs from original" test "$(exit_code_of cmp -s "$raw" "$ORIGINAL")" -ne 0
    expect "raw $object does not contain plaintext marker" test "$(exit_code_of grep -q 'sample dump' "$raw")" -ne 0
done

section "(c) st get with key"
# st get picks the decompressor from the object name, so a .gz name means gunzip unless --no-decompress.
probe with_key wal-g st get enc-nocompress/original.sql.gz "$WORK/get-nocompress.sql.gz"
probe file "$WORK/get-nocompress.sql.gz"
gzip -dc "$ORIGINAL" >"$WORK/original.sql"
expect "get with key without --no-decompress yields the gunzipped dump" \
    cmp -s "$WORK/original.sql" "$WORK/get-nocompress.sql.gz"
probe with_key wal-g st get --no-decompress enc-nocompress/original.sql.gz "$WORK/get-nocompress-raw.sql.gz"
probe cmp "$ORIGINAL" "$WORK/get-nocompress-raw.sql.gz"
expect "get --no-decompress with key (--no-compress object) is identical" \
    cmp -s "$ORIGINAL" "$WORK/get-nocompress-raw.sql.gz"
probe with_key wal-g st get enc-default/original.sql.gz "$WORK/get-default-noext.sql.gz"
probe with_key wal-g st get enc-default/original.sql.gz.lz4 "$WORK/get-default.sql.gz"
probe cmp "$ORIGINAL" "$WORK/get-default.sql.gz"
expect "get with key (default object, .lz4 name) is identical" cmp -s "$ORIGINAL" "$WORK/get-default.sql.gz"

section "(d) st get without key and with a wrong key"
probe wal-g st get enc-nocompress/original.sql.gz "$WORK/get-nokey.sql.gz"
probe wal-g st get --no-decompress enc-nocompress/original.sql.gz "$WORK/get-nokey-raw.sql.gz"
probe file "$WORK/get-nokey-raw.sql.gz"
probe cmp "$ORIGINAL" "$WORK/get-nokey-raw.sql.gz"
probe with_wrong_key wal-g st get enc-nocompress/original.sql.gz "$WORK/get-wrongkey.sql.gz"
probe with_wrong_key wal-g st get --no-decompress enc-nocompress/original.sql.gz "$WORK/get-wrongkey-raw.sql.gz"
probe ls -l "$WORK/get-wrongkey-raw.sql.gz"
expect "get --no-decompress with wrong key exits non-zero" \
    test "$(exit_code_of with_wrong_key wal-g st get --no-decompress enc-nocompress/original.sql.gz "$WORK/x1")" -ne 0
expect "get --no-decompress without key does not return the original" \
    test "$(exit_code_of cmp -s "$ORIGINAL" "$WORK/get-nokey-raw.sql.gz")" -ne 0

section "(e) control: st put without key"
probe wal-g st put --no-compress "$ORIGINAL" plain/original.sql.gz
s3_list_keys plain/ | sed 's/^/    /'
PLAIN_KEY="$(s3_list_keys plain/ | head -n1)"
probe s3_raw_get "$PLAIN_KEY" "$WORK/raw-plain"
probe file "$WORK/raw-plain"
expect "raw unencrypted object is valid gzip" gzip -t "$WORK/raw-plain"
expect "raw unencrypted object equals original" cmp -s "$ORIGINAL" "$WORK/raw-plain"

section "(f) st get with key on the unencrypted object, and with --no-decrypt"
probe with_key wal-g st get plain/original.sql.gz "$WORK/get-plain-withkey.sql.gz"
probe with_key wal-g st get --no-decompress plain/original.sql.gz "$WORK/get-plain-withkey-raw.sql.gz"
probe ls -l "$WORK/get-plain-withkey-raw.sql.gz"
probe with_key wal-g st get --no-decrypt plain/original.sql.gz "$WORK/get-plain-nodecrypt.sql"
expect "get --no-decrypt with key on unencrypted object yields the gunzipped dump" \
    cmp -s "$WORK/original.sql" "$WORK/get-plain-nodecrypt.sql"
probe with_key wal-g st get --no-decrypt --no-decompress plain/original.sql.gz "$WORK/get-plain-nodecrypt.sql.gz"
probe cmp "$ORIGINAL" "$WORK/get-plain-nodecrypt.sql.gz"
expect "get --no-decrypt --no-decompress with key on unencrypted object is identical" \
    cmp -s "$ORIGINAL" "$WORK/get-plain-nodecrypt.sql.gz"

section "(g) st put with wrong S3 credentials"
probe env AWS_SECRET_ACCESS_KEY=wrong-secret wal-g st put --no-compress "$ORIGINAL" badcreds/original.sql.gz
probe env AWS_SECRET_ACCESS_KEY=wrong-secret wal-g st put --force --no-compress "$ORIGINAL" badcreds/original.sql.gz
expect "put with wrong credentials exits non-zero" \
    test "$(exit_code_of env AWS_SECRET_ACCESS_KEY=wrong-secret wal-g st put --no-compress "$ORIGINAL" badcreds/original.sql.gz)" -ne 0

section "verdict"
if [ ${#failures[@]} -gt 0 ]; then
    printf 'failed check: %s\n' "${failures[@]}"
    echo "SPIKE NEGATIVE"
    exit 1
fi
echo "SPIKE POSITIVE: ciphertext in bucket, roundtrip with key identical"
