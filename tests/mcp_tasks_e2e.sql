\set ON_ERROR_STOP on

-- Tools that take long (docs/adaptive-execution.md, 7.4), through the real worker
-- and the two built-in mock MCP servers, one for each revision of MCP Tasks. They
-- count what arrives. On each:
--   * a read and a write that outlast their request bring their result once;
--   * a failure reaches the body; a job the server forgot is not sent again;
--   * ten jobs, more than there are HTTP threads, leave room for a quick call;
--   * stopping the task tells the server.
DELETE FROM allgres_private.outbound_calls WHERE procedure_id IN (SELECT procedure_id FROM allgres_private.procedures WHERE name LIKE 'mtask_e2e_%');
DELETE FROM allgres_private.procedures WHERE name LIKE 'mtask_e2e_%';
DELETE FROM allgres_private.functions WHERE name LIKE 'mtask_e2e%';
DELETE FROM allgres_private.api_connections WHERE name LIKE 'mtask_e2e%';

INSERT INTO allgres_private.llm_providers (name, kind, base_url, is_enabled, allow_private_network)
VALUES ('mtask_e2e', 'openai_compat', 'http://127.0.0.1:8088/mock', true, true)
ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, is_enabled = true, allow_private_network = true;
SELECT allgres_public.fn_mcp_connect('mtask_e2e_old', 'http://127.0.0.1:8088/mock/mcp-tasks', 'none', NULL, true) IS NOT NULL AS old,
       allgres_public.fn_mcp_connect('mtask_e2e_new', 'http://127.0.0.1:8088/mock/mcp-tasks-2026', 'none', NULL, true) IS NOT NULL AS new;

CREATE PROCEDURE pg_temp.until(p_what text, p_sql text) LANGUAGE plpgsql AS $w$
DECLARE ok boolean;
BEGIN
  FOR i IN 1..300 LOOP
    EXECUTE p_sql INTO ok;
    IF ok THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
    COMMIT;
  END LOOP;
  RAISE EXCEPTION 'waited 30 seconds for: %', p_what;
END;
$w$;
CALL pg_temp.until('six tools', $$SELECT count(*) = 6 FROM allgres_private.mcp_tools JOIN allgres_private.api_connections USING (connection_id) WHERE name LIKE 'mtask_e2e_%'$$);

