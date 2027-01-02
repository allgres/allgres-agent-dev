-- What the statements below cannot do by themselves.

-- The library PostgreSQL has loaded must be the new one.
DO $do$
BEGIN
  IF allgres.native_version() = '0.1.0-alpha.3' THEN
    RAISE EXCEPTION 'PostgreSQL still runs the library of allgres 0.1.0-alpha.3'
      USING HINT = 'Restart PostgreSQL, then run ALTER EXTENSION allgres UPDATE again.';
  END IF;
END
$do$;

-- Builds of the main branch between the two releases also say 0.1.0-alpha.3.
DO $do$
BEGIN
  IF to_regclass('allgres_private.conversations') IS NOT NULL THEN
    RAISE EXCEPTION 'this database was made by a development build after 0.1.0-alpha.3, which has no upgrade'
      USING HINT = 'Keep using that build, or start with a new database.';
  END IF;
END
$do$;

-- Names this version can no longer hold.
DO $do$
DECLARE v text;
BEGIN
  SELECT string_agg(names, '; ') INTO v FROM (
    SELECT string_agg(quote_literal(name), ', ' ORDER BY name) AS names
    FROM allgres_private.agents GROUP BY lower(btrim(name)) HAVING count(*) > 1) x;
  IF v IS NOT NULL THEN
    RAISE EXCEPTION 'these agents have the same name but for case or outer spaces: %', v
      USING HINT = 'Rename them (UPDATE allgres_private.agents SET name = ...), then run ALTER EXTENSION allgres UPDATE again.';
  END IF;
  SELECT string_agg(quote_literal(name), ', ') INTO v
  FROM allgres_private.functions WHERE lower(btrim(name)) IN ('http_get', 'http_request', 'mcp_call', 'plpgsql');
  IF v IS NOT NULL THEN
    RAISE EXCEPTION 'these functions have the name of a built-in: %', v
      USING HINT = 'Rename them in allgres_private.functions, then run ALTER EXTENSION allgres UPDATE again.';
  END IF;
END
$do$;

-- The cluster-wide roles operator, worker and sandbox are now allgres_operator,
-- allgres_worker and allgres_sandbox. The old ones may be somebody's own, so
-- they stay, but without rights on what belongs to Allgres. What was given to
-- them goes on working:
--   a login that used operator has the rights of allgres_operator through it;
--   what a person granted to sandbox reaches the agents, whose roles are in
--   allgres_sandbox, which is in sandbox.
DO $do$
DECLARE v_old text; v_schema text; r record;
BEGIN
  FOREACH v_old IN ARRAY ARRAY['operator', 'worker', 'sandbox'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'allgres_' || v_old) THEN
      EXECUTE format('CREATE ROLE %I %s', 'allgres_' || v_old, CASE v_old WHEN 'sandbox' THEN 'NOLOGIN' ELSE 'LOGIN' END);
    END IF;
    FOREACH v_schema IN ARRAY ARRAY['allgres', 'allgres_private', 'allgres_public'] LOOP
      EXECUTE format('REVOKE ALL ON SCHEMA %I FROM %I', v_schema, v_old);
      EXECUTE format('REVOKE ALL ON ALL TABLES IN SCHEMA %I FROM %I', v_schema, v_old);
      EXECUTE format('REVOKE ALL ON ALL SEQUENCES IN SCHEMA %I FROM %I', v_schema, v_old);
      EXECUTE format('REVOKE ALL ON ALL ROUTINES IN SCHEMA %I FROM %I', v_schema, v_old);
      EXECUTE format('ALTER DEFAULT PRIVILEGES IN SCHEMA %I REVOKE ALL ON TABLES FROM %I', v_schema, v_old);
      EXECUTE format('ALTER DEFAULT PRIVILEGES IN SCHEMA %I REVOKE ALL ON ROUTINES FROM %I', v_schema, v_old);
    END LOOP;
  END LOOP;
  REVOKE ALL ON SCHEMA allgres_functions FROM sandbox;
  GRANT allgres_operator TO operator;
  GRANT sandbox TO allgres_sandbox;
  REVOKE allgres_function_admin FROM worker;
  FOR r IN SELECT pg_role FROM allgres_private.agents WHERE pg_role IN (SELECT rolname FROM pg_roles) LOOP
    EXECUTE format('GRANT allgres_sandbox TO %I', r.pg_role);
    EXECUTE format('GRANT %I TO allgres_worker', r.pg_role);
  END LOOP;
  FOR r IN SELECT m.roleid::regrole AS pg_role, m.grantor::regrole AS grantor FROM pg_auth_members m
           WHERE m.member = 'worker'::regrole AND m.roleid IN (SELECT a.oid FROM pg_roles a JOIN allgres_private.agents ON pg_role = a.rolname) LOOP
    EXECUTE format('REVOKE %s FROM worker GRANTED BY %s', r.pg_role, r.grantor);
  END LOOP;
END
$do$;

-- These take other arguments now; the old forms would stay beside the new.
DROP FUNCTION allgres_public.fn_claim_outbound(integer, text);
DROP FUNCTION allgres_public.fn_create_schedule(text, uuid, text, integer, integer, timestamptz, timestamptz, numeric);
DROP FUNCTION allgres_public.fn_provider_probe_start(uuid);
DROP FUNCTION allgres_public.fn_set_connection(uuid, text, text, boolean, boolean, numeric);
DROP FUNCTION allgres_public.fn_set_procedure(uuid, text, boolean, text);
DROP FUNCTION allgres_public.fn_set_provider(uuid, text, boolean, boolean, text, text, text, text, text, boolean);
DROP FUNCTION allgres_public.fn_set_schedule(uuid, text, integer, boolean, integer, boolean, timestamptz, boolean, numeric, boolean);
