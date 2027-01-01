\set ON_ERROR_STOP on

-- Outside functions inside a procedure (docs/adaptive-execution.md, 7.3),
-- through the real worker and the built-in mock MCP server, which counts what
-- arrives:
--   * a read answers the body; a write needs a person, and arrives once however
--     often the body runs;
--   * a write whose input changed between two runs of the body is put to a person;
--   * a write whose outcome is unknown is not sent again: a person is asked, and
--     the agent goes on, told what was done;
--   * two writes of one kind need two names.
DELETE FROM allgres_private.outbound_calls WHERE procedure_id IN (SELECT procedure_id FROM allgres_private.procedures WHERE name LIKE 'fcall_e2e_%');
DELETE FROM allgres_private.procedures WHERE name LIKE 'fcall_e2e_%';
DELETE FROM allgres_private.functions WHERE name LIKE 'fcall_e2e%';
DELETE FROM allgres_private.api_connections WHERE name = 'fcall_e2e';
DROP TABLE IF EXISTS public.fcall_e2e_writes, public.fcall_e2e_x;
CREATE TABLE public.fcall_e2e_writes (run text);
CREATE TABLE public.fcall_e2e_x (x int);
INSERT INTO public.fcall_e2e_x VALUES (1);
GRANT INSERT ON public.fcall_e2e_writes TO allgres_sandbox;
GRANT SELECT ON public.fcall_e2e_x TO allgres_sandbox;

-- The mock counts since the worker started, so each run of this file marks its calls.
CREATE FUNCTION pg_temp.mark(p_body text) RETURNS text LANGUAGE sql AS $w$
  SELECT replace(p_body, 'RUN', extract(epoch FROM pg_postmaster_start_time())::bigint || '-' || pg_backend_pid() || '-')
$w$;

INSERT INTO allgres_private.llm_providers (name, kind, base_url, is_enabled, allow_private_network)
VALUES ('fcall_e2e', 'openai_compat', 'http://127.0.0.1:8088/mock', true, true)
ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, is_enabled = true, allow_private_network = true;
SELECT allgres_public.fn_mcp_connect('fcall_e2e', 'http://127.0.0.1:8088/mock/mcp', 'none', NULL, true) \gset fc_

DO $tools$
BEGIN
  FOR i IN 1..100 LOOP
    EXIT WHEN (SELECT count(*) FROM allgres_private.mcp_tools JOIN allgres_private.api_connections USING (connection_id) WHERE name = 'fcall_e2e') = 3;
    PERFORM pg_sleep(0.1);
    COMMIT;
  END LOOP;
END;
$tools$;

