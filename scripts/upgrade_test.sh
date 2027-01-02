#!/usr/bin/env bash
# Makes a database with the released version, puts rows in it, runs ALTER
# EXTENSION allgres UPDATE, and checks that every row is still there and that
# the result is the same as a new installation (docs/upgrading.md).
# Run it as a PostgreSQL superuser; PGHOST, PGPORT and PGUSER choose the server.
# The released version's script must be installed first:
#   gunzip -c tests/upgrade/allgres--0.1.0-alpha.3.sql.gz > "$(pg_config --sharedir)/extension/allgres--0.1.0-alpha.3.sql"
# The databases it makes are dropped at the end (KEEP=1 keeps them).
set -euo pipefail
here="${ALLGRES_SOURCE:-.}"
from=0.1.0-alpha.3
old="allgres_upgraded_$$" new="allgres_installed_$$" dir="$(mktemp -d)"
trap '[[ -n "${KEEP:-}" ]] || { dropdb --if-exists "$old"; dropdb --if-exists "$new"; }; rm -rf "$dir"' EXIT
q() { psql -X -q -At -v ON_ERROR_STOP=1 "$@"; }

createdb -T template0 "$old"
q -d "$old" -c "CREATE EXTENSION pgcrypto; CREATE EXTENSION allgres VERSION '$from'"
q -d "$old" > /dev/null < "$here/tests/upgrade/$from.data.sql"

# What it cannot hold stops it, and leaves everything as it was.
q -d "$old" -c "UPDATE allgres_private.agents SET name = 'General' WHERE name = 'analyst'" > /dev/null
if q -d "$old" -c 'ALTER EXTENSION allgres UPDATE' 2> "$dir/refused"; then echo 'FAIL: two agents with one name went through'; exit 1; fi
grep -q "same name but for case" "$dir/refused" || { cat "$dir/refused"; exit 1; }
[[ "$(q -d "$old" -c "SELECT extversion FROM pg_extension WHERE extname = 'allgres'")" == "$from" ]]
q -d "$old" -c "UPDATE allgres_private.agents SET name = 'analyst' WHERE name = 'General'" > /dev/null

# Every row as it was.
q -d "$old" <<'SQL'
CREATE SCHEMA before;
CREATE TABLE before.rows (tab text, line jsonb);
SELECT format('INSERT INTO before.rows SELECT %L, to_jsonb(t) FROM allgres_private.%I t', relname, relname)
FROM pg_class WHERE relnamespace = 'allgres_private'::regnamespace AND relkind = 'r' \gexec
SQL

q -d "$old" -c 'ALTER EXTENSION allgres UPDATE'

# Rows: each must be there with every value it had. Changed on purpose: the
# prompt of the built-in agent creator, which nobody had edited.
q -d "$old" > "$dir/lost" <<'SQL'
CREATE TEMP TABLE lost (tab text, line jsonb);
SELECT format($$INSERT INTO lost SELECT %1$L, b.line FROM before.rows b WHERE b.tab = %1$L
  AND NOT EXISTS (SELECT 1 FROM allgres_private.%1$I t WHERE to_jsonb(t) @> b.line)$$, tab)
FROM (SELECT DISTINCT tab FROM before.rows) x \gexec
SELECT * FROM lost WHERE NOT (tab = 'policies' AND line->>'agent_id' = (SELECT agent_id::text FROM allgres_private.agents WHERE name = 'creator'))
  AND NOT (tab = 'capability_index' AND line->>'name' = 'creator');
SQL
[[ ! -s "$dir/lost" ]] || { echo 'FAIL: lost or changed by the upgrade:'; cut -c1-400 "$dir/lost"; exit 1; }
q -d "$old" > /dev/null < "$here/tests/upgrade/$from.after.sql"

createdb -T template0 "$new"
q -d "$new" -c 'CREATE EXTENSION pgcrypto; CREATE EXTENSION allgres'
for db in "$old" "$new"; do q -d "$db" > "$dir/$db" < "$here/tests/upgrade/catalog.sql"; done
if ! diff "$dir/$old" "$dir/$new" > "$dir/diff"; then
  echo 'FAIL: not the same as a new installation (< upgraded, > new):'; cut -c1-300 "$dir/diff" | head -80; exit 1
fi
failed="$(q -d "$old" -c "SELECT string_agg(c->>'name', ', ') FROM jsonb_array_elements(allgres_public.fn_selftest()->'cases') c WHERE NOT (c->>'ok')::boolean")"
[[ -z "$failed" ]] || { echo "FAIL: self-test after the upgrade: $failed"; exit 1; }
echo "OK: $(q -d "$old" -c 'SELECT count(*) FROM before.rows') rows kept, $(wc -l < "$dir/$new") parts of the schema the same, self-test passed"
