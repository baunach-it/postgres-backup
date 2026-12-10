# Docker Image to Backup Postgres databases
This image is based on a standard postgres image and supports pushing dumps to S3 compatible storage using [WAL-G](https://github.com/wal-g/wal-g) (`wal-g st put`).
WAL-G is part of the image; its download is verified against a pinned SHA256 from `wal-g.sha256` during the build. Nothing is installed at container start.
The upload only happens when `POSTGRES_BACKUP_AWS_S3_BUCKET` and `POSTGRES_BACKUP_AWS_S3_PATH` are set; otherwise the dump is only written to `/backup`.
`pg_dump` runs with `--no-owner --no-privileges` and without `--clean`: the dump contains no `OWNER TO`, `GRANT` or `DROP` statements, so it restores into an empty target database even if the roles of the source do not exist there.
The container exits with `0` only if the dump and, when configured, the upload succeeded; any failure exits non-zero with a message on stderr and leaves no partial dump in `/backup`.

[Dockerfile](https://github.com/baunach-it/postgres-backup/blob/main/Dockerfile)

## Usage
Create a .env file in the desired location
```bash
POSTGRES_BACKUP_SOURCE_DB_HOST=localhost
POSTGRES_BACKUP_SOURCE_DB_PORT=5432
POSTGRES_BACKUP_SOURCE_USER=postgres
POSTGRES_BACKUP_SOURCE_PASSWORD=mypassword
POSTGRES_BACKUP_SOURCE_DB_NAME=source_db

//if s3 should be used, add these vars:
POSTGRES_BACKUP_AWS_ACCESS_KEY_ID=
POSTGRES_BACKUP_AWS_SECRET_ACCESS_KEY=
POSTGRES_BACKUP_AWS_DEFAULT_REGION=
POSTGRES_BACKUP_AWS_S3_BUCKET=
POSTGRES_BACKUP_AWS_S3_PATH=

// if custom s3 endpoint needed, set:
POSTGRES_BACKUP_S3_ENDPOINT=
// path-style addressing, default: true with a custom endpoint, otherwise false
POSTGRES_BACKUP_S3_FORCE_PATH_STYLE=

// if the dump should be encrypted in the bucket, set (see Encryption):
POSTGRES_BACKUP_LIBSODIUM_KEY=
// how the key is encoded, default: base64
POSTGRES_BACKUP_LIBSODIUM_KEY_TRANSFORM=
```
then reference the .env file when running the container and use the `latest` postgres version or use a specific one like `18.0`
```bash
docker run --rm --env-file .env -v /desired/backup/path:/backup --network desired-network baunach/postgres-backup:latest
```

`POSTGRES_BACKUP_AWS_CLI_VERSION` is no longer used; if set, the container prints a warning and ignores it.

## Encryption
When `POSTGRES_BACKUP_LIBSODIUM_KEY` is set, WAL-G encrypts the gzipped dump with libsodium before it leaves the container, so the bucket only holds ciphertext. Without a key the dump is uploaded unencrypted, as before. The local copy in `/backup` is never encrypted.

- Generate a key with `openssl rand -base64 32`.
- Use the same key for `POSTGRES_RESTORE_LIBSODIUM_KEY` in [postgres-restore](https://github.com/baunach-it/postgres-restore); without the key an encrypted dump cannot be restored. Keep a copy outside the server.
- Existing unencrypted dumps stay readable: postgres-restore falls back to reading them unencrypted.

## Development
`./dev test [scenario...]` builds `baunach/postgres-backup:test` and `baunach/postgres-restore:test` (from `../postgres-restore`, override with `POSTGRES_RESTORE_REPO`), starts Postgres and an S3 server (RustFS) from `test/compose.yml` and runs the backup/restore scenarios in `test/run.sh`:
`plain_roundtrip`, `encrypted_roundtrip`, `legacy_plain_restore_with_key`, `encrypted_restore_without_key_fails`, `encrypted_restore_wrong_key_fails`, `restore_sql_error_fails`, `legacy_missing_owner_restore`, `restore_invalid_on_error_stop_fails`. Without arguments all scenarios run. Legacy dumps are made like the old image did (plain `pg_dump` with owners and grants, uploaded unencrypted with the AWS CLI).

`./dev spike` shows how `wal-g st` behaves with a libsodium key against S3. `./dev down` removes the test containers and volumes. `BASE_IMAGE_VERSION` selects the postgres tag (default `18`).

To use a new WAL-G version, add its SHA256 to `wal-g.sha256`; otherwise the build fails.

## License
The Dockerfile and scripts in this repository are licensed under [MIT-0](LICENSE).

The image contains third-party software that is subject to its own licenses, including:
- PostgreSQL from the official `postgres` base image: PostgreSQL License
- Debian packages of the base image and those installed by the Dockerfile (`ca-certificates`, `dos2unix`, `gzip`, `curl`): their respective licenses
- WAL-G, downloaded from its GitHub releases during the build: Apache-2.0
