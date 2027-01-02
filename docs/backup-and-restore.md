# Backup and restore

Part of the [documentation index](../README.md). See also: [Per-agent
roles](security.md#per-agent-roles).

`scripts/backup_drill.sh` is a runnable, re-runnable drill against a real
local PostgreSQL 16 install (bare-metal, not `docker-compose` — that path is
`scripts/smoke.sh`) that proves both backup strategies below actually work
with Allgres installed, not just that the commands exist.

**Physical (`pg_basebackup` + WAL archiving + PITR).** Covers everything,
including per-agent PostgreSQL roles (`agents.pg_role`) automatically, since
it copies the actual data files. Standard PostgreSQL procedure — take a
base backup, archive WAL, restore with a `recovery_target_time` — nothing
Allgres-specific to it.

**Logical (`pg_dump` + `pg_dumpall --globals-only`).** Every table is dumped
whole, seeded rows an operator edited or deleted included. Left out on
purpose: signed-in browser sessions (the table holds working tokens; people
sign in again), OAuth sign-ins in progress, the per-transaction context of a
local call, and the SQL function allowlist (the extension's own list).

A dump of a database that is still at 0.1.0-alpha.3 lacks most tables (users,
chats and more): use a physical backup there. The [upgrade](upgrading.md) puts
this right.

The restore below has three things a plain `pg_restore` would get wrong:

- **Roles are cluster-global.** The per-agent roles (`agents.pg_role`, see
  [Per-agent roles](security.md#per-agent-roles)) are in no database dump.
  Apply `pg_dumpall --globals-only` first.
- **The worker must not be attached yet.** It would act on half-restored
  rows. On the new server, leave `allgres` out of `shared_preload_libraries`
  until the restore is done (or restore into a database other than
  `ALLGRES_DATABASE`).
- **A new install is not empty.** `CREATE EXTENSION` seeds agents, providers
  and more. `prepare_restore()` clears them so that the dump's own rows take
  their place. It needs a superuser and refuses a database that is in use or
  that the worker is attached to.

Restore with the same Allgres version the dump was made with ([upgrade](upgrading.md) before the dump or after the restore), and give the new
server the same `ALLGRES_SECRET_KEY`: stored keys are encrypted with it, and
it is not in the dump.

**Schedule and retention.** Neither strategy is scheduled or pruned by
anything in this repo — that part is standard PostgreSQL operations, not
Allgres-specific, so it isn't automated here. A starting point for a
single-operator install, to adjust to your own RPO/RTO rather than treat
as a mandate: continuous WAL archiving plus a daily `pg_basebackup`,
keeping enough of both to restore to any point in the last 7-14 days
(a base backup is only as useful as the WAL segments after it are kept
alongside it), and a daily logical `pg_dump` kept for the same window as a
second, independent copy that doesn't depend on WAL continuity. Whatever
you pick, restore it somewhere non-production on a schedule too — a
backup nobody has restored is a hope, not a plan.

**Restore checklist (logical):**

```bash
# on the old server
pg_dumpall --globals-only -f globals.sql
pg_dump -Fc -d <db> -f backup.dump

# on the new server, without allgres in shared_preload_libraries
psql -d postgres -f globals.sql                    # "role postgres already exists" is expected
pg_restore --schema-only -d <db> backup.dump
psql -d <db> -c "SELECT allgres_private.prepare_restore()"
pg_restore --data-only --disable-triggers -d <db> backup.dump
# then set shared_preload_libraries = 'allgres' and the secret key, and restart
```

`pg_restore` must report no errors. `scripts/backup_restore_test.sh [db]` does
all of this into a temporary database on the same server and compares every
table row by row; CI runs it on PostgreSQL 16, 17 and 18.

Then run `SELECT allgres_public.fn_selftest();` once against the restored
database — it's a live diagnostic safe to run against real data (see
[Tests](testing.md)). On an install with much data of its own a few cases can
fail on the original too, so compare the two results.
