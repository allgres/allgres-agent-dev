-- Logical backup (docs/backup-and-restore.md).
--
-- pg_dump leaves out the rows of an extension's tables unless the extension
-- registers them. Every table is registered here, in one place, so a new one
-- cannot be forgotten. Each is dumped whole: a seeded row an operator edited or
-- deleted is the operator's data too, which is why prepare_restore() clears the
-- seed of a new install before the dump is loaded.
CREATE OR REPLACE FUNCTION allgres_private.tables_not_dumped()
RETURNS text[] LANGUAGE sql IMMUTABLE
AS $fn$
  SELECT ARRAY[
    'web_sessions',            -- working sign-in tokens; people sign in again
    'oauth_states',            -- sign-ins in progress, minutes long
    'local_execution_context', -- one transaction long
    'sql_function_allowlist'   -- the extension's own list, no operator rows
  ];
$fn$;

DO $do$
DECLARE t regclass;
BEGIN
  FOR t IN
    SELECT c.oid FROM pg_catalog.pg_class c
    WHERE c.relnamespace = 'allgres_private'::regnamespace AND c.relkind = 'r'
      AND c.relname <> ALL (allgres_private.tables_not_dumped())
    ORDER BY c.relname
  LOOP
    PERFORM pg_catalog.pg_extension_config_dump(t, '');
  END LOOP;
END
$do$;

-- Between `pg_restore --schema-only` and `--data-only`: empties the tables the
-- dump is about to fill. Only on a new install that nothing has used yet.
CREATE OR REPLACE FUNCTION allgres_private.prepare_restore()
RETURNS text
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
SET client_min_messages = warning  -- not a notice for each table CASCADE reaches
AS $fn$
DECLARE v_tables text;
BEGIN
  IF NOT (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) THEN
    RAISE EXCEPTION 'prepare_restore needs a superuser' USING ERRCODE = '42501';
  END IF;
  IF EXISTS (SELECT 1 FROM allgres_private.users) OR EXISTS (SELECT 1 FROM allgres_private.sessions)
     OR EXISTS (SELECT 1 FROM allgres_private.audit_log) OR EXISTS (SELECT 1 FROM allgres_private.projects)
     OR NOT EXISTS (SELECT 1 FROM allgres_private.agents WHERE name = 'system_root')
     OR EXISTS (SELECT 1 FROM allgres_private.agents
                WHERE created_at > (SELECT created_at FROM allgres_private.agents WHERE name = 'system_root')) THEN
    RAISE EXCEPTION 'this database is already in use: prepare_restore only clears a new install'
      USING HINT = 'Restore into a new database.';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_stat_activity WHERE datname = current_database() AND backend_type = 'allgres runtime') THEN
    RAISE EXCEPTION 'the Allgres worker is attached to this database and would act on half-restored rows'
      USING HINT = 'Take allgres out of shared_preload_libraries and restart, or point ALLGRES_DATABASE at another database, until the restore is done.';
  END IF;
  SELECT string_agg(c.oid::regclass::text, ', ') INTO v_tables
  FROM pg_extension e JOIN pg_class c ON c.oid = ANY (e.extconfig) WHERE e.extname = 'allgres';
  EXECUTE 'TRUNCATE ' || v_tables || ' CASCADE';
  RETURN 'ready: now pg_restore --data-only --disable-triggers';
END;
$fn$;
REVOKE ALL ON FUNCTION allgres_private.prepare_restore() FROM PUBLIC;
