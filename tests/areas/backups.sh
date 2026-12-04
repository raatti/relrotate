#!/usr/bin/env bash
# Backup helpers and the leftovers of a killed or cut-short run.
# Run alone: bash tests/areas/NAME.sh; all areas: tests/run.sh [AREA...]
# shellcheck source=tests/harness.sh
. "$(dirname "$0")/../harness.sh"

section "leftovers of a killed run, and a backup cut short"
mkdir -p "$T/usr/bin"; bin_recipe
reset_logs; web_install_old; web_recipe minor api-digest
mkdir -p "$T/state/web/work.x" "$T/www/demo-releases/1.0.0.relrotate-new"; echo asset > "$T/state/web/work.x/file"
check "a dry run leaves stale work dirs alone" bash -c "'$RR' update -n web 2>/dev/null; test -e '$T/state/web/work.x/file' && test -d '$T/www/demo-releases/1.0.0.relrotate-new'"
check "update: exits 0" "$RR" update web
check "  stale work dir removed" test ! -e "$T/state/web/work.x"
check "  stale RELEASES_DIR/*.relrotate-new removed" test ! -e "$T/www/demo-releases/1.0.0.relrotate-new"
check "  the new release is in place" test "$(readlink "$T/www/demo")" = "$T/www/demo-releases/1.3.0"
reset_logs; web_install_old; mv "$T/www/demo-releases" "$T/www/real-releases"; ln -s real-releases "$T/www/demo-releases"
mkdir -p "$T/www/real-releases/1.0.0.relrotate-new"
check "RELEASES_DIR is a symlink: stale *.relrotate-new is removed too" bash -c "'$RR' update web 2>/dev/null && test ! -e '$T/www/real-releases/1.0.0.relrotate-new'"
rm -rf "$T/www/real-releases" "$T/www/demo-releases"
if [[ "$(uname -m)" != x86_64 ]]; then echo "  (skipping binary tests: not amd64)"; else
reset_logs; rm -rf "$T/state/bin"; cp "$T/assets/demobin_1.2.3_linux_amd64" "$T/usr/bin/demobin"
cat > "$T/bin/cp" <<EOF2
#!/usr/bin/env bash
# the copy is cut short: 5 bytes arrive, then the run dies
if [[ -e "$T/cp-truncate" && "\${*: -1}" == */bin/1.2.3/* ]]; then head -c 5 "\${*: -2:1}" > "\${*: -1}"; exit 1; fi
exec "$T/sysbin/cp" "\$@"
EOF2
chmod +x "$T/bin/cp"; touch "$T/cp-truncate"
check "backup of the running binary cut short: update fails" bash -c "! '$RR' update bin 2>/dev/null"
check "  the cut-short file does not count as the backup" test ! -e "$T/state/bin/bin/1.2.3/demobin"
rm -f "$T/cp-truncate"
check "  the next update succeeds" "$RR" update bin
check "  and the backup is the whole old binary" test "$(sha "$T/state/bin/bin/1.2.3/demobin")" = "$(sha "$T/assets/demobin_1.2.3_linux_amd64")"
check "  rollback installs it" bash -c "'$RR' rollback bin 2>/dev/null && test \"\$('$T/usr/bin/demobin')\" = 'demobin 1.2.3'"
rm -f "$T/bin/cp"
fi

section "backup helpers"
bk="$T/bk"
backup_recipe() {   # hook-body [extra recipe lines]
    rm -rf "$bk"; reset_logs; web_install_old; web_recipe minor api-digest
    printf 'BACKUP_DIR=%s\n%s\npre_update() { %s; }\n' "$bk" "${2:-}" "$1" >> "$T/etc/apps.d/web.conf"
}
if command -v sqlite3 >/dev/null; then
    db="$T/app.db"; rm -f "$db"; sqlite3 "$db" 'CREATE TABLE t(x); INSERT INTO t VALUES (42);'
    backup_recipe "backup_sqlite '$db' db"
    check "backup_sqlite: update succeeds" "$RR" update web
    check "  one backup, named NAME-OLD_VERSION-stamp" bash -c "ls '$bk' | grep -qxE 'db-1\.2\.3-[0-9]{14}\.sqlite3' && test \$(ls '$bk' | wc -l) = 1"
    check "  it holds the data" test "$(sqlite3 "$bk"/db-1.2.3-*.sqlite3 'SELECT x FROM t')" = 42
    check "  BACKUP_DIR is private" test "$(find "$bk" -maxdepth 0 -perm 0700 | wc -l)" = 1
    backup_recipe "backup_sqlite '$db' db" "BACKUP_KEEP=2"
    mkdir -m 0700 "$bk"
    for i in 1 2 3; do touch "$bk/db-1.0.$i-2020010100000$i.sqlite3"; done
    touch "$bk/other-1.0.0-20200101000000.sqlite3"
    # same prefix, another name: must never count as "db" (stamped newer than those)
    for i in 4 5 6; do touch "$bk/db-old-1.0.$i-2020010100000$i.sqlite3"; done
    "$RR" update web >/dev/null 2>&1
    check "BACKUP_KEEP: the newest 2 of a name are kept" bash -c "test \$(ls '$bk'/db-[0-9]* | wc -l) = 2 && test -e '$bk/db-1.0.3-20200101000003.sqlite3' && ls '$bk'/db-1.2.3-* >/dev/null"
    check "  other names are left alone" test -e "$bk/other-1.0.0-20200101000000.sqlite3"
    check "  a name that starts the same (db-old) is left alone" test "$(find "$bk" -name 'db-old-*' | wc -l)" = 3
    chmod 0755 "$bk"; backup_recipe "backup_sqlite '$db' db"; mkdir -m 0755 "$bk"
    "$RR" update web >/dev/null 2>&1
    check "an existing BACKUP_DIR is made private" test "$(find "$bk" -maxdepth 0 -perm 0700 | wc -l)" = 1
    check "  and the backup is 0600" test "$(find "$bk" -name 'db-*.sqlite3' -perm 0600 | wc -l)" = 1
    backup_recipe "backup_sqlite '$T' db"
    check "a database path that is a directory fails" bash -c "! '$RR' update web 2>/dev/null"
    printf 'not a database\n' > "$T/bad.db"
    backup_recipe "backup_sqlite '$T/bad.db' bad"
    check "a backup that fails stops the update before install" bash -c "! '$RR' update web 2>/dev/null && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3'"
    check "  and leaves no partial file" bash -c "! ls '$bk'/*.part 2>/dev/null"
    check "  last-result names the hook" grep -q 'pre_update hook failed' "$T/state/web/last-result"
    rm -rf "$T/etc3"; mkdir -p "$T/etc3/apps.d"; cp "$T/etc/relrotate.conf" "$T/etc3/"
    backup_recipe "backup_sqlite '$db' db"; cp "$T/etc/apps.d/web.conf" "$T/etc3/apps.d/"
    check "doctor checks the backup tool" bash -c "RELROTATE_CONF_DIR='$T/etc3' '$RR' doctor web 2>&1 | grep -q 'ok    sqlite3 for backup_sqlite'"
    rm -rf "$T/etc3"
else
    echo "  (sqlite3 not installed: backup_sqlite tests skipped)"
fi
backup_recipe "backup_sqlite '$T/nonexistent.db' db"
rc=0; out="$("$RR" update web 2>&1)" || rc=$?
check "a database that does not exist yet: update goes on" test "$rc" = 0
check "  with a warning" grep -q 'level=warning.*backup skipped: database does not exist' <<<"$out"
backup_recipe "backup_pg pg-ctr postgres app"
check "backup_pg: update succeeds" "$RR" update web
check "  the dump is gzipped and complete" bash -c "f=\$(ls '$bk'/app-1.2.3-*.sql.gz) && gzip -t \"\$f\" && gzip -dc \"\$f\" | grep -q 'PostgreSQL database cluster dump'"
check "  pg_dumpall ran in the container" grep -q 'exec pg-ctr pg_dumpall --clean --if-exists -U postgres' "$T/log/podman"
backup_recipe "backup_pg pg-ctr"; touch "$T/fail-dump"
check "a failing pg_dumpall stops the update" bash -c "! '$RR' update web 2>/dev/null && ! ls '$bk'/*.sql.gz '$bk'/*.part 2>/dev/null"
backup_recipe "backup_pg pg-ctr"; touch "$T/empty-dump"
check "an empty dump stops the update" bash -c "! '$RR' update web 2>/dev/null && ! ls '$bk'/*.sql.gz 2>/dev/null"
backup_recipe "backup_pg pg-ctr postgres 'bad name'"
check "a backup name with a space is refused" bash -c "! '$RR' update web 2>/dev/null"
backup_recipe ":" "BACKUP_KEEP=0"
check "BACKUP_KEEP must be 1 or more" test "$(rc_of "$RR" check web)" = 2
backup_recipe ":" "BACKUP_DIR=relative/dir"
check "BACKUP_DIR must be absolute" test "$(rc_of "$RR" check web)" = 2
backup_recipe "backup_pg pg-ctr postgres app" "current_version() { echo 1.2.3-rc1; }"
check "a prerelease version is made safe in the file name" \
    bash -c "'$RR' update web 2>/dev/null; ls '$bk' | grep -qxE \"app-1\\.2\\.3_rc1-[0-9]{14}\\.sql\\.gz\""
# A further backup from the same installed version is a retry's: named and
# pruned apart, so retries never push out the first one (#156, #162).
prune() {   # BACKUP_KEEP, on name app: the helper alone, without an update
    bash -c ". '$here/../lib/backup.sh'; log() { :; }; BACKUP_DIR='$bk' BACKUP_KEEP=$1; backup_prune app sql.gz"
}
backup_recipe "backup_pg pg-ctr postgres app" "BACKUP_KEEP=2"
mkdir -p "$bk"; first="$bk/app-1.2.3-20200101000000.sql.gz"; touch "$first"
check "a second backup from the same installed version succeeds" "$RR" update web
check "  it is named .retry.<ext>" bash -c "ls '$bk' | grep -qxE 'app-1\.2\.3-[0-9]{14}\.retry\.sql\.gz' && test \$(ls '$bk' | wc -l) = 2"
# Many retries (the app put back on 1.2.3 each time), no maintenance mark.
for i in 1 2 3; do web_install_old; "$RR" update web >/dev/null 2>&1; done
check "many retries keep the backup from before the first attempt (#162)" test -e "$first"
check "  retry backups are pruned to BACKUP_KEEP" test "$(find "$bk" -name 'app-*.retry.sql.gz' | wc -l)" = 2
# The same end to end (#162): a release whose health check fails after the flip
# is reverted and tried again by later runs, with a failed release check and a
# pre_update that fails before its backup in between. Two plain 1.2.3 backups
# are already there, so every backup here, the first attempt's too, is a retry.
backup_recipe "[[ ! -e '$T/fail-pre' ]] || return 1; backup_pg pg-ctr postgres app" "BACKUP_KEEP=2"
echo "healthcheck() { [[ \"\$(cat \"\$TARGET/VERSION\")\" == 'demo 1.2.3' ]]; }" >> "$T/etc/apps.d/web.conf"
mkdir -p "$bk"; touch "$bk/app-1.2.3-20200101000001.sql.gz" "$bk/app-1.2.3-20200101000002.sql.gz"
retry_max=0
attempt() {   # one update run, which must fail; notes the largest retry set seen
    local rc=0 n
    "$RR" update web >/dev/null 2>&1 || rc=$?
    n="$(find "$bk" -name 'app-*.retry.sql.gz' | wc -l)"
    (( n <= retry_max )) || retry_max=$n
    (( rc != 0 ))
}
check "first attempt fails" attempt
check "  and is reverted" bash -c "grep -q 'rolled back to 1.2.3' '$T/log/mail' && test \"\$(readlink '$T/www/demo')\" = '$T/www/demo-releases/1.2.3'"
first="$(find "$bk" -name 'app-1.2.3-*.retry.sql.gz')"
check "  its backup is a retry's: a plain 1.2.3 one is there" test -f "$first"
echo '[]' > "$T/releases-none.json"
STUB_RELEASES="$T/releases-none.json" check "a failed release check in between" attempt
check "  it was the release check" test -s "$T/state/web/check-failed"
backoff_over
check "the next run retries the release" attempt
touch "$T/fail-pre"
check "a failure before the flip in between" attempt
check "  it was pre_update" grep -q 'pre_update hook failed' "$T/state/web/last-result"
rm -f "$T/fail-pre"
for i in 1 2; do check "retry $i after that is reverted too" attempt; done
check "four runs reached the backup, the two in between did not" test "$(grep -c 'pg_dumpall' "$T/log/podman")" = 4
check "reverted release retried: the plain backups are still the two from before the first attempt (#162)" \
    test "$(cd "$bk" && find . -type f ! -name '*.retry.*' -printf '%f\n' | sort | tr '\n' ' ')" = "app-1.2.3-20200101000001.sql.gz app-1.2.3-20200101000002.sql.gz "
check "  the retry set never exceeds BACKUP_KEEP" test "$retry_max" = 2
check "  and the first attempt's backup, the oldest retry, is pruned" bash -c "test -n '$first' && ! test -e '$first'"
rm -rf "$bk"; mkdir -p "$bk"
for i in 1 2 3; do touch "$bk/app-1.2.$i-2020010100000$i.sql.gz"; done
for i in 4 5 6; do touch "$bk/app-1.2.3-2020010100000$i.retry.sql.gz"; done
prune 2
check "each set is pruned to BACKUP_KEEP on its own" \
    test "$(cd "$bk" && echo *)" = "app-1.2.2-20200101000002.sql.gz app-1.2.3-20200101000003.sql.gz app-1.2.3-20200101000005.retry.sql.gz app-1.2.3-20200101000006.retry.sql.gz"
rm -rf "$bk"; mkdir -p "$bk"
# The higher version has the older stamp: the order is the stamp, not the name.
touch "$bk/app-1.3.0-20200101000001.sql.gz" "$bk/app-1.2.3-20200101000002.sql.gz"
touch -d "-1 day" "$bk/app-1.2.3-20200101000002.sql.gz"
prune 1
check "newest by the stamp in the name, not by mtime (#167)" test "$(cd "$bk" && echo *)" = app-1.2.3-20200101000002.sql.gz
backup_recipe "backup_pg pg-ctr postgres app"
mkdir -p "$bk" "$T/state/web"; touch "$bk/app-1.2.2-20200101000000.sql.gz" "$bk/app-1.2.3-20200101000000.retry.sql.gz"
echo 1.2.3 > "$T/state/web/installed"; echo 1.3.0 > "$T/state/web/maintenance"
check "the first backup from another installed version is plain, also under maintenance" \
    bash -c "'$RR' update web >/dev/null 2>&1 && ls '$bk' | grep -v 20200101 | grep -qxE 'app-1\.2\.3-[0-9]{14}\.sql\.gz'"
rm -rf "$bk"; web_recipe minor api-digest

harness_report
