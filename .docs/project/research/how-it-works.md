---
type: research
title: Funktionsweise von postgres-backup
updated: 2026-12-10
tags: [pg_dump, gzip, s3, backup, wal-g, libsodium]
---

# Funktionsweise — postgres-backup

Logisches Backup einer PostgreSQL-Datenbank, optional mit S3-Upload über WAL-G und optional
clientseitig mit libsodium verschlüsselt.

## Ablauf

1. **`pg_dump --no-owner --no-privileges`** erstellt SQL-Dump der Quell-Datenbank, ohne
   `--clean`. Ohne `OWNER TO`- und `GRANT`-Zeilen laeuft der Dump im strikten Restore von
   `postgres-restore` (Abbruch beim ersten SQL-Fehler) auch dann durch, wenn die Rollen der Quelle
   im Ziel fehlen; die Ziel-DB muss leer sein.
2. **`dos2unix`** normalisiert Zeilenumbrueche (Windows-Kompatibilitaet beim spaeteren Restore).
3. **`gzip`** komprimiert den Dump.
4. Datei wird unter `/backup` abgelegt: `{TIMESTAMP}_dump_{HOST}_{DBNAME}.sql.gz`. Schlaegt einer
   der Schritte fehl, wird die angefangene Datei geloescht, damit kein halber Dump wie ein gueltiges
   Backup aussieht.
5. Sind `POSTGRES_BACKUP_AWS_S3_BUCKET` und `_AWS_S3_PATH` gesetzt, laedt
   `wal-g st put --no-compress` die Datei unter ihrem Namen nach `s3://{BUCKET}/{PATH}/` hoch.
   Ohne Bucket und Path bleibt es beim lokalen Dump.

Der Container endet nur mit Exit 0, wenn Dump und (falls konfiguriert) Upload gelungen sind.
Scheitert nur der Upload, bleibt der vollstaendige lokale Dump in `/backup` liegen.

## Upload ueber WAL-G statt AWS CLI

Das WAL-G-Binary (v3.0.7) ist fest im Image, der Download im Dockerfile wird gegen die SHA256
aus `wal-g.sha256` geprueft. Zur Laufzeit wird nichts mehr nachinstalliert; die fruehere
Lazy-Installation der AWS CLI entfaellt. Fuer eine neue WAL-G-Version muss zuerst ihre Zeile in
`wal-g.sha256` ergaenzt werden, sonst scheitert der Build.

`entrypoint.sh` uebersetzt die eigenen Variablen auf die, die WAL-G liest:
`_AWS_ACCESS_KEY_ID` → `AWS_ACCESS_KEY_ID`, `_AWS_SECRET_ACCESS_KEY` → `AWS_SECRET_ACCESS_KEY`,
`_AWS_DEFAULT_REGION` → `AWS_REGION`, `_S3_ENDPOINT` → `AWS_ENDPOINT`, Bucket und Path →
`WALG_S3_PREFIX`. `AWS_S3_FORCE_PATH_STYLE` kommt aus `_S3_FORCE_PATH_STYLE`; ist das leer, gilt
`true` bei gesetztem Endpoint und sonst `false`.

`--no-compress` ist noetig, weil der Dump schon gzip ist und WAL-G sonst erneut komprimieren und
`.lz4` an den Objektnamen haengen wuerde.

## Verschluesselung

Ist `POSTGRES_BACKUP_LIBSODIUM_KEY` gesetzt, exportiert `entrypoint.sh` ihn als
`WALG_LIBSODIUM_KEY` (Kodierung aus `_LIBSODIUM_KEY_TRANSFORM`, Default `base64`), und WAL-G
verschluesselt den Dump vor dem Upload. Im Bucket liegt dann nur Chiffretext. Ohne Schluessel wird
ein geerbtes `WALG_LIBSODIUM_KEY` entfernt und der Dump unverschluesselt hochgeladen, wie bisher.
Die lokale Kopie in `/backup` ist nie verschluesselt.

Erzeugt wird der Schluessel mit `openssl rand -base64 32`. `postgres-restore` braucht denselben
Schluessel; ohne ihn ist ein verschluesselter Dump nicht wiederherstellbar. Es ist der Dump-
Schluessel B der Umgebung, nicht der WAL-Schluessel A aus `postgres-wal-g` (Begruendung in der
Workspace-Decision `../../../../../.docs/project/decisions/docker/postgres/2026-12-10-backup-encryption-with-libsodium.md`).

## Quell-DB (Pflicht)

`POSTGRES_BACKUP_SOURCE_DB_HOST`, `_DB_PORT`, `_USER`, `_PASSWORD`, `_DB_NAME`

## S3-Upload (optional)

`POSTGRES_BACKUP_AWS_ACCESS_KEY_ID`, `_AWS_SECRET_ACCESS_KEY`, `_AWS_DEFAULT_REGION`,
`_AWS_S3_BUCKET`, `_AWS_S3_PATH`, `_S3_ENDPOINT`, `_S3_FORCE_PATH_STYLE`,
`_LIBSODIUM_KEY`, `_LIBSODIUM_KEY_TRANSFORM`

`_S3_ENDPOINT` schaltet auf Custom-S3 (Hetzner Object Storage, RustFS, ...).
`_AWS_CLI_VERSION` wird ignoriert; ist sie gesetzt, gibt der Container eine Warnung aus.

## Lokaler Test

`./dev test [szenario…]` baut `baunach/postgres-backup:test` und `baunach/postgres-restore:test`
(Nachbarrepo ueber `POSTGRES_RESTORE_REPO`, Default `../postgres-restore`), startet Postgres und
RustFS als S3 ueber `test/compose.yml` und fuehrt die Szenarien aus `test/run.sh` aus:
`plain_roundtrip`, `encrypted_roundtrip`, `legacy_plain_restore_with_key`,
`encrypted_restore_without_key_fails`, `encrypted_restore_wrong_key_fails`,
`restore_sql_error_fails`, `legacy_missing_owner_restore`,
`restore_invalid_on_error_stop_fails`. Alt-Dumps baut der Test wie das alte Image (`pg_dump` mit
Owner und Grants, unverschluesselt per AWS CLI hochgeladen). RustFS statt MinIO,
weil MinIO keine ziehbaren Images mehr veroeffentlicht. `./dev spike` belegt das libsodium-Verhalten
von `wal-g st` gegen S3, `./dev down` raeumt Container und Volumes ab.

## Volume

`/backup` — lokaler Backup-Speicher. Retention/Rotation ausserhalb des Images
(Cronjob auf dem Host oder Sidecar).

## Bezug

- Workspace: `../../../../../.docs/project/research/docker/postgres/pg-dump-vs-wal-g.md`,
  `../../../../../.docs/project/research/docker/postgres/env-var-conventions.md`,
  `../../../../../.docs/project/decisions/docker/postgres/2026-12-10-backup-encryption-with-libsodium.md`
- Schwesterimage: `postgres-restore` (liest die Dumps, auch verschluesselte)
- Doku-Output: `../../../../../docs/src/content/docs/projekte/docker-images/Postgres-Backup/uebersicht.md`
