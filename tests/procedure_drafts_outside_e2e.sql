\set ON_ERROR_STOP on

-- A schedule's work that writes outside the database becomes a procedure
-- (docs/adaptive-execution.md, V3), through the real worker and the built-in
-- mock MCP server, which counts what arrives:
--   * nothing a draft would send is sent, on past runs, new runs and samples;
--   * a draft that sends something else, or leaves the write out, is wrong;
--   * after approval each run of the schedule sends once, when a person says yes.
DELETE FROM allgres_private.schedules WHERE name = 'draftout_e2e';
DROP TABLE IF EXISTS public.draftout_e2e_level;
CREATE TABLE public.draftout_e2e_level (day date, x int);
INSERT INTO public.draftout_e2e_level SELECT current_date - i, 10 + i FROM generate_series(0, 8) i;
GRANT SELECT ON public.draftout_e2e_level TO allgres_sandbox;

INSERT INTO allgres_private.llm_providers (name, kind, base_url, is_enabled, allow_private_network)
VALUES ('draftout_e2e', 'openai_compat', 'http://127.0.0.1:8088/mock', true, true)
ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, is_enabled = true, allow_private_network = true;
INSERT INTO allgres_private.llm_model_prices (provider_id, model, input_price_per_1k, output_price_per_1k)
SELECT provider_id, 'draftout-mock', 0.001, 0.001 FROM allgres_private.llm_providers WHERE name = 'draftout_e2e' ON CONFLICT DO NOTHING;
SELECT connection_id IS NULL AS fresh FROM (SELECT 1) x LEFT JOIN allgres_private.api_connections ON name = 'draftout_e2e' \gset
\if :fresh
SELECT allgres_public.fn_mcp_connect('draftout_e2e', 'http://127.0.0.1:8088/mock/mcp', 'none', NULL, true);
\endif

CREATE PROCEDURE pg_temp.until(p_what text, p_sql text) LANGUAGE plpgsql AS $w$
DECLARE ok boolean;
BEGIN
  FOR i IN 1..400 LOOP
    EXECUTE p_sql INTO ok;
    IF ok THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
    COMMIT;
  END LOOP;
  RAISE EXCEPTION 'not within 40 seconds: %; the draft is %', p_what, (SELECT jsonb_agg(allgres_private.draft_json(draft_id) - 'body') FROM allgres_private.procedure_drafts JOIN allgres_private.work_kinds k USING (kind_id) WHERE k.name = 'draftout_e2e');
END;
$w$;
CALL pg_temp.until('the tools', $$SELECT count(*) = 3 FROM allgres_private.mcp_tools JOIN allgres_private.api_connections USING (connection_id) WHERE name = 'draftout_e2e'$$);

-- Marks this run's calls: the mock counts since the worker started.
CREATE TEMP TABLE mark AS SELECT 'draftout-' || pg_backend_pid() || '-' || extract(epoch FROM now())::bigint AS id;
-- What the mock creator answers comes from a line of the description, which only the creator is sent.
CREATE FUNCTION pg_temp.draft(p_body text) RETURNS text LANGUAGE sql AS $f$
  SELECT E'Move the arm to the level of the day.\nMOCK_ACTION: ' || jsonb_build_object('action', 'draft_procedure', 'reason', 'read, then move', 'steps', '[]'::jsonb,
    'body', replace(p_body, 'MARK', (SELECT id FROM mark)))::text
$f$;
CREATE TEMP VIEW d AS SELECT x.*, allgres_private.draft_json(x.draft_id) AS j FROM allgres_private.procedure_drafts x JOIN allgres_private.work_kinds k USING (kind_id) WHERE k.name = 'draftout_e2e';
CREATE TEMP VIEW last_run AS SELECT t.task_id, t.status, t.output->>'answer' AS answer FROM allgres_private.schedules s JOIN allgres_private.tasks t ON t.session_id = s.last_session_id WHERE s.name = 'draftout_e2e';
CREATE PROCEDURE pg_temp.yes() LANGUAGE plpgsql AS $w$
BEGIN
  CALL pg_temp.until('the question before the write', $$SELECT EXISTS (SELECT 1 FROM allgres_private.human_approvals JOIN last_run USING (task_id) WHERE human_approvals.status = 'pending')$$);
  PERFORM allgres_public.fn_decide_approval((SELECT approval_id FROM allgres_private.human_approvals JOIN last_run USING (task_id) WHERE human_approvals.status = 'pending'), true);
  COMMIT;
  CALL pg_temp.until('the run to end', $$SELECT status = 'completed' FROM last_run$$);
