-- fn_selftest's cases for sql/mcp_tasks.sql. What needs the worker and a server
-- is in tests/mcp_tasks_e2e.sql.
CREATE OR REPLACE FUNCTION allgres_private.mcp_tasks_selftest_cases()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, allgres_public, pg_temp AS $fn$
DECLARE
  v jsonb := '[]'; ok boolean; a uuid; conn uuid; f_read uuid; f_write uuid; t uuid; o uuid; r jsonb; v_err text; x record;
  old_start text := '{"jsonrpc":"2.0","id":1,"result":{"task":{"taskId":"n1","status":"working","statusMessage":"warming up","pollInterval":5000}},"allgres_wire":{"version":"2025-11-25","session":"s1"}}';
  new_start text := '{"jsonrpc":"2.0","id":1,"result":{"resultType":"task","taskId":"n1","status":"working","pollIntervalMs":5000},"allgres_wire":{"version":"2026-07-28"}}';
  done text := '{"content":[{"type":"text","text":"cut"}]}';
BEGIN
  a := (fn_create_agent('zz27_agent', 'x')->>'agent_id')::uuid;
  INSERT INTO api_connections (name, kind, base_url, auth_kind, allow_private_network) VALUES ('zz27_mcp', 'mcp', 'http://192.0.2.11/mcp', 'none', true) RETURNING connection_id INTO conn;
  f_read := (fn_create_function('zz27_read', 'x', 'mcp_call', '{"tool":"look"}', NULL, '{}', NULL, conn)->>'function_id')::uuid;
  f_write := (fn_create_function('zz27_write', 'x', 'mcp_call', '{"tool":"cut"}', NULL, '{}', NULL, conn)->>'function_id')::uuid;
  INSERT INTO mcp_tools (connection_id, tool_name, input_schema, fingerprint, risk, approval, status, registered_function_id, takes_tasks)
  VALUES (conn, 'look', '{}', 'x', 'read', 'none', 'registered', f_read, true), (conn, 'cut', '{}', 'x', 'write', 'required', 'registered', f_write, false);
  ok := mcp_tool_takes_tasks(f_read) AND NOT mcp_tool_takes_tasks(f_write) AND NOT mcp_tool_takes_tasks(NULL)
    AND mcp_call_body('look', '{}', true)->'params' ? 'task' AND NOT mcp_call_body('look', '{}')->'params' ? 'task'
    AND mcp_job_pause('10', now(), 0) = '1 second' AND mcp_job_pause('5000', now(), 0) = '5 seconds' AND mcp_job_pause('999999999', now(), 0) = '1 hour'
    AND mcp_job_pause(NULL, now(), 0) = '2 seconds' AND mcp_job_pause('x', now() - interval '5 hours', 0) = '1 minute'
    AND mcp_job_pause(NULL, now(), 1) = '5 seconds' AND mcp_job_pause('1000', now(), 50) = '5 minutes';
  v := v || jsonb_build_object('name', 'a_long_tool_is_asked_as_often_as_its_server_says', 'ok', COALESCE(ok, false));

  -- An agent's call, on both revisions: nothing moves until the result is there.
  FOR x IN SELECT * FROM (VALUES (false, old_start), (true, new_start)) s(modern, start) LOOP
    t := (fn_create_session(a, 'selftest zz27')->>'task_id')::uuid;
    UPDATE tasks SET status = 'running' WHERE task_id = t;
    INSERT INTO outbound_calls (task_id, kind, function, url, method, request_body, status, connection_id, procedure_function_id, updated_at)
    VALUES (t, 'mcp', 'mcp_call', 'http://192.0.2.11/mcp', 'POST', mcp_call_body('look', '{}', true), 'in_flight', conn, f_read, now() - interval '1 day') RETURNING call_id INTO o;
    r := fn_complete_outbound(o, 200, x.start);
    ok := r->'submit'->>'action' = 'wait' AND (SELECT ask = 'get' AND ask_at = now() + interval '5 seconds' AND inline = x.modern FROM mcp_jobs WHERE call_id = o);
    -- The watchdog leaves it alone, and it is not due yet.
    PERFORM fn_watchdog(90);
    ok := ok AND (SELECT status FROM outbound_calls WHERE call_id = o) = 'in_flight' AND claim_mcp_jobs(9) = '[]';
    UPDATE mcp_jobs SET ask_at = now() WHERE call_id = o;
    r := claim_mcp_jobs(9);
    ok := ok AND r->0->'body' = '{"jsonrpc":"2.0","id":"allgres-get","method":"tasks/get","params":{"taskId":"n1"}}' AND r->0->'wire' ? 'version'
      AND (SELECT ask_at = now() + interval '90 seconds' FROM mcp_jobs WHERE call_id = o);
    -- No answer, an answer that is none, and one that says it is still working.
    PERFORM fn_complete_outbound(o, 0, 'gone');
    PERFORM fn_complete_outbound(o, 502, '<html>');
    ok := ok AND (SELECT misses = 2 AND ask_at = now() + interval '10 seconds' FROM mcp_jobs WHERE call_id = o);
    PERFORM fn_complete_outbound(o, 200, '{"id":"allgres-get","result":{"taskId":"n1","status":"working","statusMessage":"half way"}}');
    ok := ok AND (SELECT misses = 0 AND note = 'half way' FROM mcp_jobs WHERE call_id = o);
    PERFORM fn_complete_outbound(o, 200, jsonb_build_object('id', 'allgres-get', 'result', jsonb_build_object('taskId', 'n1', 'status', 'completed', 'result', done::jsonb))::text);
    IF NOT x.modern THEN
      ok := ok AND (SELECT ask = 'result' AND ask_at = now() FROM mcp_jobs WHERE call_id = o) AND (SELECT status FROM outbound_calls WHERE call_id = o) = 'in_flight';
      -- A late answer to the earlier question is not the result.
      PERFORM fn_complete_outbound(o, 200, '{"id":"allgres-get","result":{"taskId":"n1","status":"completed"}}');
      ok := ok AND (SELECT status FROM outbound_calls WHERE call_id = o) = 'in_flight';
      PERFORM fn_complete_outbound(o, 200, '{"id":"allgres-result","result":' || done || '}');
    END IF;
    ok := ok AND (SELECT status FROM outbound_calls WHERE call_id = o) = 'harvested' AND (SELECT ask_at IS NULL FROM mcp_jobs WHERE call_id = o)
      AND EXISTS (SELECT 1 FROM execution_logs WHERE task_id = t AND content->>'function' = 'zz27_read' AND content::text LIKE '%"cut"%');
    r := fn_complete_outbound(o, 200, '{"id":"allgres-result","result":' || done || '}');
    ok := ok AND r->'submit'->>'action' = 'stale' AND (SELECT count(*) = 1 FROM execution_logs WHERE task_id = t AND content->>'function' = 'zz27_read');
    v := v || jsonb_build_object('name', CASE WHEN x.modern THEN 'a_long_tool_brings_its_result_later_2026' ELSE 'a_long_tool_brings_its_result_later_2025' END, 'ok', COALESCE(ok, false));
  END LOOP;

  -- Every way a job ends without a result: a read is an error, a write goes to a person.
  ok := true;
  FOR x IN SELECT * FROM unnest(ARRAY[f_read, f_write]) f CROSS JOIN (VALUES
    ('{"id":"allgres-get","error":{"code":-32602,"message":"no"}}', false, 'no longer knows'),
    ('{"id":"allgres-get","result":{"status":"cancelled","statusMessage":"by its owner"}}', false, 'by its owner'),
    ('{"id":"allgres-get","result":{"status":"input_required"}}', true, 'asked for more input'),
    ('late', true, 'within 24 hours')) s(answer, cancels, why) LOOP
    t := (fn_create_session(a, 'selftest zz27')->>'task_id')::uuid;
    UPDATE tasks SET status = 'running' WHERE task_id = t;
    INSERT INTO outbound_calls (task_id, kind, function, url, method, request_body, status, connection_id, procedure_function_id)
    VALUES (t, 'mcp', 'mcp_call', 'http://192.0.2.11/mcp', 'POST', mcp_call_body('look', '{}'), 'in_flight', conn, x.f) RETURNING call_id INTO o;
    PERFORM fn_complete_outbound(o, 200, new_start);
    IF x.answer = 'late' THEN
      UPDATE mcp_jobs SET started_at = now() - interval '25 hours' WHERE call_id = o;
      PERFORM claim_mcp_jobs(9);
    ELSE
      PERFORM fn_complete_outbound(o, 200, x.answer);
    END IF;
    ok := ok AND (SELECT ask = 'cancel' AND ask_at IS NOT NULL FROM mcp_jobs WHERE call_id = o) = x.cancels
      AND CASE WHEN x.f = f_read THEN (SELECT status FROM tasks WHERE task_id = t) = 'running' AND EXISTS (SELECT 1 FROM execution_logs WHERE task_id = t AND content::text LIKE '%' || x.why || '%')
        ELSE (SELECT status FROM tasks WHERE task_id = t) = 'waiting_human' AND EXISTS (SELECT 1 FROM human_approvals WHERE task_id = t AND status = 'pending' AND payload->>'error' LIKE '%' || x.why || '%') END;
    IF NOT COALESCE(ok, false) THEN v_err := x::text; EXIT; END IF;
  END LOOP;
  -- A tool's own failure is known: nobody has to look.
  t := (fn_create_session(a, 'selftest zz27')->>'task_id')::uuid;
  UPDATE tasks SET status = 'running' WHERE task_id = t;
  INSERT INTO outbound_calls (task_id, kind, function, url, method, request_body, status, connection_id, procedure_function_id)
  VALUES (t, 'mcp', 'mcp_call', 'http://192.0.2.11/mcp', 'POST', mcp_call_body('cut', '{}'), 'in_flight', conn, f_write) RETURNING call_id INTO o;
  PERFORM fn_complete_outbound(o, 200, new_start);
  PERFORM fn_complete_outbound(o, 200, '{"id":"allgres-get","result":{"status":"failed","error":{"code":-32603,"message":"blade broke"}}}');
  ok := ok AND (SELECT status FROM tasks WHERE task_id = t) = 'running' AND EXISTS (SELECT 1 FROM execution_logs WHERE task_id = t AND content::text LIKE '%blade broke%');
  v := v || jsonb_build_object('name', 'a_long_tool_that_never_answers_ends_like_any_other', 'ok', COALESCE(ok, false), 'at', v_err);

  -- Its task is stopped: the server is told once, and the worker lets that through.
  t := (fn_create_session(a, 'selftest zz27')->>'task_id')::uuid;
  UPDATE tasks SET status = 'running' WHERE task_id = t;
  INSERT INTO outbound_calls (task_id, kind, function, url, method, request_body, status, connection_id, procedure_function_id)
  VALUES (t, 'mcp', 'mcp_call', 'http://192.0.2.11/mcp', 'POST', mcp_call_body('cut', '{}'), 'in_flight', conn, f_write) RETURNING call_id INTO o;
  PERFORM fn_complete_outbound(o, 200, old_start);
  -- Not asked for as a task and not said to be one: an ordinary answer.
  ok := NOT EXISTS (SELECT 1 FROM mcp_jobs WHERE call_id = o);
  UPDATE outbound_calls SET status = 'in_flight' WHERE call_id = o;
  UPDATE tasks SET status = 'running' WHERE task_id = t;
  PERFORM fn_complete_outbound(o, 200, new_start);
  PERFORM fn_cancel_session((SELECT session_id FROM tasks WHERE task_id = t));
  ok := ok AND fn_check_lost_outbound(ARRAY[o]) = ARRAY[o];
  UPDATE api_connections SET is_enabled = false WHERE connection_id = conn;
  ok := ok AND claim_mcp_jobs(20) = '[]';
  UPDATE api_connections SET is_enabled = true WHERE connection_id = conn;
  ok := ok AND EXISTS (SELECT 1 FROM jsonb_array_elements(claim_mcp_jobs(20)) c WHERE c->>'call_id' = o::text AND c->'body'->>'method' = 'tasks/cancel')
    AND fn_check_lost_outbound(ARRAY[o]) = '{}';
  PERFORM fn_complete_outbound(o, 200, '{"id":"allgres-cancel","result":{}}');
  ok := ok AND (SELECT ask_at IS NULL FROM mcp_jobs WHERE call_id = o) AND (SELECT status FROM tasks WHERE task_id = t) = 'cancelled';
  v := v || jsonb_build_object('name', 'stopping_a_task_tells_the_server_to_stop', 'ok', COALESCE(ok, false));

  -- One place left: whoever waits longer gets it, a question or a new call.
  UPDATE mcp_jobs SET ask = 'get', ask_at = now() - interval '20 years' WHERE call_id = o;
  UPDATE outbound_calls SET status = 'in_flight' WHERE call_id = o;
  t := (fn_create_session(a, 'selftest zz27')->>'task_id')::uuid;
  UPDATE tasks SET status = 'running' WHERE task_id IN (t, (SELECT task_id FROM outbound_calls WHERE call_id = o));
  INSERT INTO outbound_calls (task_id, kind, function, url, method, request_body, status, connection_id, procedure_function_id, created_at)
  VALUES (t, 'mcp', 'mcp_call', 'http://192.0.2.11/mcp', 'POST', mcp_call_body('look', '{}'), 'queued', conn, f_read, now() - interval '30 years');
  PERFORM fn_claim_outbound(0, NULL, 1);
  ok := (SELECT ask_at < now() FROM mcp_jobs WHERE call_id = o);
  UPDATE outbound_calls SET status = 'queued', created_at = now() - interval '10 years' WHERE task_id = t;
  r := fn_claim_outbound(0, NULL, 1);
  ok := ok AND r->>'count' = '1' AND r->'calls'->0->>'call_id' = o::text AND fn_claim_outbound(0, NULL, 0)->>'count' = '0';
  v := v || jsonb_build_object('name', 'the_last_place_goes_to_whoever_waits_longer', 'ok', COALESCE(ok, false));

  -- A call is given the time its connection allows, and the watchdog waits that long.
  PERFORM fn_set_connection(conn, p_timeout_seconds => 600);
  PERFORM fn_grant_permission(a, 'function', 'zz27_read');
  PERFORM fn_grant_permission(a, 'http_host', '192.0.2.11');
  UPDATE tasks SET status = 'running' WHERE task_id = t;
  UPDATE outbound_calls SET status = 'queued', created_at = now() - interval '40 years' WHERE task_id = t;
  UPDATE mcp_jobs SET ask_at = NULL;
  r := fn_claim_outbound(0, NULL, 1);
  ok := r->'calls'->0->>'timeout_seconds' = '600';
  UPDATE outbound_calls SET updated_at = now() - interval '640 seconds' WHERE task_id = t;
  PERFORM fn_watchdog(90);
  ok := ok AND (SELECT status FROM outbound_calls WHERE task_id = t) = 'in_flight';
  UPDATE outbound_calls SET updated_at = now() - interval '650 seconds' WHERE task_id = t;
  PERFORM fn_watchdog(90);
  ok := ok AND (SELECT status FROM outbound_calls WHERE task_id = t) = 'lost';
  BEGIN
    PERFORM fn_set_connection(conn, p_timeout_seconds => 4);
    ok := false;
  EXCEPTION WHEN raise_exception THEN ok := ok AND SQLERRM LIKE '%5 to 3600%';
  END;
  ok := ok AND (SELECT timeout_seconds FROM api_connections WHERE connection_id = conn) = 600;
  v := v || jsonb_build_object('name', 'a_call_gets_the_time_its_connection_allows', 'ok', COALESCE(ok, false));

  -- Calls at once: 4 each until set, 1 to 64, both kept on a refusal.
  DELETE FROM calls_at_once;
  ok := fn_calls_at_once() = '{"models": 4, "tools": 4}';
  PERFORM fn_set_calls_at_once(1, 64);
  ok := ok AND fn_calls_at_once() = '{"models": 1, "tools": 64}';
  FOR r IN SELECT * FROM jsonb_array_elements('[[0, 4], [4, 65], [null, 4]]') LOOP
    BEGIN
      PERFORM fn_set_calls_at_once((r->>0)::int, (r->>1)::int);
      ok := false;
    EXCEPTION WHEN raise_exception THEN ok := ok AND SQLERRM LIKE '%from 1 to 64%';
    END;
  END LOOP;
  ok := ok AND fn_calls_at_once() = '{"models": 1, "tools": 64}';
  v := v || jsonb_build_object('name', 'calls_at_once_are_set_from_1_to_64', 'ok', COALESCE(ok, false));
  RETURN v;
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_err = PG_EXCEPTION_CONTEXT;
  RETURN v || jsonb_build_object('name', 'mcp_tasks_cases_ran', 'ok', false, 'error', SQLERRM, 'at', left(v_err, 600));
END;
$fn$;
