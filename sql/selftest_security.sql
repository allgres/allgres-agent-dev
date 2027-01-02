-- fn_selftest's cases for the security fixes in docs/open-alpha-readiness.md.
CREATE OR REPLACE FUNCTION allgres_private.security_selftest_cases()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = allgres_private, allgres_public, pg_temp
AS $fn$
DECLARE
  v jsonb := '[]';
  ok boolean;
  n int := 0;
  a uuid; f uuid; t uuid; x text; r jsonb;
BEGIN
  -- No path names a Function like a built-in.
  FOREACH x IN ARRAY ARRAY['http_get', 'http_request', 'mcp_call', 'plpgsql', ' HTTP_Get '] LOOP
    BEGIN
      PERFORM fn_create_function(x, 'x', 'plpgsql', NULL, 'BEGIN RETURN p_args; END;', '{}');
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM LIKE '%reserved%' OR x <> lower(btrim(x)) THEN n := n + 1; END IF;
    END;
  END LOOP;
  f := (fn_create_function('zz28_fn', 'x', 'plpgsql', NULL, 'BEGIN RETURN p_args; END;', '{}')->>'function_id')::uuid;
  BEGIN
    UPDATE functions SET name = 'http_get' WHERE function_id = f;
  EXCEPTION WHEN raise_exception THEN n := n + 1;
  END;
  UPDATE functions SET description = 'y' WHERE function_id = f;
  ok := n = 6 AND NOT EXISTS (SELECT 1 FROM functions WHERE is_reserved_function_name(name));
  v := v || jsonb_build_object('name', 'functions_cannot_take_the_name_of_a_builtin', 'ok', COALESCE(ok, false));

  -- Nor does an agent's own create_function, nor a proposal from before.
  a := (fn_create_agent('zz28_agent', 'x')->>'agent_id')::uuid;
  PERFORM fn_set_agent_autonomy(a, 'auto');
  t := (fn_create_session(a, 'zz28')->>'task_id')::uuid;
  PERFORM fn_next_step(t);
  PERFORM fn_submit_result(t, jsonb_build_object('type', 'llm_response', 'content', '{}', 'parsed', jsonb_build_object(
    'action', 'create_function', 'name', 'Http_Get', 'description', 'x', 'body', 'BEGIN RETURN p_args; END;')));
  ok := EXISTS (SELECT 1 FROM execution_logs WHERE task_id = t AND content->>'reason' = 'create_function_rejected' AND content->>'message' LIKE '%reserved%')
    AND NOT EXISTS (SELECT 1 FROM change_proposals WHERE task_id = t);
  INSERT INTO change_proposals (agent_id, task_id, kind, proposed_changes, reason, base_generation)
  VALUES (a, t, 'create_function', '{"name": "http_request", "description": "x", "body": "BEGIN RETURN p_args; END;", "param_schema": {}}', 'x', 0)
  RETURNING proposal_id INTO f;
  BEGIN
    PERFORM fn_decide_proposal(f, true);
    ok := false;
  EXCEPTION WHEN raise_exception THEN ok := ok AND SQLERRM LIKE '%reserved%';
  END;
  v := v || jsonb_build_object('name', 'an_agent_cannot_create_a_function_named_like_a_builtin', 'ok', COALESCE(ok, false));

  -- A look-alike name is the same name to a grant, so there is only one.
  n := 0;
  FOREACH x IN ARRAY ARRAY['ZZ28_AGENT', ' zz28_agent ', (SELECT upper(name) FROM agents WHERE is_system ORDER BY name LIMIT 1)] LOOP
    BEGIN
      PERFORM fn_create_agent(x, 'x');
    EXCEPTION WHEN unique_violation THEN n := n + 1;
    END;
  END LOOP;
  BEGIN
    INSERT INTO agents (name) VALUES (' ZZ28_agent');
  EXCEPTION WHEN unique_violation THEN n := n + 1;
  END;
  v := v || jsonb_build_object('name', 'agent_names_differ_by_more_than_case_and_spaces', 'ok', n = 4);

  -- A grant goes away however it is typed, one stored oddly too.
  PERFORM fn_grant_permission(a, 'http_host', ' Api.ZZ28.Example ');
  ok := agent_has_permission(a, 'http_host', 'api.zz28.example')
    AND EXISTS (SELECT 1 FROM permissions WHERE agent_id = a AND resource_ref = 'api.zz28.example');
  INSERT INTO permissions (agent_id, resource_type, resource_ref) VALUES (a, 'http_host', 'Old.zz28.example'), (a, 'agent', 'General');
  PERFORM fn_revoke_permission(a, 'http_host', 'API.zz28.example');
  PERFORM fn_revoke_permission(a, 'http_host', ' old.zz28.example');
  PERFORM fn_revoke_permission(a, 'agent', 'general');
  ok := ok AND NOT EXISTS (SELECT 1 FROM permissions WHERE agent_id = a);
  v := v || jsonb_build_object('name', 'a_grant_is_revoked_however_it_is_typed', 'ok', COALESCE(ok, false));

  -- Roles are the cluster's: every one the extension makes carries its name.
  ok := NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_namespace s CROSS JOIN LATERAL pg_catalog.aclexplode(s.nspacl) g
    JOIN pg_catalog.pg_roles o ON o.oid = g.grantee
    WHERE s.nspname IN ('allgres', 'allgres_public', 'allgres_private', 'allgres_functions')
      AND o.rolname IN ('operator', 'worker', 'sandbox'));
  v := v || jsonb_build_object('name', 'roles_of_the_cluster_are_not_taken_over', 'ok', ok);

  -- pg_dump takes every table, whole; a new one is not forgotten.
  SELECT string_agg(c.relname, ', ') INTO x
  FROM pg_catalog.pg_class c CROSS JOIN pg_catalog.pg_extension e
  WHERE e.extname = 'allgres' AND c.relnamespace = 'allgres_private'::regnamespace AND c.relkind IN ('r', 'p')
    AND c.relname <> ALL (tables_not_dumped())
    AND COALESCE(e.extcondition[array_position(e.extconfig, c.oid)], 'missing') <> '';
  v := v || jsonb_build_object('name', 'pg_dump_takes_every_table', 'ok', x IS NULL, 'missing', x);
  ok := false;
  BEGIN
    PERFORM prepare_restore();
  EXCEPTION WHEN insufficient_privilege THEN ok := EXISTS (SELECT 1 FROM agents WHERE name = 'system_root');
  END;
  v := v || jsonb_build_object('name', 'prepare_restore_needs_a_superuser', 'ok', ok);
  RETURN v;
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS x = PG_EXCEPTION_CONTEXT;
  RETURN v || jsonb_build_object('name', 'security_cases_ran', 'ok', false, 'error', SQLERRM, 'at', x);
END;
$fn$;
