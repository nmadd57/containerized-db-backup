#!/bin/bash
set -euo pipefail

RETAIN_DAYS="${BACKUP_RETAIN_DAYS:-7}"
DEST=/backups

mkdir -p "$DEST/maas" "$DEST/cloudstack" "$DEST/outline" "$DEST/pocketid" "$DEST/pyramid" "$DEST/kaneo" "$DEST/heyform" "$DEST/cryptpad" "$DEST/openslides" "$DEST/penpot" "$DEST/odoo"

log() { echo "[$(date -Iseconds)] $*"; }

validate_config() {
    local ok=1

    # RETAIN_DAYS must be a positive integer to prevent injection into
    # `find -mtime` and `rclone delete --min-age`.
    if ! [[ "$RETAIN_DAYS" =~ ^[1-9][0-9]*$ ]]; then
        log "ERROR: BACKUP_RETAIN_DAYS must be a positive integer (got: '$RETAIN_DAYS')"
        ok=0
    fi

    # AGE_RECIPIENT must look like an age X25519 public key (age1<bech32>).
    # This catches missing/wrong key before any backup runs — a bad recipient
    # causes age to fail silently on some builds, which would produce output
    # that cannot be decrypted.
    if ! [[ "$AGE_RECIPIENT" =~ ^age1[a-z0-9]{10,}$ ]]; then
        log "ERROR: AGE_RECIPIENT does not look like an age public key (expected age1..., got: '${AGE_RECIPIENT:0:8}...')"
        ok=0
    fi

    # BACKUP_TIME is the local time of day (TZ) for the daily run, HH:MM.
    if ! [[ "${BACKUP_TIME:-}" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
        log "ERROR: BACKUP_TIME must be HH:MM (got: '${BACKUP_TIME:-}')"
        ok=0
    fi

    [ "$ok" -eq 1 ]
}

backup_postgres() {
    local ts="$1" name="$2" host="$3" port="$4" user="$5" pass="$6" db="$7"
    local out="$DEST/$name/${ts}.sql.gz.age"
    local tmp="${out}.tmp"
    log "Backing up $name PostgreSQL (${db})..."
    if ! PGPASSWORD="$pass" pg_dump \
        -h "$host" -p "$port" \
        -U "$user" "$db" \
        | gzip \
        | age -r "$AGE_RECIPIENT" -o "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
    log "Saved: $out ($(du -sh "$out" | cut -f1))"
}

backup_mariadb() {
    local ts="$1"
    log "Backing up CloudStack MariaDB..."
    # Discover all cloud* databases dynamically
    local dbs
    dbs=$(MYSQL_PWD="$MYSQL_PASSWORD" mysql \
        -h "$MYSQL_HOST" -P "${MYSQL_PORT:-3306}" \
        -u "$MYSQL_USER" -N \
        -e "SHOW DATABASES LIKE 'cloud%';" 2>/dev/null)
    if [ -z "$dbs" ]; then
        log "No cloud* databases found, skipping MariaDB backup."
        return
    fi

    local out="$DEST/cloudstack/${ts}.sql.gz.age"
    local tmp="${out}.tmp"
    # shellcheck disable=SC2086
    if ! MYSQL_PWD="$MYSQL_PASSWORD" mysqldump \
        -h "$MYSQL_HOST" -P "${MYSQL_PORT:-3306}" \
        -u "$MYSQL_USER" \
        --single-transaction --routines --triggers --events \
        --databases $dbs \
        | gzip \
        | age -r "$AGE_RECIPIENT" -o "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
    log "Saved: $out ($(du -sh "$out" | cut -f1))"
}

backup_pocketid() {
    local ts="$1"
    local snap="/tmp/pocketid-snap.db"
    local db_out="$DEST/pocketid/${ts}.db.gz.age"
    local db_tmp="${db_out}.tmp"
    local uploads_out="$DEST/pocketid/uploads_${ts}.tar.gz.age"
    local uploads_tmp="${uploads_out}.tmp"

    log "Backing up PocketID database..."
    sqlite3 /data/pocketid/pocket-id.db "VACUUM INTO '${snap}'"
    if ! gzip -c "$snap" | age -r "$AGE_RECIPIENT" -o "$db_tmp"; then
        rm -f "$db_tmp" "$snap"
        return 1
    fi
    rm -f "$snap"
    mv "$db_tmp" "$db_out"
    log "Saved: $db_out ($(du -sh "$db_out" | cut -f1))"

    log "Backing up PocketID uploads..."
    if ! tar -C /data/pocketid \
        --exclude='./GeoLite2-City.mmdb' \
        --exclude='./*.db' \
        --exclude='./*.db-wal' \
        --exclude='./*.db-shm' \
        -czf - uploads/ \
        | age -r "$AGE_RECIPIENT" -o "$uploads_tmp"; then
        rm -f "$uploads_tmp"
        return 1
    fi
    mv "$uploads_tmp" "$uploads_out"
    log "Saved: $uploads_out ($(du -sh "$uploads_out" | cut -f1))"
}

backup_pyramid() {
    local ts="$1"
    local out="$DEST/pyramid/${ts}.tar.gz.age"
    local tmp="${out}.tmp"
    log "Backing up Pyramid relay data..."
    if ! tar -C /data/pyramid \
        --exclude='./*/lock.mdb' \
        --exclude='./*.lock' \
        --exclude='./log' \
        -czf - . \
        | age -r "$AGE_RECIPIENT" -o "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
    log "Saved: $out ($(du -sh "$out" | cut -f1))"
}

backup_outline_files() {
    local ts="$1"
    local out="$DEST/outline/files_${ts}.tar.gz.age"
    local tmp="${out}.tmp"
    log "Backing up Outline file storage..."
    if ! tar -C /data/outline-files -czf - . \
        | age -r "$AGE_RECIPIENT" -o "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
    log "Saved: $out ($(du -sh "$out" | cut -f1))"
}

# Encrypted tarball of a directory: backup_dir <outfile> <srcdir> [tar args...]
backup_dir() {
    local out="$1" src="$2"; shift 2
    local tmp="${out}.tmp"
    if ! tar -C "$src" "$@" -czf - . | age -r "$AGE_RECIPIENT" -o "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
    log "Saved: $out ($(du -sh "$out" | cut -f1))"
}

backup_openslides_theme() {
    log "Backing up OpenSlides theme files..."
    backup_dir "$DEST/openslides/theme_${1}.tar.gz.age" /theme
}

backup_penpot_assets() {
    log "Backing up Penpot assets..."
    backup_dir "$DEST/penpot/assets_${1}.tar.gz.age" /data/penpot-assets
}

backup_heyform() {
    local ts="$1"
    local db_out="$DEST/heyform/${ts}.archive.gz.age"
    local db_tmp="${db_out}.tmp"
    local up_out="$DEST/heyform/uploads_${ts}.tar.gz.age"
    local up_tmp="${up_out}.tmp"

    log "Backing up HeyForm MongoDB..."
    if ! mongodump --host "$HEYFORM_MONGO_HOST" --port "${HEYFORM_MONGO_PORT:-27017}" \
        --username "$HEYFORM_MONGO_USER" --password "$HEYFORM_MONGO_PASSWORD" \
        --authenticationDatabase admin --db "${HEYFORM_MONGO_DB:-heyform}" \
        --archive --gzip --quiet \
        | age -r "$AGE_RECIPIENT" -o "$db_tmp"; then
        rm -f "$db_tmp"
        return 1
    fi
    mv "$db_tmp" "$db_out"
    log "Saved: $db_out ($(du -sh "$db_out" | cut -f1))"

    log "Backing up HeyForm uploads..."
    if ! tar -C /data/heyform-uploads -czf - . \
        | age -r "$AGE_RECIPIENT" -o "$up_tmp"; then
        rm -f "$up_tmp"
        return 1
    fi
    mv "$up_tmp" "$up_out"
    log "Saved: $up_out ($(du -sh "$up_out" | cut -f1))"
}

backup_cryptpad() {
    local ts="$1"
    local out="$DEST/cryptpad/${ts}.tar.gz.age"
    local tmp="${out}.tmp"
    log "Backing up CryptPad data..."
    # onlyoffice is the bundled office suite (about 950 MB); the image provides it again
    if ! tar -C /data/cryptpad --exclude='./onlyoffice' -czf - . \
        | age -r "$AGE_RECIPIENT" -o "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
    log "Saved: $out ($(du -sh "$out" | cut -f1))"
}

# Odoo runs on a separate host. The backup key there is locked to a forced
# command that accepts only: db, globals, filestore, config. Each verb streams
# raw data to stdout; compression and encryption happen here. pg_dump runs
# inside the remote Postgres 18 container (this image only ships the 17 client).
odoo_stream() {
    local verb="$1" key=/tmp/odoo_backup_key
    install -m 600 /run/secrets/odoo_backup_key "$key" || return 1
    ssh -i "$key" -o BatchMode=yes -o IdentitiesOnly=yes \
        -o UserKnownHostsFile=/etc/ssh/odoo_known_hosts -o StrictHostKeyChecking=yes \
        -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
        "${ODOO_SSH_USER}@${ODOO_SSH_HOST}" "$verb"
}

# backup_odoo_part <ts> <verb> <suffix> <compress: yes|no>
backup_odoo_part() {
    local ts="$1" verb="$2" suffix="$3" compress="$4"
    local out="$DEST/odoo/${ts}.${suffix}.age"
    local tmp="${out}.tmp"
    local rc=0
    if [ "$compress" = yes ]; then
        odoo_stream "$verb" | gzip -c | age -r "$AGE_RECIPIENT" -o "$tmp" || rc=$?
    else
        odoo_stream "$verb" | age -r "$AGE_RECIPIENT" -o "$tmp" || rc=$?
    fi
    rm -f /tmp/odoo_backup_key
    # A near-empty result means the remote command produced nothing useful.
    if [ "$rc" -ne 0 ] || [ "$(stat -c %s "$tmp" 2>/dev/null || echo 0)" -lt 200 ]; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
    log "Saved: $out ($(du -sh "$out" | cut -f1))"
}

backup_odoo() {
    local ts="$1" rc=0
    if [ -z "${ODOO_SSH_HOST:-}" ] || [ -z "${ODOO_SSH_USER:-}" ]; then
        log "ERROR: ODOO_SSH_HOST/ODOO_SSH_USER not set"
        return 1
    fi
    log "Backing up Odoo (database, roles, filestore, config)..."
    # Order matters: the database first, then the filestore. Files are only
    # added between the two steps, so extra files are harmless, whereas the
    # reverse order could leave database rows pointing at missing files.
    backup_odoo_part "$ts" db        db.dump           no  || rc=1
    backup_odoo_part "$ts" globals   globals.sql.gz    yes || rc=1
    backup_odoo_part "$ts" filestore filestore.tar.gz  yes || rc=1
    backup_odoo_part "$ts" config    config.tar.gz     yes || rc=1
    return "$rc"
}

upload_remote() {
    log "Uploading backups to $RCLONE_REMOTE..."
    rclone copy "$DEST" "$RCLONE_REMOTE" --include "*.age" -v
    rclone delete "$RCLONE_REMOTE" --min-age "${RETAIN_DAYS}d" --include "*.age" -v
    log "Upload complete."
}

prune() {
    log "Pruning backups older than ${RETAIN_DAYS} days..."
    find "$DEST/maas" "$DEST/cloudstack" "$DEST/outline" "$DEST/pocketid" "$DEST/pyramid" "$DEST/kaneo" "$DEST/heyform" "$DEST/cryptpad" "$DEST/openslides" "$DEST/penpot" "$DEST/odoo" -name "*.age" -mtime +"$RETAIN_DAYS" -delete
    # Clears out partial archives from a run that was killed mid-dump, since
    # those don't match the *.age glob above and would otherwise pile up.
    find "$DEST/maas" "$DEST/cloudstack" "$DEST/outline" "$DEST/pocketid" "$DEST/pyramid" "$DEST/kaneo" "$DEST/heyform" "$DEST/cryptpad" "$DEST/openslides" "$DEST/penpot" "$DEST/odoo" -name "*.age.tmp" -delete
}

run_backup() {
    local ts
    ts=$(date +%Y%m%d_%H%M%S)
    log "--- Starting backup run ---"
    backup_postgres "$ts" maas "$PG_HOST" "${PG_PORT:-5432}" "$PG_USER" "$PG_PASSWORD" "$PG_DB" || log "ERROR: MAAS PostgreSQL backup failed"
    backup_mariadb "$ts" || log "ERROR: MariaDB backup failed"
    backup_postgres "$ts" outline "$OUTLINE_PG_HOST" "${OUTLINE_PG_PORT:-5432}" "$OUTLINE_PG_USER" "$OUTLINE_PG_PASSWORD" "$OUTLINE_PG_DB" || log "ERROR: Outline PostgreSQL backup failed"
    backup_outline_files "$ts" || log "ERROR: Outline file storage backup failed"
    backup_postgres "$ts" kaneo "$KANEO_PG_HOST" "${KANEO_PG_PORT:-5432}" "$KANEO_PG_USER" "$KANEO_PG_PASSWORD" "$KANEO_PG_DB" || log "ERROR: Kaneo PostgreSQL backup failed"
    backup_pocketid "$ts" || log "ERROR: PocketID backup failed"
    backup_pyramid "$ts" || log "ERROR: Pyramid backup failed"
    backup_postgres "$ts" openslides "$OPENSLIDES_PG_HOST" "${OPENSLIDES_PG_PORT:-5432}" "$OPENSLIDES_PG_USER" "$OPENSLIDES_PG_PASSWORD" "$OPENSLIDES_PG_DB" || log "ERROR: OpenSlides PostgreSQL backup failed"
    backup_openslides_theme "$ts" || log "ERROR: OpenSlides theme backup failed"
    backup_postgres "$ts" penpot "$PENPOT_PG_HOST" "${PENPOT_PG_PORT:-5432}" "$PENPOT_PG_USER" "$PENPOT_PG_PASSWORD" "$PENPOT_PG_DB" || log "ERROR: Penpot PostgreSQL backup failed"
    backup_penpot_assets "$ts" || log "ERROR: Penpot assets backup failed"
    backup_heyform "$ts" || log "ERROR: HeyForm backup failed"
    backup_cryptpad "$ts" || log "ERROR: CryptPad backup failed"
    backup_odoo "$ts" || log "ERROR: Odoo backup failed"
    prune
    upload_remote || log "ERROR: Remote upload failed"
    log "--- Backup run complete ---"
}

validate_config || exit 1

run_backup

# Seconds until the next BACKUP_TIME in the container's timezone. The target
# date is recomputed every time so daylight saving changes do not accumulate.
seconds_until_next() {
    local now target
    now=$(date +%s)
    target=$(date -d "$(date +%F) ${BACKUP_TIME}:00" +%s)
    if [ "$target" -le "$now" ]; then
        target=$(date -d "$(date -d "@$((now + 86400))" +%F) ${BACKUP_TIME}:00" +%s)
    fi
    echo $((target - now))
}

while true; do
    wait_s=$(seconds_until_next)
    log "Next backup at $(date -d "@$(( $(date +%s) + wait_s ))" '+%F %H:%M %Z') (in ${wait_s}s)"
    sleep "$wait_s"
    run_backup
done