DO $setup$
DECLARE a uuid; conn uuid; p uuid; r uuid; w uuid; x record;
BEGIN
  SELECT connection_id INTO conn FROM allgres_private.api_connections WHERE name = 'fcall_e2e';
  PERFORM allgres_public.fn_mcp_tool_set_risk(conn, 'get_status', 'read');
  PERFORM allgres_public.fn_mcp_tool_set_risk(conn, 'move_arm', 'physical');
  r := (allgres_public.fn_mcp_tool_register(conn, 'get_status')->>'function_id')::uuid;
  w := (allgres_public.fn_mcp_tool_register(conn, 'move_arm')->>'function_id')::uuid;
  UPDATE allgres_private.functions SET name = 'fcall_e2e_read' WHERE function_id = r;
  UPDATE allgres_private.functions SET name = 'fcall_e2e_move' WHERE function_id = w;
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'fcall_e2e';
  IF a IS NULL THEN a := (allgres_public.fn_create_agent('fcall_e2e')->>'agent_id')::uuid; END IF;
  PERFORM allgres_public.fn_set_policy(a, NULL, NULL, NULL, '{"provider":"fcall_e2e","model":"allgres-mock"}'::jsonb);
  UPDATE allgres_private.policies SET max_concurrent_tasks = 20 WHERE agent_id = a;
  FOR x IN SELECT * FROM (VALUES
    -- Stops at four calls and a model step; the write before the first stop is there once in the end.
    ('fcall_e2e_once', $b$BEGIN
      INSERT INTO public.fcall_e2e_writes VALUES ('once');
      BEGIN p_result := allgres_private.fn_call('fcall_e2e_move', '{"x":1,"id":"RUNonce"}');
      EXCEPTION WHEN OTHERS THEN INSERT INTO public.fcall_e2e_writes VALUES ('swallowed'); END;
      -- A model that gets it wrong three times: more passes of the body after the write.
      BEGIN PERFORM allgres_private.fn_infer('say', '1'); EXCEPTION WHEN raise_exception THEN NULL; END;
      PERFORM allgres_private.fn_call('fcall_e2e_read', '{"n":1}');
      PERFORM allgres_private.fn_call('fcall_e2e_read', '{"n":2}');
      p_result := jsonb_build_object('answer', p_result #>> '{}', 'seen', allgres_private.fn_call('fcall_e2e_read', '{"count_of":"RUNonce"}')->'count');
    END$b$),
    ('fcall_e2e_changed', $b$BEGIN
      PERFORM allgres_private.fn_call('fcall_e2e_move', jsonb_build_object('id', 'RUNchanged', 'x', (SELECT x FROM public.fcall_e2e_x)));
      p_result := '{"answer":"moved"}';
    END$b$),
    ('fcall_e2e_unknown', $b$BEGIN
      PERFORM allgres_private.fn_call('fcall_e2e_move', '{"x":1,"id":"RUNunknown","mock":"fail"}');
      p_result := '{"answer":"moved"}';
    END$b$),
    ('fcall_e2e_names', $b$BEGIN
      PERFORM allgres_private.fn_call('fcall_e2e_move', '{"x":1,"id":"RUNnames"}', p_name => 'first');
      PERFORM allgres_private.fn_call('fcall_e2e_move', '{"x":1,"id":"RUNnames"}', p_name => 'second');
      p_result := '{"answer":"moved twice"}';
    END$b$),
    ('fcall_e2e_fallback', $b$BEGIN
      PERFORM allgres_private.fn_call('fcall_e2e_move', '{"x":1,"id":"RUNfallback"}');
      p_result := '{"fallback":true,"reason":"not written for this"}';
    END$b$)) AS v(name, body)
  LOOP
    p := (allgres_public.fn_create_procedure(x.name, x.name, pg_temp.mark(x.body))->>'procedure_id')::uuid;
    PERFORM allgres_public.fn_bind_procedure_function(p, r);
    PERFORM allgres_public.fn_bind_procedure_function(p, w);
    PERFORM allgres_public.fn_grant_permission(a, 'procedure', x.name);
  END LOOP;
  PERFORM allgres_public.fn_set_procedure_step(procedure_id, 'say', 'Say it.', '{"type":"text","one_of":["never"]}') FROM allgres_private.procedures WHERE name = 'fcall_e2e_once';
END;
$setup$;

CREATE TEMP TABLE fcall_run (name text, call_id uuid, task_id uuid);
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
-- Wait for a question about the run and say yes to it.
CREATE PROCEDURE pg_temp.yes(p_name text, p_reason text) LANGUAGE plpgsql AS $w$
DECLARE v_task uuid := (SELECT task_id FROM fcall_run WHERE name = p_name);
BEGIN
  CALL pg_temp.until(p_name || ': ' || p_reason, format('SELECT EXISTS (SELECT 1 FROM allgres_private.human_approvals WHERE task_id = %L AND status = ''pending'' AND payload->>''reason'' LIKE %L)', v_task, p_reason));
  PERFORM allgres_public.fn_decide_approval((SELECT approval_id FROM allgres_private.human_approvals WHERE task_id = v_task AND status = 'pending'), true);
  COMMIT;
END;
$w$;
-- Start a procedure for a task of its own.
CREATE FUNCTION pg_temp.run(p_name text) RETURNS void LANGUAGE plpgsql AS $w$
DECLARE a uuid; t uuid; c uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'fcall_e2e';
  t := (allgres_public.fn_create_session(a, p_name)->>'task_id')::uuid;
  UPDATE allgres_private.tasks SET status = 'running' WHERE task_id = t;
  INSERT INTO allgres_private.procedure_calls (task_id, procedure_id, agent_id, args, direct)
  SELECT t, procedure_id, a, '{}', true FROM allgres_private.procedures WHERE name = p_name RETURNING call_id INTO c;
  INSERT INTO fcall_run VALUES (p_name, c, t);
END;
$w$;
CREATE FUNCTION pg_temp.sent(p_name text) RETURNS bigint LANGUAGE sql AS $w$
  SELECT count(*) FROM allgres_private.outbound_calls o JOIN fcall_run r USING (task_id) WHERE r.name = p_name AND o.kind = 'mcp' AND o.method = 'POST' AND o.status <> 'queued'
    AND o.function = 'mcp_call' AND o.idempotency_key IS NOT NULL
$w$;

CALL pg_temp.until('the procedures to be built', $$SELECT count(*) = 5 AND bool_and(build_status = 'built') FROM allgres_private.procedures WHERE name LIKE 'fcall_e2e_%' AND name IN ('fcall_e2e_once','fcall_e2e_changed','fcall_e2e_unknown','fcall_e2e_names','fcall_e2e_fallback')$$);

SELECT count(pg_temp.run(name)) FROM allgres_private.procedures WHERE name IN ('fcall_e2e_once','fcall_e2e_changed','fcall_e2e_unknown','fcall_e2e_names','fcall_e2e_fallback');

-- Nothing goes out before a person has said yes.
CALL pg_temp.until('five questions', $$SELECT count(*) = 5 FROM allgres_private.human_approvals h JOIN fcall_run USING (task_id) WHERE h.status = 'pending'$$);
DO $c$ BEGIN IF (SELECT sum(pg_temp.sent(name)) FROM fcall_run) <> 0 THEN RAISE EXCEPTION 'a write went out without a yes'; END IF; END $c$;

CALL pg_temp.yes('fcall_e2e_once', 'Execution requires%');
UPDATE public.fcall_e2e_x SET x = 2;
CALL pg_temp.yes('fcall_e2e_changed', 'Execution requires%');
CALL pg_temp.yes('fcall_e2e_unknown', 'Execution requires%');
CALL pg_temp.yes('fcall_e2e_names', 'Execution requires%');
CALL pg_temp.yes('fcall_e2e_fallback', 'Execution requires%');

-- The run was repeated with x = 2: asked about, and not sent, until a person says yes.
CALL pg_temp.until('the changed write to be asked about', $$SELECT EXISTS (SELECT 1 FROM allgres_private.human_approvals h JOIN fcall_run r USING (task_id)
  WHERE r.name = 'fcall_e2e_changed' AND h.status = 'pending' AND h.payload->>'reason' LIKE '%would now send something else%')$$);
DO $c$ BEGIN IF pg_temp.sent('fcall_e2e_changed') <> 1 THEN RAISE EXCEPTION 'the changed write went out % times before the yes', pg_temp.sent('fcall_e2e_changed'); END IF; END $c$;
CALL pg_temp.yes('fcall_e2e_changed', '%would now send something else%');
CALL pg_temp.yes('fcall_e2e_names', 'Execution requires%');

-- A server error after the call: a person is asked to look, the write stays at one, and the agent goes on after that.
CALL pg_temp.yes('fcall_e2e_unknown', '%may already have executed%');
CALL pg_temp.until('every run to end', $$SELECT bool_and(t.status IN ('completed','failed')) FROM allgres_private.tasks t JOIN fcall_run USING (task_id)$$);

DO $result$
DECLARE r record; v jsonb;
BEGIN
  FOR r IN SELECT f.name, t.status, t.output, t.error, pg_temp.sent(f.name) AS sent FROM fcall_run f JOIN allgres_private.tasks t USING (task_id) LOOP
    IF r.status <> 'completed' OR r.sent <> 1 + (r.name IN ('fcall_e2e_changed', 'fcall_e2e_names'))::int THEN
      RAISE EXCEPTION '%: %, sent % times, % %', r.name, r.status, r.sent, r.output, r.error;
    END IF;
  END LOOP;
  SELECT output INTO v FROM allgres_private.tasks JOIN fcall_run USING (task_id) WHERE name = 'fcall_e2e_once';
  IF v->'result'->>'answer' NOT LIKE 'mock move_arm ran with%' OR v->'result'->'seen' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'once: %', v; END IF;
  IF (SELECT array_agg(run) FROM public.fcall_e2e_writes) IS DISTINCT FROM ARRAY['once'] THEN RAISE EXCEPTION 'writes: %', (SELECT array_agg(run) FROM public.fcall_e2e_writes); END IF;
  IF (SELECT count(*) FROM allgres_private.outbound_calls JOIN fcall_run USING (task_id) WHERE name = 'fcall_e2e_once' AND kind = 'infer') <> 3 THEN RAISE EXCEPTION 'the model step was not asked three times'; END IF;
  -- Whoever goes on is told what went out.
  FOR r IN SELECT name, (SELECT l.content FROM allgres_private.execution_logs l WHERE l.task_id = f.task_id AND l.content->>'handed_over' = 'true') AS told
           FROM fcall_run f WHERE name IN ('fcall_e2e_unknown', 'fcall_e2e_fallback') LOOP
    IF r.told->'already_done_outside'->0->>'call' IS DISTINCT FROM 'fcall_e2e_move' OR r.told->>'note' NOT LIKE '%do not do it again%' THEN RAISE EXCEPTION '% was handed over with %', r.name, r.told; END IF;
  END LOOP;
END;
$result$;

-- What the server itself counted.
DO $count$
DECLARE a uuid; p uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'fcall_e2e';
  p := (allgres_public.fn_create_procedure('fcall_e2e_count', 'count', pg_temp.mark($b$DECLARE v jsonb := '{}'; k text;
    BEGIN
      FOREACH k IN ARRAY ARRAY['once','changed','unknown','names','fallback'] LOOP
        v := v || jsonb_build_object(k, allgres_private.fn_call('fcall_e2e_read', jsonb_build_object('count_of', 'RUN' || k))->'count');
      END LOOP;
      p_result := v;
    END$b$))->>'procedure_id')::uuid;
  PERFORM allgres_public.fn_bind_procedure_function(p, function_id) FROM allgres_private.functions WHERE name = 'fcall_e2e_read';
  PERFORM allgres_public.fn_grant_permission(a, 'procedure', 'fcall_e2e_count');
END;
$count$;
CALL pg_temp.until('the counting procedure to be built', $$SELECT build_status = 'built' FROM allgres_private.procedures WHERE name = 'fcall_e2e_count'$$);
SELECT pg_temp.run('fcall_e2e_count');
CALL pg_temp.until('the count', $$SELECT t.status = 'completed' FROM allgres_private.tasks t JOIN fcall_run USING (task_id) WHERE name = 'fcall_e2e_count'$$);
DO $count$
DECLARE v jsonb := (SELECT output->'result' FROM allgres_private.tasks JOIN fcall_run USING (task_id) WHERE name = 'fcall_e2e_count');
BEGIN
  IF v IS DISTINCT FROM '{"once":1,"changed":2,"unknown":1,"names":2,"fallback":1}' THEN
    RAISE EXCEPTION 'the server counted %', v;
  END IF;
  RAISE NOTICE 'procedure outside functions: once, changed, unknown, named and handed over passed; the server counted %', v;
END;
$count$;

-- An answer that comes after the write was given up on changes nothing. (A worker
-- that is killed leaves the same row behind.)
DO $late$
DECLARE a uuid; p uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'fcall_e2e';
  p := (allgres_public.fn_create_procedure('fcall_e2e_late', 'late', $b$BEGIN
    PERFORM allgres_private.fn_call('fcall_e2e_move', '{"x":1,"id":"RUNlate","mock":"slow"}');
    p_result := '{"answer":"moved"}';
  END$b$)->>'procedure_id')::uuid;
  PERFORM allgres_public.fn_bind_procedure_function(p, function_id) FROM allgres_private.functions WHERE name = 'fcall_e2e_move';
  PERFORM allgres_public.fn_grant_permission(a, 'procedure', 'fcall_e2e_late');
END;
$late$;
CALL pg_temp.until('the late procedure to be built', $$SELECT build_status = 'built' FROM allgres_private.procedures WHERE name = 'fcall_e2e_late'$$);
SELECT pg_temp.run('fcall_e2e_late');
CALL pg_temp.yes('fcall_e2e_late', 'Execution requires%');
CALL pg_temp.until('the write to be under way', $$SELECT pg_temp.sent('fcall_e2e_late') = 1$$);
UPDATE allgres_private.outbound_calls SET updated_at = now() - interval '10 minutes' WHERE task_id = (SELECT task_id FROM fcall_run WHERE name = 'fcall_e2e_late') AND status = 'in_flight';
CALL pg_temp.yes('fcall_e2e_late', '%may already have executed%');
CALL pg_temp.until('the work to end without the answer', $$SELECT t.status = 'completed' FROM allgres_private.tasks t JOIN fcall_run USING (task_id) WHERE name = 'fcall_e2e_late'$$);
SELECT pg_sleep(6);
DO $c$ BEGIN
  IF pg_temp.sent('fcall_e2e_late') <> 1 OR (SELECT status FROM allgres_private.outbound_calls WHERE task_id = (SELECT task_id FROM fcall_run WHERE name = 'fcall_e2e_late') AND kind = 'mcp') <> 'lost' THEN RAISE EXCEPTION 'sent % times while its answer was late', pg_temp.sent('fcall_e2e_late'); END IF;
  RAISE NOTICE 'procedure outside functions: a late answer passed';
END $c$;
DROP TABLE public.fcall_e2e_writes, public.fcall_e2e_x;