END;
$w$;
DO $setup$
DECLARE a uuid; sc uuid; t uuid; conn uuid; w jsonb; f allgres_private.functions; v_args jsonb;
BEGIN
  SELECT connection_id INTO conn FROM allgres_private.api_connections WHERE name = 'draftout_e2e';
  PERFORM allgres_public.fn_mcp_tool_set_risk(conn, 'get_status', 'read');
  PERFORM allgres_public.fn_mcp_tool_set_risk(conn, 'move_arm', 'physical');
  PERFORM allgres_public.fn_mcp_tool_register(conn, 'get_status');
  w := allgres_public.fn_mcp_tool_register(conn, 'move_arm');
  UPDATE allgres_private.functions SET name = 'draftout_e2e_move' WHERE function_id = (w->>'function_id')::uuid RETURNING * INTO f;
  UPDATE allgres_private.functions SET name = 'draftout_e2e_read' WHERE function_id = (SELECT registered_function_id FROM allgres_private.mcp_tools WHERE connection_id = conn AND tool_name = 'get_status');
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'draftout_e2e';
  IF a IS NULL THEN a := (allgres_public.fn_create_agent('draftout_e2e')->>'agent_id')::uuid; END IF;
  v_args := jsonb_build_object('id', (SELECT id FROM mark), 'x', 10);
  PERFORM allgres_public.fn_set_policy(a, 'MOCK_BY_MODEL: ' || jsonb_build_object('draftout-mock', jsonb_build_array(
    jsonb_build_object('action', 'call_function', 'function', f.name, 'args', v_args)::text, '{"action":"final_answer","answer":"moved to 10"}'))::text,
    NULL, NULL, '{"provider":"draftout_e2e","model":"draftout-mock"}'::jsonb);
  PERFORM allgres_public.fn_grant_permission(a, 'procedure', p.name) FROM allgres_private.procedures p JOIN allgres_private.procedure_function_bindings USING (procedure_id)
    WHERE function_id IN (SELECT registered_function_id FROM allgres_private.mcp_tools WHERE connection_id = conn);
  sc := (allgres_public.fn_create_schedule('draftout_e2e', a, 'Move the arm to the level of the day', 86400, p_start_at => now() + interval '1 day')->>'schedule_id')::uuid;
  -- Eight days on which the agent did it, as the log and the calls keep them.
  FOR i IN 1..8 LOOP
    v_args := v_args || jsonb_build_object('x', 10 + i);
    t := (allgres_public.fn_create_session(a, 'Move the arm to the level of the day', NULL, sc)->>'task_id')::uuid;
    PERFORM allgres_private.append_log(t, 1, 'assistant', to_jsonb(jsonb_build_object('action', 'call_function', 'function', f.name, 'args', v_args)::text));
    PERFORM allgres_private.append_log(t, 2, 'function', jsonb_build_object('function', f.name, 'result', 'ok'));
    PERFORM allgres_private.append_log(t, 3, 'assistant', to_jsonb(format('{"action":"final_answer","answer":"moved to %s"}', 10 + i)));
    INSERT INTO allgres_private.outbound_calls (task_id, kind, function, url, method, request_body, status, response_status, response_body, procedure_function_id)
    VALUES (t, 'mcp', 'mcp_call', 'http://127.0.0.1:8088/mock/mcp', 'POST', allgres_private.mcp_call_body('move_arm', v_args), 'harvested', 200,
      '{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"ok"}]}}', f.function_id);
    UPDATE allgres_private.tasks SET status = 'completed', created_at = now() - make_interval(days => i), updated_at = now() - make_interval(days => i),
      output = jsonb_build_object('answer', 'moved to ' || (10 + i)) WHERE task_id = t;
  END LOOP;
  -- It says the right thing, but would send something else.
  PERFORM allgres_public.fn_work_save(NULL, 'draftout_e2e', pg_temp.draft($b$DECLARE v int;
  BEGIN
    SELECT x INTO v FROM public.draftout_e2e_level WHERE day = (p_args->>'scheduled_at')::timestamptz::date;
    PERFORM allgres_private.fn_call('draftout_e2e_move', jsonb_build_object('id', 'MARK', 'x', v + 1));
    p_result := jsonb_build_object('answer', 'moved to ' || v);
  END;$b$), sc);
  PERFORM allgres_public.fn_work_draft_start(kind_id, 5, 1, '{"provider":"draftout_e2e","model":"draftout-mock"}') FROM allgres_private.work_kinds WHERE name = 'draftout_e2e';
