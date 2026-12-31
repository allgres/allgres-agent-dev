-- fn_selftest's cases for docs/adaptive-execution.md, 6.3. A file of their own:
-- the compiler refuses to embed selftest.sql if it grows any longer.

-- Keeping a step's model right (sql/step_trials.sql, "Keeping it right").
CREATE OR REPLACE FUNCTION allgres_private.adjust_steps_selftest_cases()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, allgres_public, pg_temp AS $fn$
DECLARE
  v jsonb := '[]'::jsonb; ok boolean; r jsonb; a uuid; p uuid; prov uuid; t uuid; tr uuid; call uuid; o uuid; i int; n int := 0; v_err text;
  good text := '{"choices":[{"message":{"content":"yes"}}],"usage":{"prompt_tokens":1000,"completion_tokens":1000}}';
  bad text := '{"choices":[{"message":{"content":"what?"}}],"usage":{"prompt_tokens":1000,"completion_tokens":1000}}';
  models jsonb := '[{"provider":"zz23_p","model":"tiny"},{"provider":"zz23_p","model":"mid"}]';
  -- What each run's assigned model does: right, wrong, or cannot be reached.
  c record;
BEGIN
  UPDATE step_trials SET status = 'stopped' WHERE status = 'running'; -- rolled back with everything here
  INSERT INTO llm_providers (name, kind, base_url, allow_private_network) VALUES ('zz23_p', 'openai_compat', 'http://192.0.2.10:1234/v1', true) RETURNING provider_id INTO prov;
  INSERT INTO llm_models (provider_id, model) VALUES (prov, 'big'), (prov, 'tiny'), (prov, 'mid') ON CONFLICT DO NOTHING;
  INSERT INTO llm_model_prices VALUES (prov, 'big', 0.01, 0.01), (prov, 'tiny', 0.001, 0.001), (prov, 'mid', 0.002, 0.002);
  a := (fn_create_agent('zz23_agent', 'x')->>'agent_id')::uuid;
  PERFORM fn_set_policy(a, NULL, NULL, NULL, '{"provider":"zz23_p","model":"big"}'::jsonb);
  p := (fn_create_procedure('zz23_proc', 'x', 'BEGIN p_result := allgres_private.fn_infer(''say'', p_args); END')->>'procedure_id')::uuid;
  UPDATE procedures SET build_status = 'built' WHERE procedure_id = p;
  PERFORM fn_grant_permission(a, 'procedure', 'zz23_proc');
  PERFORM fn_set_procedure_step(p, 'say', 'Say it.', '{"type":"text","one_of":["yes","no"]}', 100);
  FOR i IN 1..5 LOOP PERFORM fn_step_case_save(p, 'say', NULL, NULL, 'yes', to_jsonb('case ' || i)); END LOOP;
  -- A trial: tiny gets all right.
  tr := (fn_step_trial_start(p, 'say', a, models, 5, 1)->>'trial_id')::uuid;
  FOR i IN 1..40 LOOP
    r := fn_claim_step_trials(); EXIT WHEN r->>'count' = '0';
    PERFORM fn_complete_step_trial((e->>'call_id')::uuid, 200, good) FROM jsonb_array_elements(r->'calls') e;
  END LOOP;
  ok := (SELECT assigned->>'model' = 'tiny' FROM procedure_steps WHERE procedure_id = p);

  t := (fn_create_session(a, 'zz23')->>'task_id')::uuid;
  UPDATE tasks SET status = 'running' WHERE task_id = t;
  INSERT INTO procedure_calls (task_id, procedure_id, agent_id, args, status) VALUES (t, p, a, '{}', 'in_flight') RETURNING call_id INTO call;
  -- Two wrong ones and three that could not be reached: not enough.
  FOR c IN SELECT * FROM unnest(ARRAY['bad', 'bad', 'down', 'down', 'down', 'good']) WITH ORDINALITY x(what, i) LOOP
    UPDATE procedure_calls SET status = 'in_flight' WHERE call_id = call;
    PERFORM fn_suspend_procedure_call(call, jsonb_build_object('step', 'say', 'input', 'run ' || c.i));
    LOOP
      UPDATE outbound_calls SET status = 'in_flight' WHERE task_id = t AND status = 'queued' RETURNING call_id, request_body->>'model' INTO o, v_err;
      EXIT WHEN NOT FOUND;
      IF v_err = 'tiny' AND c.what = 'down' THEN PERFORM fn_complete_outbound(o, 503, 'busy');
      ELSE PERFORM fn_complete_outbound(o, 200, CASE WHEN v_err = 'tiny' AND c.what = 'bad' THEN bad ELSE good END); END IF;
    END LOOP;
  END LOOP;
  ok := ok AND (SELECT assigned->>'model' = 'tiny' AND slipped IS NULL FROM procedure_steps WHERE procedure_id = p)
    AND (SELECT count(*) FILTER (WHERE assigned_ok) = 1 AND count(*) FILTER (WHERE NOT assigned_ok) = 2 AND count(*) FILTER (WHERE assigned_ok IS NULL) = 3 FROM procedure_waits WHERE call_id = call);
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_model_that_cannot_be_reached_is_not_a_wrong_one', 'ok', COALESCE(ok, false)));

  -- The third wrong one: off, and the approved model above it is tried, on the money left.
  UPDATE procedure_calls SET status = 'in_flight' WHERE call_id = call;
  PERFORM fn_suspend_procedure_call(call, '{"step":"say","input":"run 7"}');
  UPDATE outbound_calls SET status = 'in_flight' WHERE task_id = t AND status = 'queued' RETURNING call_id INTO o;
  PERFORM fn_complete_outbound(o, 200, bad);
  ok := (SELECT assigned IS NULL AND slipped @> '{"model":"tiny","wrong":3,"of":4,"trying":true}' FROM procedure_steps WHERE procedure_id = p)
    AND (SELECT request_body->>'model' = 'big' FROM outbound_calls WHERE task_id = t AND status = 'queued')
    AND (SELECT count(*) = 1 AND bool_and(x.max_cost_usd = 1 - 5 * 0.02 - 5 * 0.002 AND x.cases = 5
           AND (SELECT array_agg(model ORDER BY position) = '{big,mid}' FROM step_trial_models m WHERE m.trial_id = x.trial_id)) FROM step_trials x WHERE follows = tr)
    AND step_news() @> jsonb_build_array(jsonb_build_object('procedure_id', p, 'what', 'slipped', 'model', 'tiny', 'count', 3));
  UPDATE outbound_calls SET status = 'in_flight' WHERE task_id = t AND status = 'queued' RETURNING call_id INTO o;
  PERFORM fn_complete_outbound(o, 200, good);
  FOR i IN 1..40 LOOP
    r := fn_claim_step_trials(); EXIT WHEN r->>'count' = '0';
    PERFORM fn_complete_step_trial((e->>'call_id')::uuid, 200, good) FROM jsonb_array_elements(r->'calls') e;
  END LOOP;
  ok := ok AND (SELECT assigned->>'model' = 'mid' FROM procedure_steps WHERE procedure_id = p);
  PERFORM fn_step_get(p, 'say');
  ok := ok AND NOT step_news() @> jsonb_build_array(jsonb_build_object('procedure_id', p, 'what', 'slipped'));
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_model_wrong_three_times_in_twenty_gives_way_to_the_next_approved_one', 'ok', COALESCE(ok, false)));

  -- (The clock stands still in here.)
  UPDATE procedure_waits SET created_at = now() - interval '1 hour' WHERE call_id = call;
  -- What people say counts too. Above mid there is nothing left: the original model stays.
  FOR i IN 8..11 LOOP
    UPDATE procedure_calls SET status = 'in_flight' WHERE call_id = call;
    PERFORM fn_suspend_procedure_call(call, jsonb_build_object('step', 'say', 'input', 'run ' || i));
    UPDATE outbound_calls SET status = 'in_flight' WHERE task_id = t AND status = 'queued' RETURNING call_id INTO o;
    PERFORM fn_complete_outbound(o, 200, good);
  END LOOP;
  -- The tenth answer since the step was made is one for a person.
  ok := (SELECT count(*) = 1 AND min(input #>> '{}') = 'run 10' FROM step_cases WHERE procedure_id = p AND ask_person)
    AND step_news() @> jsonb_build_array(jsonb_build_object('procedure_id', p, 'what', 'ask', 'count', 1));
  FOR c IN SELECT case_id, input FROM step_cases WHERE procedure_id = p AND input IN ('"run 8"', '"run 9"', '"run 10"') ORDER BY input::text DESC LOOP
    ok := ok AND (SELECT assigned IS NOT NULL FROM procedure_steps WHERE procedure_id = p);
    PERFORM fn_step_case_save(p, 'say', c.case_id, false, 'no');
  END LOOP;
  ok := ok AND (SELECT assigned IS NULL AND slipped @> '{"model":"mid","wrong":3,"trying":false,"note":"no other approved model"}' FROM procedure_steps WHERE procedure_id = p)
    AND NOT EXISTS (SELECT 1 FROM step_trials WHERE procedure_id = p AND status = 'running')
    AND NOT step_news() @> jsonb_build_array(jsonb_build_object('procedure_id', p, 'what', 'ask'));
  v := v || jsonb_build_array(jsonb_build_object('name', 'one_answer_in_ten_goes_to_a_person_whose_word_can_take_a_model_off', 'ok', COALESCE(ok, false)));

  -- News of cheaper models, and nothing asked because of it.
  ok := step_new_models(p, 'say') = '[]';
  INSERT INTO llm_models (provider_id, model) VALUES (prov, 'fresh'), (prov, 'dear'), (prov, 'free');
  ok := ok AND step_new_models(p, 'say') = '[]'; -- no price yet
  INSERT INTO llm_model_prices VALUES (prov, 'fresh', 0.003, 0.003), (prov, 'dear', 0.5, 0.5);
  r := step_new_models(p, 'say');
  ok := ok AND jsonb_array_length(r) = 1 AND r->0->>'model' = 'fresh' AND step_news() @> jsonb_build_array(jsonb_build_object('procedure_id', p, 'what', 'new_models', 'model', 'fresh'));
  PERFORM fn_step_dismiss_models(p, 'say');
  ok := ok AND step_new_models(p, 'say') = '[]';
  UPDATE llm_model_prices SET input_price_per_1k = 0.0001, output_price_per_1k = 0.0001 WHERE provider_id = prov AND model = 'dear';
  ok := ok AND step_new_models(p, 'say')->0->>'model' = 'dear' AND jsonb_array_length(step_new_models(p, 'say')) = 1;
  -- Not for an agent that may not use it, and not one that was wrong here.
  INSERT INTO agent_models (agent_id, provider_id, model) VALUES (a, prov, 'big');
  ok := ok AND step_new_models(p, 'say') = '[]';
  DELETE FROM agent_models WHERE agent_id = a;
  UPDATE step_trial_models SET model = 'dear', status = 'failed' WHERE model = 'tiny' AND trial_id = tr;
  ok := ok AND step_new_models(p, 'say') = '[]' AND fn_claim_step_trials()->>'count' = '0';
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_new_or_cheaper_model_is_only_told_of', 'ok', COALESCE(ok, false)));

  -- Rules in the answers.
  DELETE FROM step_cases WHERE procedure_id = p;
  INSERT INTO step_cases (procedure_id, step, input, input_hash, answer)
  SELECT p, 'say', x, md5(x::text), to_jsonb(CASE WHEN g % 3 = 0 THEN 'no' ELSE 'yes' END) FROM generate_series(1, 19) g, LATERAL (SELECT jsonb_build_object('id', g, 'kind', 'k' || g % 3) AS x) y;
  ok := step_rule(p, 'say') IS NULL; -- too few
  INSERT INTO step_cases (procedure_id, step, input, input_hash, answer) VALUES (p, 'say', '{"id":20,"kind":"k2"}', 'h20', '"yes"');
  ok := ok AND step_rule(p, 'say') = '{"kind":"field","field":"kind","cases":20,"values":3}';
  UPDATE step_cases SET answer = '"no"' WHERE procedure_id = p AND input_hash = 'h20'; -- one exception is enough
  ok := ok AND step_rule(p, 'say') IS NULL;
  UPDATE step_cases SET answer = input->'id' WHERE procedure_id = p;
  ok := ok AND step_rule(p, 'say') = '{"kind":"copied","field":"id","cases":20,"values":20}';
  UPDATE step_cases SET answer = '"yes"' WHERE procedure_id = p;
  ok := ok AND step_rule(p, 'say') = '{"kind":"constant","cases":20,"answer":"yes"}';
  UPDATE step_cases SET person_correct = false, expected = '"no"' WHERE procedure_id = p AND input_hash = 'h20';
  ok := ok AND step_rule(p, 'say') IS NULL;
  v := v || jsonb_build_array(jsonb_build_object('name', 'answers_that_follow_a_rule_are_noticed', 'ok', COALESCE(ok, false)));
  RETURN v;
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_err = PG_EXCEPTION_CONTEXT;
  RETURN v || jsonb_build_array(jsonb_build_object('name', 'adjust_step_cases_ran', 'ok', false, 'error', SQLERRM, 'at', left(v_err, 600)));
END;
$fn$;

-- Keeping an approved procedure right (sql/procedure_drafts.sql).
CREATE OR REPLACE FUNCTION allgres_private.adjust_drafts_selftest_cases()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, allgres_public, pg_temp AS $fn$
DECLARE
  v jsonb := '[]'::jsonb; ok boolean; r jsonb; a uuid; sc uuid; k uuid; d uuid; t uuid; p uuid; f uuid; i int; n int; v_err text; x text; tk text := 'selftest-adjust-token';
BEGIN
  INSERT INTO users (username, password_hash, role) VALUES ('selftest_adjust_admin', 'x', 'admin') RETURNING user_id INTO a;
  INSERT INTO web_sessions (session_token, user_id, expires_at) VALUES (tk, a, now() + interval '1 hour');
  a := (fn_create_agent('zz24_a')->>'agent_id')::uuid;
  UPDATE policies SET max_concurrent_tasks = 1000 WHERE agent_id = a;
  sc := (fn_create_schedule('zz24_daily', a, 'Daily total', 3600)->>'schedule_id')::uuid;
  k := (fn_work_save(NULL, 'zz24 daily', '', sc)->>'kind_id')::uuid;
  -- An approved procedure, as fn_work_draft_approve leaves it.
  p := (fn_create_procedure('zz24 daily', 'x', 'BEGIN p_result := ''{"answer":"ok"}''; END')->>'procedure_id')::uuid;
  UPDATE procedures SET build_status = 'built', read_only = true, updated_at = now() - interval '1 hour' WHERE procedure_id = p;
  INSERT INTO procedure_drafts (kind_id, procedure_id, status, agent_id, goal, writer, attempt, needed) VALUES (k, p, 'trying', a, 'Daily total', '{}', 1, 3) RETURNING draft_id INTO d;
  INSERT INTO procedure_draft_runs (draft_id, task_id, status, outcome)
  SELECT d, (fn_run_schedule_now(sc)->>'task_id')::uuid, 'done', 'right' FROM generate_series(1, 3);
  UPDATE tasks SET status = 'cancelled' WHERE agent_id = a;
  PERFORM fn_work_draft_approve(d);
  UPDATE procedures SET updated_at = now() - interval '1 hour' WHERE procedure_id = p;
  UPDATE procedure_drafts SET updated_at = now() - interval '1 hour' WHERE draft_id = d;
  ok := draft_json(d)->>'state' = 'approved' AND (SELECT name = 'zz24 daily' FROM procedures WHERE procedure_id = p);
  t := (fn_run_schedule_now(sc)->>'task_id')::uuid;
  ok := ok AND (SELECT direct FROM procedure_calls WHERE task_id = t);

  -- Each part of what it was proven under, changed and changed back.
  f := (fn_create_function('zz24_check', 'checks', 'plpgsql', '{}'::jsonb, 'BEGIN RETURN ''{"pass":true}''; END;')->>'function_id')::uuid;
  FOREACH x IN ARRAY ARRAY['goal', 'instructions', 'permissions', 'criteria'] LOOP
    CASE x WHEN 'goal' THEN UPDATE schedules SET goal = 'Weekly total' WHERE schedule_id = sc;
      WHEN 'instructions' THEN PERFORM fn_set_policy(a, 'Other words');
      WHEN 'permissions' THEN PERFORM fn_grant_permission(a, 'function', 'zz24_check');
      ELSE PERFORM fn_work_save(k, 'zz24 daily', '', NULL, NULL, NULL, f); END CASE;
    t := (fn_run_schedule_now(sc)->>'task_id')::uuid;
    ok := ok AND draft_json(d)->'changed' = jsonb_build_array(x) AND draft_json(d)->>'state' = 'changed' AND NOT EXISTS (SELECT 1 FROM procedure_calls WHERE task_id = t)
      AND EXISTS (SELECT 1 FROM execution_logs WHERE task_id = t AND content->>'reason' = 'changed since the procedure was approved: ' || x);
    CASE x WHEN 'goal' THEN UPDATE schedules SET goal = 'Daily total' WHERE schedule_id = sc;
      WHEN 'instructions' THEN UPDATE policies SET system_prompt = (SELECT system_prompt FROM policy_history WHERE agent_id = a ORDER BY generation DESC LIMIT 1) WHERE agent_id = a;
      WHEN 'permissions' THEN PERFORM fn_revoke_permission(a, 'function', 'zz24_check');
      ELSE PERFORM fn_work_save(k, 'zz24 daily', ''); END CASE;
    ok := ok AND draft_json(d)->>'state' = 'approved';
  END LOOP;
  -- A change that touches none of these is none; nor is another procedure approved for the same agent.
  f := (fn_create_procedure('zz24 other', 'x', 'BEGIN p_result := ''{"answer":"ok"}''; END')->>'procedure_id')::uuid;
  UPDATE procedures SET build_status = 'built' WHERE procedure_id = f;
  INSERT INTO procedure_drafts (kind_id, procedure_id, status, agent_id, goal, writer, attempt, needed)
    VALUES ((fn_work_save(NULL, 'zz24 other', '', (fn_create_schedule('zz24_other', a, 'Other', 3600)->>'schedule_id')::uuid)->>'kind_id')::uuid, f, 'approved', a, 'Other', '{}', 1, 3);
  PERFORM fn_grant_permission(a, 'procedure', 'zz24 other');
  PERFORM fn_work_save(k, 'zz24 daily', 'described');
  UPDATE policies SET max_steps = max_steps + 1 WHERE agent_id = a;
  ok := ok AND draft_json(d)->>'state' = 'approved';
  v := v || jsonb_build_array(jsonb_build_object('name', 'work_goes_back_to_the_agent_when_what_was_proven_changes', 'ok', COALESCE(ok, false)));

  -- One run in twenty is the agent's, and the procedure does it too, only reading.
  DELETE FROM procedure_calls WHERE procedure_id = p;
  ok := true;
  FOR i IN 1..20 LOOP
    t := (fn_run_schedule_now(sc)->>'task_id')::uuid;
    ok := ok AND (i < 20) = EXISTS (SELECT 1 FROM procedure_calls WHERE task_id = t AND direct);
  END LOOP;
  ok := ok AND (SELECT sample AND status = 'agent' FROM procedure_draft_runs WHERE draft_id = d AND task_id = t);
  -- (The clock stands still in here.)
  UPDATE procedure_calls SET created_at = now() - interval '30 minutes' WHERE procedure_id = p;
  UPDATE procedure_draft_runs SET created_at = now() - interval '1 minute' WHERE draft_id = d AND sample;
  PERFORM append_log(t, 1, 'assistant', to_jsonb('{"action":"final_answer","answer":"total 1"}'::text));
  UPDATE tasks SET status = 'completed', output = '{"answer":"total 1"}' WHERE task_id = t;
  SELECT count(*) INTO n FROM work_results WHERE kind_id = k;
  PERFORM advance_drafts();
  ok := ok AND (SELECT status = 'running' FROM procedure_draft_runs WHERE draft_id = d AND task_id = t);
  UPDATE tasks SET status = 'running' WHERE task_id = (SELECT trial_task_id FROM procedure_draft_runs WHERE draft_id = d AND task_id = t);
  UPDATE procedure_calls SET status = 'in_flight' WHERE task_id = (SELECT trial_task_id FROM procedure_draft_runs WHERE draft_id = d AND task_id = t) RETURNING call_id INTO f;
  PERFORM fn_complete_procedure_call(f, true, '{"answer":"total 2"}', NULL);
  ok := ok AND draft_json(d)->>'state' = 'differs' AND (SELECT count(*) FROM work_results WHERE kind_id = k) = n AND (SELECT output->>'answer' = 'total 1' FROM tasks WHERE task_id = t)
    AND allgres.dashboard_rpc(jsonb_build_object('action', 'overview', 'session_token', tk))->'drafts_waiting' @> jsonb_build_array(jsonb_build_object('kind_id', k, 'state', 'differs'));
  PERFORM fn_work_draft_judge(d, t, 'right');
  ok := ok AND draft_json(d)->>'state' = 'approved';
  BEGIN PERFORM fn_work_draft_judge(d, (SELECT task_id FROM procedure_draft_runs WHERE draft_id = d AND NOT sample LIMIT 1), 'wrong'); ok := false; EXCEPTION WHEN raise_exception THEN NULL; END;
  -- The count starts again, and a procedure that may write is never run beside the agent.
  t := (fn_run_schedule_now(sc)->>'task_id')::uuid;
  ok := ok AND EXISTS (SELECT 1 FROM procedure_calls WHERE task_id = t);
  UPDATE procedure_draft_runs SET created_at = now() - interval '2 hours' WHERE draft_id = d AND sample;
  UPDATE procedures SET read_only = false WHERE procedure_id = p;
  t := (fn_run_schedule_now(sc)->>'task_id')::uuid;
  ok := ok AND EXISTS (SELECT 1 FROM procedure_calls WHERE task_id = t);
  BEGIN PERFORM fn_work_draft_retry(d); ok := false; EXCEPTION WHEN raise_exception THEN NULL; END;
  UPDATE procedures SET read_only = true WHERE procedure_id = p;
  v := v || jsonb_build_array(jsonb_build_object('name', 'one_run_in_twenty_is_compared_with_the_agents', 'ok', COALESCE(ok, false)));

  -- Three of the last twenty handed over is something to tell.
  UPDATE procedure_calls SET status = 'harvested', created_at = now() - interval '30 minutes' WHERE procedure_id = p;
  UPDATE procedure_calls SET error = 'no sales' WHERE call_id IN (SELECT c.call_id FROM procedure_calls c WHERE procedure_id = p AND EXISTS (
    SELECT 1 FROM tasks y JOIN sessions z USING (session_id) WHERE y.task_id = c.task_id AND z.schedule_id = sc) ORDER BY created_at DESC, call_id LIMIT 2);
  r := allgres.dashboard_rpc(jsonb_build_object('action', 'overview', 'session_token', tk))->'handing_over';
  ok := NOT r @> jsonb_build_array(jsonb_build_object('kind_id', k));
  UPDATE procedure_calls SET error = 'no sales' WHERE procedure_id = p;
  r := allgres.dashboard_rpc(jsonb_build_object('action', 'overview', 'session_token', tk))->'handing_over';
  ok := ok AND r @> jsonb_build_array(jsonb_build_object('kind_id', k, 'count', 20, 'of', 20)) AND fn_work_get(k)->'handovers'->'reasons'->0 = '{"reason":"no sales","count":20}';
  UPDATE procedures SET updated_at = now() WHERE procedure_id = p; -- put right since
  ok := ok AND fn_work_get(k)->'handovers'->>'of' = '0';
  v := v || jsonb_build_array(jsonb_build_object('name', 'a_procedure_that_often_hands_over_is_reported', 'ok', COALESCE(ok, false)));

  -- Trying again: only runs under today's instructions count, and the agent does the work meanwhile.
  PERFORM fn_set_policy(a, 'New instructions');
  t := (fn_run_schedule_now(sc)->>'task_id')::uuid;
  PERFORM append_log(t, 2, 'assistant', to_jsonb('{"action":"final_answer","answer":"total 3"}'::text));
  UPDATE tasks SET status = 'completed', output = '{"answer":"total 3"}' WHERE task_id = t;
  PERFORM fn_work_draft_retry(d, 3, 0.5);
  ok := (SELECT array_agg(task_id) = ARRAY[t] FROM procedure_draft_runs WHERE draft_id = d)
    AND (SELECT procedure_id IS NULL FROM schedules WHERE schedule_id = sc) AND NOT agent_has_permission(a, 'procedure', 'zz24 daily')
    AND (SELECT is_draft FROM procedures WHERE procedure_id = p) AND (SELECT max_cost_usd = 0.5 AND basis IS NULL FROM procedure_drafts WHERE draft_id = d);
  BEGIN PERFORM fn_work_draft_retry(d); ok := false; EXCEPTION WHEN raise_exception THEN NULL; END;
  FOR i IN 1..3 LOOP
    IF i > 1 THEN
      t := (fn_run_schedule_now(sc)->>'task_id')::uuid;
      ok := ok AND NOT EXISTS (SELECT 1 FROM procedure_calls WHERE task_id = t);
      PERFORM append_log(t, 1, 'assistant', to_jsonb('{"action":"final_answer","answer":"total 3"}'::text));
      UPDATE tasks SET status = 'completed', output = '{"answer":"total 3"}' WHERE task_id = t;
    END IF;
    ok := ok AND draft_json(d)->>'state' = 'trying';
    PERFORM advance_drafts();
    UPDATE tasks SET status = 'running' WHERE task_id = (SELECT trial_task_id FROM procedure_draft_runs WHERE draft_id = d AND status = 'running');
    UPDATE procedure_calls SET status = 'in_flight' WHERE task_id = (SELECT trial_task_id FROM procedure_draft_runs WHERE draft_id = d AND status = 'running') RETURNING call_id INTO f;
    PERFORM fn_complete_procedure_call(f, true, '{"answer":"total 3"}', NULL);
  END LOOP;
  ok := ok AND draft_json(d)->>'state' = 'ready';
  PERFORM fn_work_draft_approve(d);
  ok := ok AND draft_json(d)->>'state' = 'approved' AND (SELECT name = 'zz24 daily' AND NOT is_draft FROM procedures WHERE procedure_id = p)
    AND agent_has_permission(a, 'procedure', 'zz24 daily') AND (SELECT procedure_id = p FROM schedules WHERE schedule_id = sc);
  t := (fn_run_schedule_now(sc)->>'task_id')::uuid;
  ok := ok AND EXISTS (SELECT 1 FROM procedure_calls WHERE task_id = t AND direct);
  v := v || jsonb_build_array(jsonb_build_object('name', 'an_approved_procedure_can_be_proven_again', 'ok', COALESCE(ok, false)));
  RETURN v;
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_err = PG_EXCEPTION_CONTEXT;
  RETURN v || jsonb_build_array(jsonb_build_object('name', 'adjust_draft_cases_ran', 'ok', false, 'error', SQLERRM, 'at', left(v_err, 600)));
END;
$fn$;
