#!/usr/bin/env bash
# Dumps a database with pg_dump, restores it the documented way
# (docs/backup-and-restore.md) into a new one on the same server, and compares
# every table row by row. Run it as a PostgreSQL superuser; PGHOST, PGPORT and
# PGUSER choose the server.
#   scripts/backup_restore_test.sh [source database, default postgres]
# The source is only read. The new database is dropped at the end.
set -euo pipefail
src="${1:-postgres}"
dst="allgres_restore_test_$$"
dir="$(mktemp -d)"
trap 'dropdb --if-exists "$dst"; rm -rf "$dir"' EXIT
q() { psql -X -q -v ON_ERROR_STOP=1 "$@"; }

# One line per table: name, rows, and a checksum of all its rows in any order.
# By column name: an upgraded database has its columns in another order.
cat > "$dir/sums.sql" <<'SQL'
SELECT format('SELECT %L, count(*), md5(COALESCE(string_agg(to_jsonb(t)::text, E''\n'' ORDER BY to_jsonb(t)::text COLLATE "C"), '''')) FROM allgres_private.%I t',
              c.relname, c.relname)
FROM pg_class c
WHERE c.relnamespace = 'allgres_private'::regnamespace AND c.relkind IN ('r', 'p')
  AND c.relname <> ALL (allgres_private.tables_not_dumped())
ORDER BY c.relname \gexec
-- The functions and procedures built from those rows, with owner and rights.
SELECT 'built code', count(*), md5(COALESCE(string_agg(concat_ws(' ', p.oid::regprocedure, p.proowner::regrole, p.prosecdef, p.proconfig,
         (SELECT string_agg(a::text, ',' ORDER BY a::text) FROM unnest(p.proacl) a), p.prosrc), E'\n' ORDER BY p.oid::regprocedure::text COLLATE "C"), ''))
FROM pg_proc p WHERE p.pronamespace = 'allgres_functions'::regnamespace;
SQL

# The dump and the checksums see the same moment, so a running worker is fine.
cat > "$dir/dump.sql" <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT pg_export_snapshot() AS snap \gset
\setenv SNAP :snap
\! pg_dump -Fc --snapshot="$SNAP" -d "$SRC" -f "$DIR/b.dump" 2> "$DIR/dump.log" || echo failed > "$DIR/dump.failed"
\o :before
\i :sums
COMMIT;
SQL
SRC="$src" DIR="$dir" q -At -d "$src" -v before="$dir/before" -v sums="$dir/sums.sql" -f "$dir/dump.sql"
[[ ! -e "$dir/dump.failed" ]] || { cat "$dir/dump.log"; exit 1; }

createdb -T template0 "$dst"
pg_restore --exit-on-error --schema-only -d "$dst" "$dir/b.dump"
q -d "$dst" -c 'SELECT allgres_private.prepare_restore()' > /dev/null
pg_restore --exit-on-error --data-only --disable-triggers -d "$dst" "$dir/b.dump"
q -At -d "$dst" -f "$dir/sums.sql" > "$dir/after"

if ! diff "$dir/before" "$dir/after"; then
  echo "FAIL: the restored rows differ (< before, > after)"; exit 1
fi
if q -d "$dst" -c 'SELECT allgres_private.prepare_restore()' > /dev/null 2>&1; then
  echo "FAIL: prepare_restore cleared a database that is in use"; exit 1
fi
awk -F'|' '$1 == "built code" {next} {t++; r+=$2; if ($2>0) n++} END {print "OK: " t " tables the same, " n " of them with rows, " r " rows"}' "$dir/after"
