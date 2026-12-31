-- fn_selftest's cases for sql/work_trials.sql. (See sql/selftest_adjust.sql for
-- why it is a file of its own.)

-- One turn of a task: the model it would be asked now says p_say. Returns that
-- model, or NULL when the task takes no turn. p_status: the HTTP status.
CREATE FUNCTION allgres_private.work_trials_selftest_turn(p_task uuid, p_say text, p_status int DEFAULT 200)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, allgres_public, pg_temp AS $fn$
DECLARE s jsonb := fn_next_step(p_task); c uuid; v_model text := s->'llm_config'->>'model';
BEGIN
  IF s->>'action' <> 'call_llm' THEN RETURN NULL; END IF;
  INSERT INTO outbound_calls (task_id, kind, url, request_body, status, provider_id, created_at)
  SELECT p_task, 'llm', 'http://192.0.2.10:1234/v1/chat', jsonb_build_object('model', v_model), 'in_flight', provider_id, clock_timestamp()
  FROM llm_providers WHERE name = s->'llm_config'->>'provider' RETURNING call_id INTO c;
  PERFORM fn_complete_outbound(c, p_status, CASE WHEN p_status = 200 THEN jsonb_build_object('choices', jsonb_build_array(jsonb_build_object('message', jsonb_build_object('content', p_say))),
    'usage', '{"prompt_tokens":1000,"completion_tokens":1000}'::jsonb)::text ELSE 'busy' END);
  RETURN v_model;
END;
$fn$;

CREATE FUNCTION allgres_private.work_trials_selftest_cases()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, allgres_public, pg_temp AS $fn$
DECLARE
  v jsonb := '[]'::jsonb; ok boolean; r jsonb; a uuid; b uuid; k uuid; prov uuid; t uuid; c uuid; tr uuid; tr2 uuid; f uuid; x record; i int; n int; v_err text; m text; u uuid; before jsonb;
  models jsonb := '[{"provider":"zz25_p","model":"mid"},{"provider":"zz25_p","model":"tiny"}]';
  yes text := '{"action":"final_answer","answer":"yes"}'; no text := '{"action":"final_answer","answer":"no"}';