DO $setup$
DECLARE a uuid; p uuid; rd uuid; w uuid; c record; x record;
  -- The mock counts since the worker started, so each run of this file marks its calls.
  mark text := extract(epoch FROM pg_postmaster_start_time())::bigint || '-' || pg_backend_pid() || '-';
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'mtask_e2e';
  IF a IS NULL THEN a := (allgres_public.fn_create_agent('mtask_e2e')->>'agent_id')::uuid; END IF;
  PERFORM allgres_public.fn_set_policy(a, NULL, NULL, NULL, '{"provider":"mtask_e2e","model":"allgres-mock"}'::jsonb);
  UPDATE allgres_private.policies SET max_concurrent_tasks = 100 WHERE agent_id = a;
  FOR c IN SELECT connection_id, name, right(name, 3) AS era FROM allgres_private.api_connections WHERE name LIKE 'mtask_e2e_%' LOOP
    PERFORM allgres_public.fn_mcp_tool_set_risk(c.connection_id, 'get_status', 'read');
    PERFORM allgres_public.fn_mcp_tool_set_risk(c.connection_id, 'move_arm', 'physical');
    rd := (allgres_public.fn_mcp_tool_register(c.connection_id, 'get_status')->>'function_id')::uuid;
    w := (allgres_public.fn_mcp_tool_register(c.connection_id, 'move_arm')->>'function_id')::uuid;
    UPDATE allgres_private.functions SET name = c.name || '_read' WHERE function_id = rd;
    UPDATE allgres_private.functions SET name = c.name || '_move' WHERE function_id = w;
    FOR x IN SELECT * FROM (VALUES
      ('read', $b$p_result := jsonb_build_object('answer', allgres_private.fn_call('ERA_read', '{"job":3,"id":"RUNread"}'));$b$),
      ('write', $b$p_result := jsonb_build_object('answer', allgres_private.fn_call('ERA_move', '{"job":3,"id":"RUNwrite"}'));$b$),
      ('fail', $b$BEGIN PERFORM allgres_private.fn_call('ERA_read', '{"job":"fail","id":"RUNfail"}'); EXCEPTION WHEN raise_exception THEN p_result := jsonb_build_object('answer', SQLERRM); END;$b$),
      ('lost', $b$p_result := jsonb_build_object('answer', allgres_private.fn_call('ERA_move', '{"job":"lost","id":"RUNlost"}'));$b$),
      ('stop', $b$p_result := jsonb_build_object('answer', allgres_private.fn_call('ERA_read', '{"job":900,"id":"RUNstop"}'));$b$),
      ('many', $b$p_result := jsonb_build_object('answer', allgres_private.fn_call('ERA_read', '{"job":8,"id":"RUNmany"}'));$b$),
      ('quick', $b$p_result := jsonb_build_object('answer', allgres_private.fn_call('ERA_read', '{}'));$b$),
      ('count', $b$DECLARE v jsonb := '{}'; k text;
        BEGIN
          FOREACH k IN ARRAY ARRAY['read','write','fail','lost','many','stop','cancel stop'] LOOP
            v := v || jsonb_build_object(k, allgres_private.fn_call('ERA_read', jsonb_build_object('count_of', CASE WHEN k LIKE 'cancel %' THEN 'cancel RUNstop' ELSE 'RUN' || k END))->'count');
          END LOOP;
          p_result := v;
        END;$b$)) AS v(name, body)
    LOOP
      p := (allgres_public.fn_create_procedure(c.name || '_' || x.name, x.name, 'BEGIN ' || replace(replace(x.body, 'ERA', c.name), 'RUN', mark || c.era) || ' END')->>'procedure_id')::uuid;
      PERFORM allgres_public.fn_bind_procedure_function(p, rd);
      PERFORM allgres_public.fn_bind_procedure_function(p, w);
      PERFORM allgres_public.fn_grant_permission(a, 'procedure', c.name || '_' || x.name);
    END LOOP;
  END LOOP;
  IF (SELECT array_agg(DISTINCT tool_name) FROM allgres_private.mcp_tools JOIN allgres_private.api_connections USING (connection_id) WHERE name = 'mtask_e2e_old' AND takes_tasks) <> '{get_status,move_arm}' THEN
    RAISE EXCEPTION 'discovery did not see which tools take tasks';
  END IF;
END;
$setup$;
CALL pg_temp.until('the procedures to be built', $$SELECT count(*) = 16 AND bool_and(build_status = 'built') FROM allgres_private.procedures WHERE name LIKE 'mtask_e2e_%' AND body LIKE '%fn_call(''mtask%'$$);

CREATE TEMP TABLE mtask_run (what text, era text, task_id uuid);
CREATE FUNCTION pg_temp.run(p_kind text) RETURNS void LANGUAGE plpgsql AS $w$
DECLARE a uuid; t uuid; e text;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'mtask_e2e';
  FOREACH e IN ARRAY ARRAY['old', 'new'] LOOP
    t := (allgres_public.fn_create_session(a, p_kind)->>'task_id')::uuid;
    UPDATE allgres_private.tasks SET status = 'running' WHERE task_id = t;
    INSERT INTO allgres_private.procedure_calls (task_id, procedure_id, agent_id, args, direct)
    SELECT t, procedure_id, a, '{}', true FROM allgres_private.procedures WHERE name = 'mtask_e2e_' || e || '_' || p_kind;
    INSERT INTO mtask_run VALUES (p_kind, e, t);
  END LOOP;
END;
$w$;
CREATE FUNCTION pg_temp.done(p_kind text) RETURNS boolean LANGUAGE sql AS $w$
  SELECT bool_and(t.status = 'completed') FROM allgres_private.tasks t JOIN mtask_run USING (task_id) WHERE what = p_kind
$w$;
CREATE FUNCTION pg_temp.asked(p_kind text, p_reason text) RETURNS boolean LANGUAGE sql AS $w$
  SELECT count(*) = 2 FROM allgres_private.human_approvals h JOIN mtask_run USING (task_id) WHERE what = p_kind AND h.status = 'pending' AND h.payload->>'reason' LIKE p_reason