END;
$setup$;

CALL pg_temp.until('the draft that sends something else', $$SELECT attempt = 2 AND j->>'state' = 'wrong' FROM d$$);
DO $wrong$
BEGIN
  IF EXISTS (SELECT 1 FROM d, jsonb_array_elements(j->'runs') r WHERE r->>'reason' NOT LIKE '%it called "draftout_e2e_move" with%which the agent did not') THEN RAISE EXCEPTION 'something else: %', (SELECT j->'runs' FROM d); END IF;
  UPDATE allgres_private.work_kinds SET description = pg_temp.draft($b$BEGIN
    p_result := (SELECT jsonb_build_object('answer', 'moved to ' || x) FROM public.draftout_e2e_level WHERE day = (p_args->>'scheduled_at')::timestamptz::date);
  END;$b$) WHERE name = 'draftout_e2e';
  PERFORM allgres_public.fn_work_draft_revise(draft_id) FROM d;
END;
$wrong$;
CALL pg_temp.until('the draft that leaves the write out', $$SELECT attempt = 3 AND j->>'state' = 'wrong' FROM d$$);
DO $left$
BEGIN
  IF EXISTS (SELECT 1 FROM d, jsonb_array_elements(j->'runs') r WHERE r->>'reason' NOT LIKE 'it left out "draftout_e2e_move"%') THEN RAISE EXCEPTION 'left out: %', (SELECT j->'runs' FROM d); END IF;
  UPDATE allgres_private.work_kinds SET description = pg_temp.draft($b$DECLARE v int; v_said jsonb;
  BEGIN
    SELECT x INTO v FROM public.draftout_e2e_level WHERE day = (p_args->>'scheduled_at')::timestamptz::date;
    v_said := allgres_private.fn_call('draftout_e2e_move', jsonb_build_object('id', 'MARK', 'x', v));
    IF v_said #>> '{}' NOT IN ('ok') AND v_said #>> '{}' NOT LIKE 'mock move_arm ran%' THEN p_result := '{"fallback":true,"reason":"it did not move"}'; RETURN; END IF;
    p_result := jsonb_build_object('answer', 'moved to ' || v);
  END;$b$) WHERE name = 'draftout_e2e';
  PERFORM allgres_public.fn_work_draft_revise(draft_id) FROM d;
END;
$left$;
CALL pg_temp.until('the past runs', $$SELECT j->>'state' = 'waiting' FROM d$$);
DO $c$ BEGIN IF (SELECT j->'counts' FROM d) <> '{"proven":4,"right_shown":4,"wrong":0,"open":0,"handed_over":0,"busy":0}' THEN RAISE EXCEPTION 'past runs: %', (SELECT j - 'body' FROM d); END IF; END $c$;

-- The agent does a new one: its write goes out, the draft's does not.
SELECT allgres_public.fn_run_schedule_now(schedule_id) FROM allgres_private.schedules WHERE name = 'draftout_e2e';
CALL pg_temp.yes();
CALL pg_temp.until('a new run', $$SELECT j->>'state' = 'ready' FROM d$$);
CREATE TEMP VIEW sent AS SELECT o.task_id FROM allgres_private.outbound_calls o WHERE o.kind = 'mcp' AND o.request_body->'params'->'arguments'->>'id' = (SELECT id FROM mark) AND o.url = 'http://127.0.0.1:8088/mock/mcp' AND o.connection_id IS NOT NULL;
DO $c$ BEGIN IF (SELECT array_agg(task_id) FROM sent) IS DISTINCT FROM ARRAY[(SELECT task_id FROM last_run)] THEN RAISE EXCEPTION 'a draft sent something: %', (SELECT array_agg(task_id) FROM sent); END IF; END $c$;

