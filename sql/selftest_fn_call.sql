-- fn_selftest's cases for sql/procedure_fn_call.sql. (See sql/selftest_adjust.sql
-- for why it is a file of its own.) What needs the worker is in
-- tests/procedure_fn_call_e2e.sql and tests/procedure_drafts_outside_e2e.sql.
CREATE OR REPLACE FUNCTION allgres_private.fn_call_selftest_cases()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, allgres_public, pg_temp AS $fn$
DECLARE
  v jsonb := '[]'::jsonb; ok boolean; a uuid; p uuid; conn uuid; f_get uuid; f_read uuid; f_write uuid; f_code uuid; t uuid; call uuid; o uuid; o2 uuid; v_err text;
  fine text := '{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"level\":3}"}]}}';
BEGIN
  a := (fn_create_agent('zz26_agent', 'x')->>'agent_id')::uuid;
  INSERT INTO api_connections (name, kind, base_url, auth_kind, allow_private_network) VALUES ('zz26_mcp', 'mcp', 'http://192.0.2.10/mcp', 'none', true) RETURNING connection_id INTO conn;
  f_get := (fn_create_function('zz26_get', 'x', 'http_get', '{"url":"https://example.com/x"}')->>'function_id')::uuid;
  f_read := (fn_create_function('zz26_read', 'x', 'mcp_call', '{"tool":"look"}', NULL, '{}', NULL, conn)->>'function_id')::uuid;
  f_write := (fn_create_function('zz26_write', 'x', 'mcp_call', '{"tool":"move"}', NULL, '{}', NULL, conn)->>'function_id')::uuid;
  f_code := (fn_create_function('zz26_code', 'x', 'plpgsql', '{}', 'BEGIN RETURN p_args; END')->>'function_id')::uuid;
  INSERT INTO mcp_tools (connection_id, tool_name, input_schema, fingerprint, risk, approval, status, registered_function_id)
  VALUES (conn, 'look', '{}', 'x', 'read', 'none', 'registered', f_read), (conn, 'move', '{}', 'x', 'write', 'required', 'registered', f_write);
  p := (fn_create_procedure('zz26_proc', 'x', 'BEGIN p_result := allgres_private.fn_call(''zz26_read'', p_args); END')->>'procedure_id')::uuid;
  UPDATE procedures SET build_status = 'built' WHERE procedure_id = p;
  PERFORM fn_bind_procedure_function(p, f) FROM unnest(ARRAY[f_get, f_write, f_code]) f;
  PERFORM fn_grant_permission(a, 'procedure', 'zz26_proc');
  t := (fn_create_session(a, 'zz26')->>'task_id')::uuid;
  UPDATE tasks SET status = 'running' WHERE task_id = t;
  INSERT INTO procedure_calls (task_id, procedure_id, agent_id, args, status) VALUES (t, p, a, '{}', 'in_flight') RETURNING call_id INTO call;

  ok := function_writes(f_write) AND NOT function_writes(f_read) AND NOT function_writes(f_get) AND function_writes(NULL)
    AND (fn_call_target(call, 'zz26_read', '{}', NULL)).issue LIKE 'no function "zz26_read" is bound%'
    AND (fn_call_target(call, 'zz26_code', '{}', NULL)).issue LIKE '%call it directly%'
    AND (fn_call_target(call, 'zz26_get', '{"a":1}', NULL)).issue LIKE '%takes no arguments'
    AND (fn_call_target(call, 'zz26_write', '[]', NULL)).issue LIKE '%must be a JSON object'
    AND (fn_call_target(call, 'ZZ26_write', '{}', NULL)).issue IS NULL;
  UPDATE functions SET is_active = false WHERE function_id = f_write;
  ok := ok AND (fn_call_target(call, 'zz26_write', '{}', NULL)).issue LIKE '%switched off';
  UPDATE functions SET is_active = true WHERE function_id = f_write;
  DELETE FROM local_execution_context WHERE backend_pid = pg_backend_pid(); -- rolled back with everything here
  BEGIN PERFORM fn_call('zz26_get'); ok := false; EXCEPTION WHEN raise_exception THEN ok := ok AND SQLERRM LIKE 'fn_call works only inside%'; END;
  -- A request the body made up is held to the same rules.
  PERFORM fn_suspend_procedure_call(call, '{"function":"zz26_read","args":{}}');
  ok := ok AND (SELECT status FROM procedure_calls WHERE call_id = call) = 'harvested' AND NOT EXISTS (SELECT 1 FROM outbound_calls WHERE task_id = t)
    AND EXISTS (SELECT 1 FROM execution_logs WHERE task_id = t AND content->>'message' LIKE '%"zz26_read" is bound%');
  v := v || jsonb_build_array(jsonb_build_object('name', 'fn_call_reaches_only_outside_functions_bound_to_the_procedure', 'ok', COALESCE(ok, false)));

  -- A read: three tries, then the body is told. The second read gets its value.
  PERFORM fn_bind_procedure_function(p, f_read);
  UPDATE procedure_calls SET status = 'in_flight' WHERE call_id = call;
  PERFORM fn_suspend_procedure_call(call, '{"function":"zz26_read","args":{"n":1}}');
  FOR i IN 1..5 LOOP
    UPDATE outbound_calls SET status = 'in_flight' WHERE task_id = t AND status = 'queued' RETURNING call_id INTO o;
    EXIT WHEN NOT FOUND;
    PERFORM fn_complete_outbound(o, 503, 'busy');
  END LOOP;
  ok := (SELECT count(*) = 3 AND bool_and(status = 'harvested') FROM outbound_calls WHERE task_id = t) AND (SELECT status = 'failed' AND attempts = 3 AND error LIKE 'http 503%' FROM procedure_waits WHERE call_id = call)
    AND (SELECT status FROM procedure_calls WHERE call_id = call) = 'queued' AND (SELECT status FROM tasks WHERE task_id = t) = 'running';
  UPDATE procedure_calls SET status = 'in_flight' WHERE call_id = call;
  PERFORM fn_suspend_procedure_call(call, '{"function":"zz26_read","args":{"n":2}}');
  UPDATE outbound_calls SET status = 'in_flight' WHERE task_id = t AND status = 'queued' RETURNING call_id INTO o;
  PERFORM lose_fn_call(o, 'gone');
  UPDATE outbound_calls SET status = 'in_flight' WHERE task_id = t AND status = 'queued' AND call_id <> o RETURNING call_id INTO o2;
  ok := ok AND o2 IS NOT NULL;
  PERFORM fn_complete_outbound(o2, 200, fine);
  ok := ok AND (SELECT status = 'answered' AND answer = '{"level":3}' FROM procedure_waits WHERE call_id = call AND input = '{"n":2}')
    AND fn_call_outcome(false, 200, 'hi') = '{"value":{"status":200,"body":"hi"}}'
    AND fn_call_outcome(true, 200, '{"result":{"structuredContent":{"a":1},"content":[]}}') = '{"value":{"a":1}}';
  -- What the body sees when it comes back to these two.
  INSERT INTO local_execution_context VALUES (pg_backend_pid(), pg_current_xact_id(), 'procedure_calls', call, t, a);
  ok := ok AND fn_call('zz26_read', '{"n":2}') = '{"level":3}';
  BEGIN PERFORM fn_call('zz26_read', '{"n":1}'); ok := false; EXCEPTION WHEN raise_exception THEN ok := ok AND SQLERRM LIKE '%failed: http 503%'; END;
  BEGIN PERFORM fn_call('zz26_read', '{"n":2}', 'plant'); ok := false; EXCEPTION WHEN raise_exception THEN ok := ok AND SQLERRM LIKE '%environment "plant"%'; END;
  BEGIN PERFORM fn_call('zz26_read', '{"n":3}'); ok := false; EXCEPTION WHEN assert_failure THEN ok := ok AND SQLERRM = 'allgres: procedure is waiting for an answer'; END;
  DELETE FROM local_execution_context WHERE backend_pid = pg_backend_pid();
  v := v || jsonb_build_array(jsonb_build_object('name', 'an_outside_read_is_made_again_and_its_failure_told_to_the_body', 'ok', COALESCE(ok, false)));

  -- A write that was refused is a failure the body can handle, and is not sent again.
  UPDATE procedure_calls SET status = 'in_flight' WHERE call_id = call;
  PERFORM fn_suspend_procedure_call(call, '{"function":"zz26_write","args":{"n":1}}');
  UPDATE outbound_calls SET status = 'in_flight' WHERE task_id = t AND status = 'queued' RETURNING call_id INTO o;
  PERFORM fn_complete_outbound(o, 200, '{"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text","text":"jammed"}]}}');
  ok := (SELECT status = 'failed' AND error LIKE '%jammed%' FROM procedure_waits WHERE call_id = call AND writes)
    AND NOT EXISTS (SELECT 1 FROM outbound_calls WHERE task_id = t AND status = 'queued');
  -- Another input under the same name: marked, put to a person, and kept while they think.
  UPDATE procedure_calls SET status = 'in_flight' WHERE call_id = call;
  PERFORM fn_suspend_procedure_call(call, '{"function":"zz26_write","args":{"n":2}}');
  SELECT call_id INTO o FROM outbound_calls WHERE task_id = t AND status = 'queued';
  ok := ok AND NOT guard_queued_call('outbound_calls', o);
  ok := ok AND (SELECT status FROM tasks WHERE task_id = t) = 'waiting_human'
    AND (SELECT payload->>'reason' LIKE '%already sent once in this run%' FROM human_approvals WHERE task_id = t AND status = 'pending');
  UPDATE procedure_calls SET updated_at = now() - interval '1 day' WHERE call_id = call;
  PERFORM sweep_infer(90);
  ok := ok AND (SELECT status FROM procedure_calls WHERE call_id = call) = 'waiting' AND (SELECT count(*) = 1 FROM outbound_calls WHERE procedure_wait_id IN (SELECT wait_id FROM procedure_waits WHERE changed));
  PERFORM fn_decide_approval((SELECT approval_id FROM human_approvals WHERE task_id = t AND status = 'pending'), true);
  ok := ok AND guard_queued_call('outbound_calls', o);
  UPDATE outbound_calls SET status = 'in_flight' WHERE call_id = o;
  PERFORM fn_complete_outbound(o, 200, fine);
  -- A third under another name is a call of its own.
  UPDATE procedure_calls SET status = 'in_flight' WHERE call_id = call;
  PERFORM fn_suspend_procedure_call(call, '{"function":"zz26_write","args":{"n":3},"name":"other"}');
  SELECT call_id INTO o FROM outbound_calls WHERE task_id = t AND status = 'queued';
  ok := ok AND guard_queued_call('outbound_calls', o) AND (SELECT request_headers->>'idempotency-key' = procedure_wait_id::text FROM outbound_calls WHERE call_id = o);
  v := v || jsonb_build_array(jsonb_build_object('name', 'an_outside_write_that_changed_waits_for_a_person', 'ok', COALESCE(ok, false)));

  -- The agent that ran the procedure is told what went out before it broke.
  UPDATE outbound_calls SET status = 'in_flight' WHERE call_id = o;
  PERFORM fn_complete_outbound(o, 200, fine);
  UPDATE procedure_calls SET status = 'in_flight' WHERE call_id = call;
  PERFORM fn_complete_procedure_call(call, false, NULL, 'division by zero');
  SELECT content->>'message' INTO v_err FROM execution_logs WHERE task_id = t AND content->>'message' LIKE '%division by zero%';
  ok := v_err LIKE '%Do not make them again: [{"call": "zz26_write", "result": {"level": 3}, "arguments": {"n": 2}}, {"call": "zz26_write #other"%' AND v_err NOT LIKE '%jammed%';
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_broken_run_tells_the_agent_what_it_already_sent', 'ok', COALESCE(ok, false)));

  -- An answer that cannot be read: sent or not? A person looks, and the run is over.
  INSERT INTO procedure_calls (task_id, procedure_id, agent_id, args, status) VALUES (t, p, a, '{}', 'in_flight') RETURNING call_id INTO call;
  UPDATE tasks SET status = 'running' WHERE task_id = t;
  PERFORM fn_suspend_procedure_call(call, '{"function":"zz26_write","args":{"n":4}}');
  UPDATE outbound_calls SET status = 'in_flight' WHERE task_id = t AND status = 'queued' RETURNING call_id INTO o;
  PERFORM fn_complete_outbound(o, 200, '<html>');
  ok := (SELECT status FROM tasks WHERE task_id = t) = 'waiting_human' AND (SELECT status FROM procedure_calls WHERE call_id = call) = 'harvested'
    AND (SELECT count(*) = 1 FROM human_approvals WHERE task_id = t AND status = 'pending' AND payload->>'ambiguous_outbound_call_id' = o::text)
    AND NOT EXISTS (SELECT 1 FROM outbound_calls WHERE task_id = t AND status = 'queued') AND outside_done(call)->0->>'error' LIKE 'it is not known%';
  v := v || jsonb_build_array(jsonb_build_object('name', 'an_outside_write_of_unknown_outcome_waits_for_a_person', 'ok', COALESCE(ok, false)));

  ok := draft_body_issue(a, 'BEGIN PERFORM allgres_private.fn_call(''zz26_write'', p_args); END', '[]') IS NULL
    AND draft_body_issue(a, 'BEGIN PERFORM allgres_private.fn_call(''zz26_code'', p_args); END', '[]') LIKE '%"zz26_code" is not one'
    AND draft_body_issue(a, 'BEGIN PERFORM allgres_private.fn_call(''zz26_nothing''); END', '[]') LIKE '%is not one';
  DELETE FROM permissions WHERE agent_id = a;
  ok := ok AND draft_body_issue(a, 'BEGIN PERFORM allgres_private.fn_call(''zz26_write'', p_args); END', '[]') LIKE '%is not one';
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_draft_may_call_only_what_its_agent_may', 'ok', COALESCE(ok, false)));
  RETURN v;
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_err = PG_EXCEPTION_CONTEXT;
  RETURN v || jsonb_build_array(jsonb_build_object('name', 'fn_call_cases_ran', 'ok', false, 'error', SQLERRM, 'at', left(v_err, 600)));
END;
$fn$;
