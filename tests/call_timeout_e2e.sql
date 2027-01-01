\set ON_ERROR_STOP on
-- How long a call may take is set on its provider or connection. The mock model
-- answers after 15 seconds and the mock tool after 6; each is given 5, through the
-- real worker. What a longer time does is in fn_selftest (the watchdog waits too).
INSERT INTO allgres_private.llm_providers (name, kind, base_url, is_enabled, allow_private_network)
VALUES ('tmo_e2e', 'openai_compat', 'http://127.0.0.1:8088/mock/slow', true, true)
ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, is_enabled = true, allow_private_network = true;
SELECT allgres_public.fn_set_provider((SELECT provider_id FROM allgres_private.llm_providers WHERE name = 'tmo_e2e'), p_timeout_seconds => 5);
DELETE FROM allgres_private.outbound_calls WHERE connection_id IN (SELECT connection_id FROM allgres_private.api_connections WHERE name = 'tmo_e2e');
DELETE FROM allgres_private.functions WHERE name = 'tmo_e2e_look';
DELETE FROM allgres_private.api_connections WHERE name = 'tmo_e2e';

CREATE TEMP TABLE tmo (what text, call_id uuid, task_id uuid);
DO $setup$
DECLARE a uuid; c uuid; f uuid; t uuid; o uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'tmo_e2e';
  IF a IS NULL THEN a := (allgres_public.fn_create_agent('tmo_e2e')->>'agent_id')::uuid; END IF;
  PERFORM allgres_public.fn_set_policy(a, NULL, NULL, NULL, '{"provider":"tmo_e2e","model":"allgres-mock"}'::jsonb);
  INSERT INTO allgres_private.api_connections (name, kind, base_url, auth_kind, allow_private_network) VALUES ('tmo_e2e', 'mcp', 'http://127.0.0.1:8088/mock/mcp', 'none', true) RETURNING connection_id INTO c;
  PERFORM allgres_public.fn_set_connection(c, p_timeout_seconds => 5);
  f := (allgres_public.fn_create_function('tmo_e2e_look', 'x', 'mcp_call', '{"tool":"get_status"}', NULL, '{}', NULL, c)->>'function_id')::uuid;
  INSERT INTO allgres_private.mcp_tools (connection_id, tool_name, input_schema, fingerprint, risk, approval, status, registered_function_id)
  VALUES (c, 'get_status', '{}', 'x', 'read', 'none', 'registered', f);
  INSERT INTO tmo VALUES ('model', NULL, (allgres_public.fn_create_session(a, 'timeout e2e model')->>'task_id')::uuid);
  -- A procedure asks the tool.
  t := (allgres_public.fn_create_procedure('tmo_e2e_' || extract(epoch FROM clock_timestamp())::bigint, 'x', $b$BEGIN p_result := jsonb_build_object('answer', allgres_private.fn_call('tmo_e2e_look', '{"mock":"slow","id":"tmo"}')); END$b$)->>'procedure_id')::uuid;
  PERFORM allgres_public.fn_bind_procedure_function(t, f);
  PERFORM allgres_public.fn_grant_permission(a, 'procedure', (SELECT name FROM allgres_private.procedures WHERE procedure_id = t));
  CREATE TEMP TABLE tmo_proc AS SELECT t AS procedure_id, a AS agent_id;
END;
$setup$;
CREATE PROCEDURE pg_temp.until(p_what text, p_sql text) LANGUAGE plpgsql AS $w$
DECLARE ok boolean;
BEGIN
  FOR i IN 1..200 LOOP
    EXECUTE p_sql INTO ok;
    IF ok THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
    COMMIT;
  END LOOP;
  RAISE EXCEPTION 'waited 20 seconds for: %', p_what;
END;
$w$;
CALL pg_temp.until('the procedure to be built', $$SELECT build_status = 'built' FROM allgres_private.procedures JOIN tmo_proc USING (procedure_id)$$);
DO $run$
DECLARE t uuid; r tmo_proc%ROWTYPE;
BEGIN
  SELECT * INTO r FROM tmo_proc;
  t := (allgres_public.fn_create_session(r.agent_id, 'timeout e2e tool')->>'task_id')::uuid;
  UPDATE allgres_private.tasks SET status = 'running' WHERE task_id = t;
  INSERT INTO allgres_private.procedure_calls (task_id, procedure_id, agent_id, args, direct) VALUES (t, r.procedure_id, r.agent_id, '{}', true);
  INSERT INTO tmo VALUES ('tool', NULL, t);
END;
$run$;
CALL pg_temp.until('both to be given up', $$SELECT count(DISTINCT what) = 2 FROM tmo JOIN allgres_private.outbound_calls o USING (task_id) WHERE o.status NOT IN ('queued', 'in_flight')$$);
DO $c$
DECLARE r record;
BEGIN
  FOR r IN SELECT DISTINCT ON (what) what, o.status, o.response_status, o.response_body, o.timeout_seconds, extract(epoch FROM o.updated_at - o.created_at) AS took
    FROM tmo JOIN allgres_private.outbound_calls o USING (task_id) ORDER BY what, o.created_at LOOP
    IF r.timeout_seconds <> 5 OR r.response_status <> 0 OR r.response_body NOT LIKE '%timeout%' OR r.took NOT BETWEEN 4.5 AND 12 THEN RAISE EXCEPTION 'not given up after 5 seconds: %', r; END IF;
  END LOOP;
END;
$c$;
SELECT count(allgres_public.fn_cancel_session(session_id)) FROM allgres_private.tasks JOIN tmo USING (task_id);
SELECT 'call timeout e2e ok' AS result;