BEGIN
  UPDATE work_trials SET status = 'stopped' WHERE status = 'running'; -- rolled back with everything here
  INSERT INTO llm_providers (name, kind, base_url, allow_private_network) VALUES ('zz25_p', 'openai_compat', 'http://192.0.2.10:1234/v1', true) RETURNING provider_id INTO prov;
  INSERT INTO llm_models (provider_id, model) VALUES (prov, 'big'), (prov, 'tiny'), (prov, 'mid'), (prov, 'free') ON CONFLICT DO NOTHING;
  INSERT INTO llm_model_prices VALUES (prov, 'tiny', 0.001, 0.001), (prov, 'mid', 0.002, 0.002);
  a := (fn_create_agent('zz25_agent', 'x')->>'agent_id')::uuid;
  b := (fn_create_agent('zz25_other', 'x')->>'agent_id')::uuid;
  PERFORM fn_set_policy(a, NULL, NULL, NULL, '{"provider":"zz25_p","model":"big"}'::jsonb);
  UPDATE policies SET max_retries = 1 WHERE agent_id = a;
  PERFORM fn_grant_permission(a, 'agent', 'zz25_other');
  k := (fn_work_save(NULL, 'zz25 work', '', NULL, a)->>'kind_id')::uuid;

  -- What keeps it from starting, one after the other.
  ok := work_trial_issue(k) LIKE 'at least 5%';
  FOR i IN 1..5 LOOP
    t := (fn_create_session(a, 'zz25 delegates ' || i)->>'task_id')::uuid;
    PERFORM work_trials_selftest_turn(t, '{"action":"remember","content":"zz25"}');
    PERFORM work_trials_selftest_turn(t, yes);
  END LOOP;
  ok := ok AND work_trial_issue(k) LIKE 'every run writes%';
  t := (fn_create_session(a, 'zz25 reads')->>'task_id')::uuid;
  PERFORM work_trials_selftest_turn(t, yes);
  ok := ok AND work_trial_issue(k) LIKE 'set a price%';
  INSERT INTO llm_model_prices VALUES (prov, 'big', 0.01, 0.01);
  ok := ok AND work_trial_issue(k) IS NULL;
  FOR x IN SELECT * FROM (VALUES ('[]'::jsonb, 5, 1::numeric, 'choose from 1'), (models, 4, 1, 'the number of runs'), (models, 5, 0, 'the budget'), (models, 5, 'NaN', 'the budget'),
      ('[{"provider":"zz25_p","model":"big"}]', 5, 1, 'none of these'), ('[{"provider":"zz25_p","model":"free"}]', 5, 1, 'the model free has no price'), ('[{"provider":"zz25_p","model":"nope"}]', 5, 1, 'unknown model')) z(models, cases, money, says) LOOP
    BEGIN PERFORM fn_work_trial_start(k, x.models, x.cases, x.money); ok := false; EXCEPTION WHEN raise_exception THEN ok := ok AND SQLERRM LIKE x.says || '%'; END;
  END LOOP;
  INSERT INTO agent_models (agent_id, provider_id, model) VALUES (a, prov, 'big');
  BEGIN PERFORM fn_work_trial_start(k, models, 5, 1); ok := false; EXCEPTION WHEN raise_exception THEN ok := ok AND SQLERRM LIKE '%not among the models%'; END;
  DELETE FROM agent_models WHERE agent_id = a;
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_trial_of_an_agents_work_says_why_it_cannot_start', 'ok', COALESCE(ok, false)));

  -- Nothing more than reading, whatever the agent may do.
  INSERT INTO api_connections (name, base_url) VALUES ('zz25_conn', 'http://192.0.2.10/mcp') RETURNING connection_id INTO c;
  INSERT INTO functions (name, description, handler, args_template, build_status, mcp_connection_id) VALUES
    ('zz25_get', '', 'http_get', '{"url":"http://192.0.2.10"}', 'built', NULL), ('zz25_mcp', '', 'mcp_call', '{"tool":"x"}', 'built', c), ('zz25_mcp_read', '', 'mcp_call', '{"tool":"y"}', 'built', c), ('zz25_mcp_ask', '', 'mcp_call', '{"tool":"z"}', 'built', c);
  UPDATE functions SET requires_approval = name = 'zz25_mcp_ask' WHERE name LIKE 'zz25_mcp%';
  INSERT INTO mcp_tools (connection_id, tool_name, fingerprint, status, approval, risk, registered_function_id)
  SELECT c, name, 'x', 'registered', 'required', CASE name WHEN 'zz25_mcp' THEN 'write' ELSE 'read' END, function_id FROM functions WHERE name LIKE 'zz25_mcp%';
  SELECT string_agg(z.act || COALESCE(' ' || z.target, ''), ', ' ORDER BY z.at) INTO v_err FROM (VALUES
    (1, 'final_answer', NULL, NULL::jsonb), (2, 'execute_sql', NULL, NULL), (3, 'recall', NULL, NULL), (4, 'call_function', 'zz25_get', NULL), (5, 'call_function', 'http_request', '{"method":"get"}'), (6, 'call_function', 'http_request', '{}'),
    (7, 'call_function', 'zz25_mcp_read', NULL), (21, 'call_function', 'zz25_mcp_ask', NULL), (8, 'call_function', 'zz25_mcp', NULL), (9, 'call_function', 'http_request', '{"method":"delete"}'), (10, 'delegate', 'x', NULL), (11, 'remember', NULL, NULL), (12, 'await_human', NULL, NULL),
    (13, 'await_children', NULL, NULL), (14, 'propose_change', NULL, NULL), (15, 'create_agent', NULL, NULL), (16, 'create_function', NULL, NULL), (17, 'update_function', NULL, NULL), (18, 'create_procedure', NULL, NULL), (19, 'draft_procedure', NULL, NULL), (20, 'propose_fix', NULL, NULL))
    z(at, act, target, args) WHERE trial_refuses(z.act, z.target, z.args) IS NULL;
  ok := v_err = 'final_answer, execute_sql, recall, call_function zz25_get, call_function http_request, call_function http_request, call_function zz25_mcp_read';
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_trial_may_only_read', 'ok', COALESCE(ok, false), 'let_through', v_err));

  -- No other model before the start. Then: work, and the cheapest does it again.
  PERFORM advance_work_trials();
  ok := NOT EXISTS (SELECT 1 FROM task_models WHERE kind_id = k);
  before := jsonb_build_object('results', (SELECT count(*) FROM work_results WHERE kind_id = k), 'rate', agent_recent_success_rate(a, 20));
  tr := (fn_work_trial_start(k, models, 5, 1)->>'trial_id')::uuid;
  BEGIN PERFORM fn_work_trial_start(k, models, 5, 1); ok := false; EXCEPTION WHEN raise_exception THEN ok := ok AND SQLERRM LIKE '%is running'; END;
  PERFORM advance_work_trials();
  ok := ok AND NOT EXISTS (SELECT 1 FROM work_trial_runs WHERE trial_id = tr);
  t := (fn_create_session(a, 'zz25 first')->>'task_id')::uuid;
  ok := ok AND work_trials_selftest_turn(t, yes) = 'big';
  PERFORM advance_work_trials();
  SELECT trial_task_id INTO c FROM work_trial_runs WHERE trial_id = tr AND status = 'running';
  ok := ok AND (SELECT l.input = o.input AND l.policy_generation IS NULL AND s.goal = 'Trying tiny: zz25 work' FROM tasks l JOIN sessions s USING (session_id), tasks o WHERE l.task_id = c AND o.task_id = t);
  -- One at a time, and it takes no place of the agent's.
  UPDATE policies SET max_concurrent_tasks = 1 WHERE agent_id = a;
  PERFORM advance_work_trials();
  ok := ok AND (SELECT count(*) = 1 FROM work_trial_runs WHERE trial_id = tr);
  -- It asks to write: its turn ends there, it is no failure, and the next model does the same work.
  n := (SELECT count(*) FROM agent_memories WHERE agent_id = a);
  m := work_trials_selftest_turn(c, '{"action":"delegate","agent_name":"zz25_other","input":{"goal":"x"}}');
  ok := ok AND m = 'tiny' AND (SELECT status = 'cancelled' AND error LIKE 'trial: "delegate"%' FROM tasks WHERE task_id = c) AND NOT EXISTS (SELECT 1 FROM tasks WHERE parent_task_id = c)
    AND (SELECT status = 'fail' AND cost_usd = 0.002 FROM work_trial_runs WHERE trial_task_id = c);
  PERFORM advance_work_trials();
  ok := ok AND (SELECT string_agg(model || ' ' || status, ', ' ORDER BY position) = 'tiny failed, mid running' FROM work_trial_models WHERE trial_id = tr);
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_candidate_that_wants_to_write_is_out', 'ok', COALESCE(ok, false)));

  -- The last check before anything runs says the same, should the first be passed by.
  ok := true;
  FOR x IN SELECT * FROM (VALUES (1, 'trial: "http_request" sends POST%'), (2, 'trial: it needs a person''s approval%'), (3, 'trial: the procedure "zz25_proc" may write%')) z(i, says) LOOP
    t := (fn_create_session(a, 'zz25 guard ' || x.i)->>'task_id')::uuid;
    INSERT INTO task_models (task_id, kind_id, trial, model) VALUES (t, k, true, '{"provider":"zz25_p","model":"mid"}');
    UPDATE tasks SET status = 'running' WHERE task_id = t;
    IF x.i = 1 THEN
      PERFORM fn_grant_permission(a, 'http_host', '192.0.2.10'); PERFORM fn_grant_permission(a, 'function', 'http_request');
      INSERT INTO outbound_calls (task_id, kind, function, method, url, status) VALUES (t, 'function', 'http_request', 'POST', 'http://192.0.2.10/x', 'queued');
      ok := ok AND NOT fn_claim_outbound(16)::text LIKE '%' || t || '%';
    ELSIF x.i = 2 THEN
      INSERT INTO execution_rules (agent_id, action, resource, decision) VALUES (a, 'execute_sql', '*', 'approve');
      INSERT INTO sql_calls (task_id, agent_id, sql, status) VALUES (t, a, 'SELECT 1', 'queued');
      ok := ok AND NOT fn_claim_sql(16)::text LIKE '%' || t || '%';
      DELETE FROM execution_rules WHERE agent_id = a;
    ELSE
      c := (fn_create_procedure('zz25_proc', 'x', 'BEGIN p_result := ''{}''; END')->>'procedure_id')::uuid;
      UPDATE procedures SET build_status = 'built' WHERE procedure_id = c;
      PERFORM fn_grant_permission(a, 'procedure', 'zz25_proc');
      INSERT INTO procedure_calls (task_id, procedure_id, agent_id, args) VALUES (t, c, a, '{}');
      ok := ok AND NOT fn_claim_procedure_calls(16)::text LIKE '%' || t || '%';
      PERFORM fn_revoke_permission(a, 'procedure', 'zz25_proc');
    END IF;
    ok := ok AND (SELECT status = 'cancelled' AND error LIKE x.says FROM tasks WHERE task_id = t) AND NOT EXISTS (SELECT 1 FROM human_approvals WHERE task_id = t);
  END LOOP;
  PERFORM fn_revoke_permission(a, 'http_host', '192.0.2.10'); PERFORM fn_revoke_permission(a, 'function', 'http_request');
  -- Functions in the database are run read-only for a trial, and only for it.
  f := (fn_create_function('zz25_fn', 'x', 'plpgsql', '{}'::jsonb, 'BEGIN RETURN ''{"pass":true}''; END;')->>'function_id')::uuid;
  UPDATE functions SET build_status = 'built' WHERE function_id = f;
  PERFORM fn_grant_permission(a, 'function', 'zz25_fn');
  FOR i IN 0..1 LOOP
    t := (fn_create_session(a, 'zz25 fn ' || i)->>'task_id')::uuid;
    UPDATE tasks SET status = 'running' WHERE task_id = t;
    IF i = 1 THEN INSERT INTO task_models (task_id, kind_id, trial, model) VALUES (t, k, true, '{"provider":"zz25_p","model":"mid"}'); END IF;
    INSERT INTO function_calls (task_id, function_id, agent_id, args) VALUES (t, f, a, '{}') RETURNING call_id INTO c;
    r := fn_claim_function_calls(16);
    ok := ok AND (SELECT e->>'read_only' = (i = 1)::text FROM jsonb_array_elements(r->'calls') e WHERE e->>'call_id' = c::text);
    PERFORM fn_complete_function_call(c, false, NULL, 'tried to write: cannot execute INSERT');
    ok := ok AND (SELECT status FROM tasks WHERE task_id = t) = CASE i WHEN 0 THEN 'running' ELSE 'cancelled' END;
    UPDATE tasks SET status = 'cancelled' WHERE task_id = t;
  END LOOP;
  PERFORM fn_revoke_permission(a, 'function', 'zz25_fn');
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_trials_writes_are_refused_again_right_before_they_run', 'ok', COALESCE(ok, false)));

  -- mid: the same words are right, other words are for a person. (The permissions are as they were at the start.)
  ok := (SELECT status = 'running' FROM work_trials WHERE trial_id = tr);
  FOR i IN 1..5 LOOP
    t := (fn_create_session(a, 'zz25 mid ' || i)->>'task_id')::uuid;
    PERFORM work_trials_selftest_turn(t, yes);
    PERFORM advance_work_trials();
    SELECT trial_task_id INTO c FROM work_trial_runs WHERE trial_id = tr AND status = 'running';
    m := work_trials_selftest_turn(c, CASE i WHEN 2 THEN '{"action":"final_answer","answer":" yes\n"}' WHEN 3 THEN '{"action":"final_answer","answer":"certainly"}' ELSE yes END);
    ok := ok AND m = 'mid' AND (SELECT kind_id IS NULL FROM (SELECT work_kind_of(z) AS kind_id FROM tasks z WHERE task_id = c) y);
    PERFORM advance_work_trials();
  END LOOP;
  ok := ok AND (SELECT count(*) FILTER (WHERE status = 'pass') = 4 AND count(*) FILTER (WHERE status = 'open') = 1 FROM work_trial_runs WHERE trial_id = tr AND position = 2)
    AND (SELECT assigned IS NULL FROM work_kinds WHERE kind_id = k) AND work_news() @> jsonb_build_array(jsonb_build_object('kind_id', k, 'what', 'judge', 'count', 1));
  SELECT user_id INTO u FROM users LIMIT 1;
  PERFORM fn_work_trial_judge((SELECT run_id FROM work_trial_runs WHERE trial_id = tr AND status = 'open'), true, u);
  PERFORM advance_work_trials();
  ok := ok AND (SELECT assigned = '{"provider":"zz25_p","model":"mid"}' FROM work_kinds WHERE kind_id = k) AND (SELECT status = 'assigned' FROM work_trials WHERE trial_id = tr)
    AND work_trial_spent(tr) = 0.002 + 5 * 0.004 AND work_news() @> jsonb_build_array(jsonb_build_object('kind_id', k, 'what', 'trial_assigned', 'model', 'mid'))
    -- Six more results, all the agent's own.
    AND (SELECT count(*) = (before->>'results')::int + 6 AND bool_and(finished_ok) FROM work_results WHERE kind_id = k)
    AND (before->>'rate')::numeric = 1 AND agent_recent_success_rate(a, 20) = 1
    AND NOT EXISTS (SELECT 1 FROM tasks WHERE agent_id = a AND status = 'failed');
  PERFORM fn_work_get(k);
  ok := ok AND NOT work_news() @> jsonb_build_array(jsonb_build_object('kind_id', k));
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_cheaper_model_right_every_time_gets_the_agents_work', 'ok', COALESCE(ok, false)));

  -- Who wins: agent < assigned < what a person picked for the task.
  t := (fn_create_session(a, 'zz25 rank')->>'task_id')::uuid;
  ok := fn_next_step(t)->'llm_config'->>'model' = 'mid';
  UPDATE tasks SET status = 'cancelled' WHERE task_id = t;
  t := (fn_create_session(a, 'zz25 rank 2')->>'task_id')::uuid;
  UPDATE tasks SET llm_override = '{"provider":"zz25_p","model":"tiny"}' WHERE task_id = t;
  ok := ok AND fn_next_step(t)->'llm_config'->>'model' = 'tiny' AND NOT EXISTS (SELECT 1 FROM task_models WHERE task_id = t);
  UPDATE tasks SET status = 'cancelled' WHERE task_id = t;
  -- A task that had begun keeps its model.
  t := (fn_create_session(a, 'zz25 begun')->>'task_id')::uuid;
  UPDATE tasks SET started_at = now() WHERE task_id = t;
  ok := ok AND fn_next_step(t)->'llm_config'->>'model' = 'big';
  UPDATE tasks SET status = 'cancelled' WHERE task_id = t;
  -- Changed instructions: the agent's own model, until they are changed back.
  UPDATE policies SET system_prompt = system_prompt || ' new' WHERE agent_id = a;
  t := (fn_create_session(a, 'zz25 changed')->>'task_id')::uuid;
  ok := ok AND fn_next_step(t)->'llm_config'->>'model' = 'big' AND work_models_json(k)->'changed' = '["instructions"]' AND work_news() @> jsonb_build_array(jsonb_build_object('kind_id', k, 'what', 'changed'));
  UPDATE tasks SET status = 'cancelled' WHERE task_id = t;
  UPDATE policies SET system_prompt = left(system_prompt, -4) WHERE agent_id = a;
  ok := ok AND work_models_json(k)->'changed' = '[]';
  v := v || jsonb_build_array(jsonb_build_object('name', 'an_assigned_model_gives_way_to_what_a_person_chose', 'ok', COALESCE(ok, false)));

  -- Out of reach: the agent's own model finishes, and it is no mark against it.
  t := (fn_create_session(a, 'zz25 down')->>'task_id')::uuid;
  m := work_trials_selftest_turn(t, '', 503) || work_trials_selftest_turn(t, '', 503) || work_trials_selftest_turn(t, yes);
  ok := m = 'midmidbig' AND (SELECT status = 'completed' FROM tasks WHERE task_id = t) AND (SELECT assigned_ok IS NULL AND finished_ok FROM work_results WHERE task_id = t);
  -- The clock stands still in here: set the order.
  UPDATE work_results SET finished_at = now() - interval '1 hour' WHERE kind_id = k;
  -- Nothing checks this work: the tenth answer is for a person.
  FOR i IN 1..11 LOOP
    t := (fn_create_session(a, 'zz25 ask ' || i)->>'task_id')::uuid;
    PERFORM work_trials_selftest_turn(t, yes);
    UPDATE work_results SET finished_at = clock_timestamp() WHERE task_id = t;
  END LOOP;
  ok := ok AND (SELECT count(*) = 1 FROM work_results WHERE kind_id = k AND ask_person) AND (SELECT count(*) = 11 AND bool_and(assigned_ok) FROM work_results WHERE kind_id = k AND assigned_ok IS NOT NULL)
    AND work_news() @> jsonb_build_array(jsonb_build_object('kind_id', k, 'what', 'ask', 'count', 1)) AND (fn_work_get(k)->'results'->0->>'ask')::boolean;
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_model_out_of_reach_is_replaced_without_a_mark', 'ok', COALESCE(ok, false)));

  -- Three wrong by a person's word: off. Above it nothing was approved.
  i := 0;
  FOR x IN SELECT task_id FROM work_results WHERE kind_id = k AND assigned_ok ORDER BY ask_person DESC, finished_at DESC LIMIT 3 LOOP
    ok := (i = 0 OR ok) AND (SELECT assigned IS NOT NULL FROM work_kinds WHERE kind_id = k);
    PERFORM fn_work_judge(k, x.task_id, false, 'no', u);
    i := i + 1;
  END LOOP;
  ok := ok AND (SELECT assigned IS NULL AND slipped @> '{"model":"mid","wrong":3,"trying":false,"note":"no other approved model"}' FROM work_kinds WHERE kind_id = k)
    AND work_news() @> jsonb_build_array(jsonb_build_object('kind_id', k, 'what', 'slipped', 'model', 'mid')) AND NOT work_news() @> jsonb_build_array(jsonb_build_object('kind_id', k, 'what', 'ask'));
  DELETE FROM work_results WHERE kind_id = k AND person_correct IS false;

  -- With a check function: tiny is right five times, and assigned.
  PERFORM fn_work_save(k, 'zz25 work', '', NULL, a, NULL, f);
  tr := (fn_work_trial_start(k, models, 5, 1)->>'trial_id')::uuid;
  ok := ok AND NOT work_news() @> jsonb_build_array(jsonb_build_object('kind_id', k, 'what', 'slipped'));
  FOR i IN 1..5 LOOP
    t := (fn_create_session(a, 'zz25 checked ' || i)->>'task_id')::uuid;
    PERFORM work_trials_selftest_turn(t, yes);
    PERFORM advance_work_trials(); -- the agent's own answer is not judged yet
    ok := ok AND NOT EXISTS (SELECT 1 FROM work_trial_runs WHERE trial_id = tr AND status = 'running');
    r := fn_claim_work_checks(16)->'checks';
    PERFORM fn_complete_work_check(e->'ref', '{"pass":true}', NULL) FROM jsonb_array_elements(r) e;
    PERFORM advance_work_trials();
    PERFORM work_trials_selftest_turn((SELECT trial_task_id FROM work_trial_runs WHERE trial_id = tr AND status = 'running'), '{"action":"final_answer","answer":"in other words"}');
    r := fn_claim_work_checks(16)->'checks';
    ok := ok AND jsonb_array_length(r) = 1 AND r->0->'ref' ? 'model_trial' AND r->0->'args'->>'answer' = 'in other words';
    PERFORM fn_complete_work_check(r->0->'ref', '{"pass":true}', NULL);
    PERFORM advance_work_trials();
  END LOOP;
  ok := ok AND (SELECT assigned->>'model' = 'tiny' FROM work_kinds WHERE kind_id = k);
  v := v || jsonb_build_array(jsonb_build_object('name', 'an_agents_model_wrong_three_times_is_taken_off', 'ok', COALESCE(ok, false)));

  UPDATE work_kinds SET assigned_at = now() WHERE kind_id = k; -- the clock stands still in here
  -- Its answer waits for the check: the task is neither done nor given out again.
  t := (fn_create_session(a, 'zz25 held')->>'task_id')::uuid;
  m := work_trials_selftest_turn(t, no);
  n := (SELECT count(*) FROM outbound_calls WHERE task_id = t);
  PERFORM fn_dispatch_tasks();
  ok := m = 'tiny' AND (SELECT status = 'running' AND output IS NULL FROM tasks WHERE task_id = t) AND (SELECT count(*) FROM outbound_calls WHERE task_id = t) = n;
  r := fn_claim_work_checks(16)->'checks';
  ok := ok AND r->0->'ref'->>'held_task' = t::text AND jsonb_array_length(r) = 1 AND fn_claim_work_checks(16)->'checks' = '[]';
  -- Refused: the agent's own model goes on in the same task, and is told why.
  PERFORM fn_complete_work_check(r->0->'ref', '{"pass":false,"reason":"zz25 reason"}', NULL);
  ok := ok AND (SELECT status = 'running' FROM tasks WHERE task_id = t) AND (SELECT bool_or(e->>'content' LIKE '%not accepted: zz25 reason%') FROM jsonb_array_elements(fn_next_step(t)->'messages') e);
  m := work_trials_selftest_turn(t, yes);
  ok := ok AND m = 'big' AND (SELECT status = 'completed' AND output->>'answer' = 'yes' FROM tasks WHERE task_id = t) AND (SELECT NOT assigned_ok FROM work_results WHERE task_id = t);
  -- A check that breaks holds nothing up, and is not asked twice.
  t := (fn_create_session(a, 'zz25 broken check')->>'task_id')::uuid;
  PERFORM work_trials_selftest_turn(t, yes);
  PERFORM fn_complete_work_check(e->'ref', '{"pass":true}', NULL) FROM jsonb_array_elements(fn_claim_work_checks(16)->'checks') e WHERE e->'ref' ? 'kind_id';
  PERFORM fn_complete_work_check(jsonb_build_object('held_task', t), NULL, 'division by zero');
  ok := ok AND (SELECT status = 'completed' FROM tasks WHERE task_id = t) AND (SELECT work_verdict(w) = 'unknown' AND assigned_ok FROM work_results w WHERE task_id = t);
  -- So does one that never came back.
  t := (fn_create_session(a, 'zz25 lost check')->>'task_id')::uuid;
  PERFORM work_trials_selftest_turn(t, yes);
  PERFORM fn_claim_work_checks(16);
  UPDATE task_models SET updated_at = now() - interval '2 minutes' WHERE task_id = t;
  PERFORM fn_claim_work_checks(16);
  ok := ok AND (SELECT status = 'completed' FROM tasks WHERE task_id = t) AND (SELECT check_reason = 'the check did not finish' FROM work_results WHERE task_id = t);
  -- Cancelled while it was checked: stays so.
  t := (fn_create_session(a, 'zz25 cancelled')->>'task_id')::uuid;
  PERFORM work_trials_selftest_turn(t, yes);
  r := fn_claim_work_checks(16)->'checks';
  PERFORM fn_cancel_session((SELECT session_id FROM tasks WHERE task_id = t));
  PERFORM fn_complete_work_check(jsonb_build_object('held_task', t), '{"pass":true}', NULL);
  ok := ok AND (SELECT status = 'cancelled' FROM tasks WHERE task_id = t);
  v := v || jsonb_build_array(jsonb_build_object('name', 'an_assigned_models_answer_is_checked_before_the_task_is_done', 'ok', COALESCE(ok, false)));

  -- Two more refused: tiny is off, and mid, approved with it, is tried on the money left.
  FOR i IN 1..2 LOOP
    t := (fn_create_session(a, 'zz25 refused ' || i)->>'task_id')::uuid;
    PERFORM work_trials_selftest_turn(t, no);
    PERFORM fn_complete_work_check(e->'ref', '{"pass":false}', NULL) FROM jsonb_array_elements(fn_claim_work_checks(16)->'checks') e;
    PERFORM work_trials_selftest_turn(t, yes);
    PERFORM fn_complete_work_check(e->'ref', '{"pass":true}', NULL) FROM jsonb_array_elements(fn_claim_work_checks(16)->'checks') e;
  END LOOP;
  SELECT trial_id INTO tr2 FROM work_trials WHERE follows = tr;
  ok := (SELECT assigned IS NULL AND slipped @> '{"model":"tiny","wrong":3,"trying":true}' FROM work_kinds WHERE kind_id = k)
    AND (SELECT max_cost_usd = 1 - 5 * 0.002 AND cases = 5 AND status = 'running' FROM work_trials WHERE trial_id = tr2) AND (SELECT string_agg(model, ',') = 'mid' FROM work_trial_models WHERE trial_id = tr2)
    -- The run that took it off is half its own: no case.
    AND NOT EXISTS (SELECT 1 FROM work_trial_runs WHERE trial_id = tr2);
  v := v || jsonb_build_array(jsonb_build_object('name', 'the_next_approved_model_is_tried_on_the_money_left', 'ok', COALESCE(ok, false)));

  -- How a trial ends early. The agent's own answer is wrong:
  t := (fn_create_session(a, 'zz25 own wrong')->>'task_id')::uuid;
  PERFORM work_trials_selftest_turn(t, no);
  PERFORM fn_complete_work_check(e->'ref', '{"pass":false,"reason":"own reason"}', NULL) FROM jsonb_array_elements(fn_claim_work_checks(16)->'checks') e;
  PERFORM advance_work_trials();
  ok := (SELECT status = 'own_failed' AND note = 'own reason' FROM work_trials WHERE trial_id = tr2);
  -- the next run could go over the budget; the model cannot be reached; its conditions change; the work is deleted while it runs.
  FOR x IN SELECT * FROM (VALUES (1, 0.001, 'budget'), (2, 1, 'none'), (3, 1, 'stopped'), (4, 1, NULL)) z(i, money, ends) LOOP
    tr := (fn_work_trial_start(k, '[{"provider":"zz25_p","model":"tiny"}]', 5, x.money)->>'trial_id')::uuid;
    t := (fn_create_session(a, 'zz25 end ' || x.i)->>'task_id')::uuid;
    PERFORM work_trials_selftest_turn(t, yes);
    PERFORM fn_complete_work_check(e->'ref', '{"pass":true}', NULL) FROM jsonb_array_elements(fn_claim_work_checks(16)->'checks') e;
    PERFORM advance_work_trials();
    SELECT trial_task_id INTO c FROM work_trial_runs WHERE trial_id = tr AND status = 'running';
    ok := ok AND (c IS NULL) = (x.i = 1);
    IF x.i = 2 THEN
      PERFORM work_trials_selftest_turn(c, '', 503); PERFORM work_trials_selftest_turn(c, '', 503); PERFORM advance_work_trials();
      ok := ok AND (SELECT status = 'error' FROM work_trial_models WHERE trial_id = tr);
    ELSIF x.i = 3 THEN
      PERFORM fn_next_step(c);
      PERFORM fn_grant_permission(a, 'function', 'zz25_fn'); PERFORM advance_work_trials();
      ok := ok AND (SELECT note = 'changed while it ran: permissions' FROM work_trials WHERE trial_id = tr);
    ELSIF x.i = 4 THEN
      PERFORM fn_next_step(c);
      PERFORM fn_work_delete(k);
    END IF;
    ok := ok AND (SELECT status FROM work_trials WHERE trial_id = tr) IS NOT DISTINCT FROM x.ends AND (c IS NULL OR (SELECT status = 'cancelled' FROM tasks WHERE task_id = c));
  END LOOP;
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_trial_of_an_agents_work_ends_and_takes_its_run_with_it', 'ok', COALESCE(ok, false)));
  RETURN v;
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_err = PG_EXCEPTION_CONTEXT;
  RETURN v || jsonb_build_array(jsonb_build_object('name', 'work_trials_cases_ran', 'ok', false, 'error', SQLERRM, 'at', left(v_err, 600)));
END;
$fn$;