$w$;
CREATE FUNCTION pg_temp.yes(p_kind text) RETURNS bigint LANGUAGE sql AS $w$
  SELECT count(allgres_public.fn_decide_approval(approval_id, true)) FROM allgres_private.human_approvals h JOIN mtask_run USING (task_id) WHERE what = p_kind AND h.status = 'pending'
$w$;

-- Twenty jobs first; a quick call started while they all work is done before them.
SELECT count(pg_temp.run('many')) FROM generate_series(1, 10);
CALL pg_temp.until('twenty jobs at work', $$SELECT count(*) = 20 FROM allgres_private.mcp_jobs j JOIN allgres_private.outbound_calls USING (call_id) JOIN mtask_run USING (task_id) WHERE ask_at IS NOT NULL$$);
SELECT pg_temp.run('quick');
CALL pg_temp.until('the quick call', $$SELECT pg_temp.done('quick')$$);
DO $c$ BEGIN
  IF EXISTS (SELECT 1 FROM allgres_private.tasks t JOIN mtask_run USING (task_id) WHERE what = 'many' AND t.status = 'completed') THEN RAISE EXCEPTION 'the quick call waited for the long ones'; END IF;
END $c$;

SELECT pg_temp.run('read'), pg_temp.run('write'), pg_temp.run('fail'), pg_temp.run('lost'), pg_temp.run('stop');
CALL pg_temp.until('questions about the writes', $$SELECT pg_temp.asked('write', 'Execution requires%') AND pg_temp.asked('lost', 'Execution requires%')$$);
SELECT pg_temp.yes('write'), pg_temp.yes('lost');
CALL pg_temp.until('the jobs to stop to be at work', $$SELECT count(*) = 2 FROM allgres_private.mcp_jobs j JOIN allgres_private.outbound_calls USING (call_id) JOIN mtask_run USING (task_id) WHERE what = 'stop' AND note = 'mock is busy'$$);
SELECT count(allgres_public.fn_cancel_session(session_id)) FROM allgres_private.tasks JOIN mtask_run USING (task_id) WHERE what = 'stop';
-- The server forgot the job: was the arm moved? A person looks, then the agent goes on.
CALL pg_temp.until('questions about the lost writes', $$SELECT pg_temp.asked('lost', '%may already have executed%')$$);
SELECT pg_temp.yes('lost');
CALL pg_temp.until('every run to end', $$SELECT bool_and(t.status IN ('completed', 'failed', 'cancelled')) FROM allgres_private.tasks t JOIN mtask_run USING (task_id)$$);
CALL pg_temp.until('the servers to be told to stop', $$SELECT count(*) = 2 FROM allgres_private.mcp_jobs j JOIN allgres_private.outbound_calls USING (call_id) JOIN mtask_run USING (task_id) WHERE what = 'stop' AND ask = 'cancel' AND ask_at IS NULL$$);

SELECT pg_temp.run('count');
CALL pg_temp.until('the count', $$SELECT pg_temp.done('count')$$);
DO $result$
DECLARE r record;
BEGIN
  FOR r IN SELECT m.what AS kind, m.era, t.status, t.output, t.error FROM mtask_run m JOIN allgres_private.tasks t USING (task_id) LOOP
    IF (CASE r.kind
      WHEN 'stop' THEN r.status = 'cancelled'
      WHEN 'lost' THEN r.status = 'completed'
      WHEN 'fail' THEN r.status = 'completed' AND r.output::text LIKE '%the mock broke%'
      WHEN 'write' THEN r.status = 'completed' AND r.output::text LIKE '%mock move_arm finished%'
      WHEN 'quick' THEN r.status = 'completed' AND r.output::text LIKE '%mock get_status ran%'
      WHEN 'count' THEN r.output->'result' = '{"read":1,"write":1,"fail":1,"lost":1,"many":10,"stop":1,"cancel stop":1}'
      ELSE r.status = 'completed' AND r.output::text LIKE '%mock get_status finished%' END) IS NOT TRUE THEN
      RAISE EXCEPTION '% (%): % % %', r.kind, r.era, r.status, r.output, r.error;
    END IF;
  END LOOP;
END;
$result$;
DELETE FROM allgres_private.llm_providers WHERE name = 'mtask_e2e' AND NOT EXISTS (SELECT 1 FROM allgres_private.outbound_calls o WHERE o.provider_id = llm_providers.provider_id);
SELECT 'mcp tasks e2e ok' AS result;
