# Upgrading

Allgres is upgraded like any other PostgreSQL extension. Data stays where it is.

1. **Take a backup** ([backup-and-restore.md](backup-and-restore.md)). Of a
   database made by 0.1.0-alpha.3, `pg_dump` takes only part of the tables: use
   `pg_basebackup`, or copy the stopped data directory or volume.
2. **Install the new version** over the old one: the package, `cargo pgrx
   install`, or the container image on the same data volume.
3. **Restart PostgreSQL.** The workers load the library when it starts.
4. **Update the database**, as a superuser:

   ```sql
   ALTER EXTENSION allgres UPDATE;
   ```

Between steps 3 and 4 the worker does nothing, and the dashboard and the server
log say that this statement is still to be run. It runs as one transaction: when
it fails, the database is as it was and the message says what to change.

```sql
SELECT extversion FROM pg_extension WHERE extname = 'allgres';  -- what the database has
SELECT allgres.native_version();                               -- what the library is
SELECT allgres_public.fn_selftest();
```

To go back, restore the backup with the old version installed. There is no
script that goes down a version.

## What is kept

Everything people and agents made: accounts, chats, work and its records,
functions, schedules, keys, rights. What a person edited or deleted among the
built-in agents, providers and grants stays edited or deleted. A built-in prompt
is replaced by a newer one only when nobody had changed it.

## From 0.1.0-alpha.3

This is the oldest version with an upgrade. 0.1.0-alpha.1 and alpha.2, and
builds of the development branch between two releases, have none; the last are
recognized and refused.

- **Roles.** The cluster-wide roles `operator`, `worker` and `sandbox` are now
  `allgres_operator`, `allgres_worker` and `allgres_sandbox`. The old ones are
  not removed, since they may be yours, but lose their own rights on the
  objects of Allgres. What was given to them goes on working: `operator` is a
  member of `allgres_operator`, and `allgres_sandbox` is a member of `sandbox`,
  so the agents still reach what you granted to `sandbox`. Use the new names
  from now on. To remove the old ones, grant to `allgres_sandbox` what you had
  granted to `sandbox`, then in each database `DROP OWNED BY operator, worker,
  sandbox` and once `DROP ROLE operator, worker, sandbox`.
- **Names.** Two agents whose names differ only in case or outer spaces, or a
  function named `http_get`, `http_request`, `mcp_call` or `plpgsql`, stop the
  upgrade. The message names them; rename them and run it again.
- **Team messages** become a room, and earlier chats appear in the list of
  conversations.
- **Host names.** A dashboard that is opened under a DNS name needs that name in
  `ALLGRES_ALLOWED_HOSTS` ([configuration.md](configuration.md)).

## For developers

`sql/allgres--<released>--<this>.sql` is written by
`python3 scripts/make_upgrade_sql.py` from the installation script of the last
release (`tests/upgrade/`) and the files in `sql/`. Run it after every change in
`sql/`; CI fails when it is out of date. It carries over the statements that are
new or different, so write changes to a table as statements that can run on an
existing one (`ADD COLUMN IF NOT EXISTS`, `CREATE INDEX IF NOT EXISTS`). What
that cannot express goes into `sql/upgrade/<released>--<this>.before.sql` or
`.after.sql`.

`scripts/upgrade_test.sh` makes a database of the released version with data in
it, upgrades it, and compares every row with what was there and every table,
column, constraint, index, trigger, function and right with a new installation.

At a release: keep its installation script as
`tests/upgrade/allgres--<version>.sql.gz` with its own `<version>.data.sql` and
`<version>.after.sql`, set `RELEASED` in `scripts/make_upgrade_sql.py` and `from`
in `scripts/upgrade_test.sh`, and leave the earlier upgrade script in `sql/`:
PostgreSQL runs them one after another.