-- The procedure does it, once, when a person says yes.
SELECT allgres_public.fn_work_draft_approve(draft_id) FROM d;
SELECT allgres_public.fn_run_schedule_now(schedule_id) FROM allgres_private.schedules WHERE name = 'draftout_e2e';
CALL pg_temp.yes();
DO $c$ BEGIN
  IF (SELECT answer FROM last_run) <> 'moved to 10' OR (SELECT count(*) FROM sent) <> 2 OR EXISTS (SELECT 1 FROM allgres_private.outbound_calls JOIN last_run USING (task_id) WHERE kind = 'llm') THEN
    RAISE EXCEPTION 'the approved run: %, % sent', (SELECT answer FROM last_run), (SELECT count(*) FROM sent);
  END IF;
END $c$;

-- The twentieth is the agent's again. What the procedure would send beside it is only compared.
INSERT INTO allgres_private.procedure_calls (task_id, procedure_id, agent_id, args, status, direct, created_at)
SELECT c.task_id, c.procedure_id, c.agent_id, c.args, 'harvested', true, clock_timestamp() FROM allgres_private.procedure_calls c JOIN last_run USING (task_id), generate_series(1, 18);
SELECT allgres_public.fn_run_schedule_now(schedule_id) FROM allgres_private.schedules WHERE name = 'draftout_e2e';
CALL pg_temp.yes();
CALL pg_temp.until('the sample', $$SELECT EXISTS (SELECT 1 FROM d, jsonb_array_elements(j->'runs') r WHERE (r->>'sample')::boolean AND r->>'outcome' = 'right')$$);
DO $c$ BEGIN IF (SELECT count(*) FROM sent) <> 3 THEN RAISE EXCEPTION '% sent, not 3', (SELECT count(*) FROM sent); END IF; END $c$;

-- What the server itself counted.
DO $count$
DECLARE p uuid; a uuid := (SELECT agent_id FROM allgres_private.agents WHERE name = 'draftout_e2e');
BEGIN
  DELETE FROM allgres_private.outbound_calls WHERE procedure_id = (SELECT procedure_id FROM allgres_private.procedures WHERE name = 'draftout_e2e_count');
  DELETE FROM allgres_private.procedures WHERE name = 'draftout_e2e_count';
  p := (allgres_public.fn_create_procedure('draftout_e2e_count', 'count', $b$BEGIN p_result := allgres_private.fn_call('draftout_e2e_read', p_args); END$b$)->>'procedure_id')::uuid;
  PERFORM allgres_public.fn_bind_procedure_function(p, function_id) FROM allgres_private.functions WHERE name = 'draftout_e2e_read';
  PERFORM allgres_public.fn_grant_permission(a, 'procedure', 'draftout_e2e_count');
END;
$count$;
CALL pg_temp.until('the counting procedure to be built', $$SELECT build_status = 'built' FROM allgres_private.procedures WHERE name = 'draftout_e2e_count'$$);
CREATE TEMP TABLE counting (task_id uuid);
DO $count$
DECLARE a uuid := (SELECT agent_id FROM allgres_private.agents WHERE name = 'draftout_e2e'); t uuid;
BEGIN
  t := (allgres_public.fn_create_session(a, 'count')->>'task_id')::uuid;
  INSERT INTO counting VALUES (t);
  UPDATE allgres_private.tasks SET status = 'running' WHERE task_id = t;
  INSERT INTO allgres_private.procedure_calls (task_id, procedure_id, agent_id, args, direct) SELECT t, procedure_id, a, jsonb_build_object('count_of', (SELECT id FROM mark)), true FROM allgres_private.procedures WHERE name = 'draftout_e2e_count';
END;
$count$;
CALL pg_temp.until('the count', $$SELECT status = 'completed' FROM allgres_private.tasks JOIN counting USING (task_id)$$);
DO $c$ BEGIN IF (SELECT output->'result'->>'count' FROM allgres_private.tasks JOIN counting USING (task_id)) IS DISTINCT FROM '3' THEN RAISE EXCEPTION 'the server counted %', (SELECT output FROM allgres_private.tasks JOIN counting USING (task_id)); END IF; END $c$;
DELETE FROM allgres_private.schedules WHERE name = 'draftout_e2e';
DROP TABLE public.draftout_e2e_level;
\echo procedure drafts with outside writes e2e passed
