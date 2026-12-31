\set ON_ERROR_STOP on

-- The cheapest model that can do a step (docs/adaptive-execution.md, A3),
-- through the real worker and the built-in mock, which answers by the name of
-- the model asked:
--   * runs leave cases, and no other model is asked before the trial starts;
--   * the trial assigns the cheapest model that is right every time;
--   * later runs use it; where a check function refuses its answer, the original
--     model answers that step alone, and the step before it is not asked again;
--   * wrong three times, it is taken off, and the next approved model is tried
--     and takes over by itself (6.3).
DELETE FROM allgres_private.outbound_calls WHERE procedure_id IN (SELECT procedure_id FROM allgres_private.procedures WHERE name = 'trial_e2e');
DELETE FROM allgres_private.procedures WHERE name = 'trial_e2e';
DELETE FROM allgres_private.functions WHERE name = 'trial_e2e_check';

INSERT INTO allgres_private.llm_providers (name, kind, base_url, is_enabled, allow_private_network)
VALUES ('trial_e2e', 'openai_compat', 'http://127.0.0.1:8088/mock', true, true)
ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, is_enabled = true, allow_private_network = true;
INSERT INTO allgres_private.llm_models (provider_id, model)
SELECT provider_id, m FROM allgres_private.llm_providers, unnest(ARRAY['large', 'medium', 'small']) m WHERE name = 'trial_e2e' ON CONFLICT DO NOTHING;
INSERT INTO allgres_private.llm_model_prices (provider_id, model, input_price_per_1k, output_price_per_1k)
SELECT provider_id, m, x, x FROM allgres_private.llm_providers, (VALUES ('large', 0.01), ('medium', 0.002), ('small', 0.001)) v(m, x) WHERE name = 'trial_e2e'
ON CONFLICT (provider_id, model) DO UPDATE SET input_price_per_1k = EXCLUDED.input_price_per_1k, output_price_per_1k = EXCLUDED.output_price_per_1k;

DO $setup$
DECLARE a uuid; p uuid; f uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'trial_e2e';
  IF a IS NULL THEN a := (allgres_public.fn_create_agent('trial_e2e')->>'agent_id')::uuid; END IF;
  PERFORM allgres_public.fn_set_policy(a, NULL, NULL, NULL, '{"provider":"trial_e2e","model":"large"}'::jsonb);
  UPDATE allgres_private.policies SET max_concurrent_tasks = 20 WHERE agent_id = a;
  -- Refuses "bug" for an input that says it is a question; tries to write, which it may not.
  f := (allgres_public.fn_create_function('trial_e2e_check', 'checks a kind', 'plpgsql', '{}', $b$
    BEGIN
      RETURN jsonb_build_object('pass', NOT (p_args->>'input' LIKE '%question%' AND p_args->>'answer' = 'bug'),
        'reason', 'it says it is a question', 'read_only', current_setting('transaction_read_only'));
    END$b$)->>'function_id')::uuid;
  p := (allgres_public.fn_create_procedure('trial_e2e', 'two steps', $b$
    DECLARE v_title jsonb; v_kind jsonb;
    BEGIN
      v_title := allgres_private.fn_infer('title', p_args->'text');
      v_kind := allgres_private.fn_infer('classify', p_args->'text');
      p_result := jsonb_build_object('title', v_title, 'kind', v_kind);
    END$b$)->>'procedure_id')::uuid;
  PERFORM allgres_public.fn_set_procedure_step(p, 'title', E'Write a title.\nMOCK_ACTION: A title');
  PERFORM allgres_public.fn_set_procedure_step(p, 'classify', E'Classify.\nMOCK_BY_MODEL: {"small": "wish", "medium": "bug", "large": "bug"}', '{"type":"text","one_of":["bug","wish"]}');
  PERFORM allgres_public.fn_grant_permission(a, 'procedure', 'trial_e2e');
END;
$setup$;

CREATE FUNCTION pg_temp.wait_for(p_what text, p_sql text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v boolean;
BEGIN
  FOR i IN 1..300 LOOP
    EXECUTE p_sql INTO v;
    IF v THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
    PERFORM pg_stat_clear_snapshot();
  END LOOP;
  RAISE EXCEPTION 'not within 30 seconds: %', p_what;
END;
$f$;
CREATE FUNCTION pg_temp.run(p_text text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE a uuid; t uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'trial_e2e';
  t := (allgres_public.fn_create_session(a, p_text)->>'task_id')::uuid;
  UPDATE allgres_private.tasks SET status = 'running' WHERE task_id = t;
  INSERT INTO allgres_private.procedure_calls (task_id, procedure_id, agent_id, args)
  SELECT t, procedure_id, a, jsonb_build_object('text', p_text) FROM allgres_private.procedures WHERE name = 'trial_e2e';
END;
$f$;
CREATE TEMP VIEW calls AS
  SELECT o.request_body->>'model' AS model, o.procedure_step AS step, c.args->>'text' AS text, o.outcome
  FROM allgres_private.outbound_calls o JOIN allgres_private.procedure_waits w ON w.wait_id = o.procedure_wait_id
  JOIN allgres_private.procedure_calls c ON c.call_id = w.call_id JOIN allgres_private.procedures p ON p.procedure_id = c.procedure_id
  WHERE p.name = 'trial_e2e';
-- What came of a run is in the task's log: the columns of the call stay empty.
CREATE TEMP VIEW done AS SELECT c.args->>'text' AS text,
    (SELECT content->'result' FROM allgres_private.execution_logs l WHERE l.task_id = c.task_id AND role = 'procedure') AS result,
    (SELECT content->>'message' FROM allgres_private.execution_logs l WHERE l.task_id = c.task_id AND role = 'error') AS error
  FROM allgres_private.procedure_calls c
  JOIN allgres_private.procedures p USING (procedure_id) WHERE p.name = 'trial_e2e' AND c.status = 'harvested';

SELECT pg_temp.wait_for('build', $$SELECT count(*) = 2 FROM (SELECT build_status FROM allgres_private.procedures WHERE name = 'trial_e2e'
  UNION ALL SELECT build_status FROM allgres_private.functions WHERE name = 'trial_e2e_check') x WHERE build_status = 'built'$$);

-- Six runs on the agent's own model; a person says they are right.
SELECT pg_temp.run('text ' || i) FROM generate_series(1, 6) i;
SELECT pg_temp.wait_for('six runs', 'SELECT count(*) = 6 FROM done');
DO $before$
DECLARE p uuid; c record;
BEGIN
  SELECT procedure_id INTO p FROM allgres_private.procedures WHERE name = 'trial_e2e';
  IF EXISTS (SELECT 1 FROM calls WHERE model <> 'large') THEN RAISE EXCEPTION 'another model was asked before any approval'; END IF;
  FOR c IN SELECT case_id FROM allgres_private.step_cases WHERE procedure_id = p AND step = 'classify' LOOP
    PERFORM allgres_public.fn_step_case_save(p, 'classify', c.case_id, true);
  END LOOP;
  PERFORM allgres_public.fn_step_trial_start(p, 'classify', (SELECT agent_id FROM allgres_private.agents WHERE name = 'trial_e2e'),
    '[{"provider":"trial_e2e","model":"medium"},{"provider":"trial_e2e","model":"small"}]', 6, 1);
END;
$before$;
SELECT pg_temp.wait_for('the trial', $$SELECT NOT EXISTS (SELECT 1 FROM allgres_private.step_trials WHERE status = 'running')$$);
DO $trial$
DECLARE v jsonb;
BEGIN
  SELECT allgres_private.step_trial_json(trial_id) INTO v FROM allgres_private.step_trials t JOIN allgres_private.procedures p USING (procedure_id) WHERE p.name = 'trial_e2e';
  IF v->>'status' <> 'assigned' OR (SELECT string_agg((e->>'model') || ' ' || (e->>'status'), ', ' ORDER BY (e->>'position')::int) FROM jsonb_array_elements(v->'models') e)
     <> 'large passed, small failed, medium passed' OR (v->>'spent_usd')::numeric <= 0 THEN
    RAISE EXCEPTION 'trial went wrong: %', v;
  END IF;
  IF EXISTS (SELECT 1 FROM calls WHERE model <> 'large') THEN RAISE EXCEPTION 'trial calls are counted as work'; END IF;
END;
$trial$;

-- At work, now with a check function.
UPDATE allgres_private.procedure_steps SET check_function_id = (SELECT function_id FROM allgres_private.functions WHERE name = 'trial_e2e_check')
WHERE step = 'classify' AND procedure_id = (SELECT procedure_id FROM allgres_private.procedures WHERE name = 'trial_e2e');
SELECT pg_temp.run('text 7');
SELECT pg_temp.run('a question');
SELECT pg_temp.wait_for('two more runs', 'SELECT count(*) = 8 FROM done');
DO $work$
DECLARE v text;
BEGIN
  SELECT string_agg(step || ' ' || model || ' ' || outcome, ', ' ORDER BY step, model DESC) INTO v FROM calls WHERE text = 'text 7';
  IF v IS DISTINCT FROM 'classify medium success, title large success' THEN RAISE EXCEPTION 'the assigned model did not do the work: %', v; END IF;
  -- medium is refused once; then large, which says the same here, gets its three attempts.
  SELECT string_agg(step || ' ' || model || ' ' || outcome, ', ' ORDER BY step, model DESC) INTO v FROM calls WHERE text = 'a question';
  IF v IS DISTINCT FROM 'classify medium failure, classify large failure, classify large failure, classify large failure, title large success' THEN
    RAISE EXCEPTION 'the refused answer was not raised to the original model alone: %', v;
  END IF;
  IF (SELECT error LIKE '%it says it is a question%' FROM done WHERE text = 'a question') IS NOT TRUE THEN RAISE EXCEPTION 'the reason of the check is lost'; END IF;
  IF (SELECT result->>'kind' FROM done WHERE text = 'text 7') IS DISTINCT FROM 'bug' THEN RAISE EXCEPTION 'wrong result'; END IF;
END;
$work$;

-- A step where the small model is right on the cases there are, and wrong on
-- what comes later.
DO $again$
DECLARE p uuid; r record;
BEGIN
  SELECT procedure_id INTO p FROM allgres_private.procedures WHERE name = 'trial_e2e';
  DELETE FROM allgres_private.step_cases WHERE procedure_id = p AND step = 'classify';
  PERFORM allgres_public.fn_set_procedure_step(p, 'classify', E'Classify again.\nMOCK_BY_MODEL: {"small": "bug", "medium": "wish", "large": "wish"}', '{"type":"text","one_of":["bug","wish"]}', 100, NULL,
    (SELECT function_id FROM allgres_private.functions WHERE name = 'trial_e2e_check'));
END;
$again$;
SELECT pg_temp.run('plain ' || i) FROM generate_series(1, 5) i;
SELECT pg_temp.wait_for('five plain runs', 'SELECT count(*) = 13 FROM done');
SELECT allgres_public.fn_step_trial_start(procedure_id, 'classify', (SELECT agent_id FROM allgres_private.agents WHERE name = 'trial_e2e'),
  '[{"provider":"trial_e2e","model":"medium"},{"provider":"trial_e2e","model":"small"}]', 5, 1) FROM allgres_private.procedures WHERE name = 'trial_e2e';
CREATE TEMP VIEW step AS SELECT s.* FROM allgres_private.procedure_steps s JOIN allgres_private.procedures p USING (procedure_id) WHERE p.name = 'trial_e2e' AND s.step = 'classify';
SELECT pg_temp.wait_for('small', $$SELECT assigned->>'model' = 'small' FROM step$$);
SELECT pg_temp.run('question ' || i) FROM generate_series(1, 3) i;
SELECT pg_temp.wait_for('medium in its place', $$SELECT assigned->>'model' = 'medium' FROM step$$);
SELECT pg_temp.wait_for('the three questions', 'SELECT count(*) = 16 FROM done');
DO $slipped$
DECLARE v jsonb;
BEGIN
  IF NOT (SELECT slipped @> '{"model":"small","wrong":3,"trying":true}' FROM step) THEN RAISE EXCEPTION 'not told: %', (SELECT slipped FROM step); END IF;
  -- No run got a wrong answer on the way.
  IF EXISTS (SELECT 1 FROM done WHERE text LIKE 'question%' AND result->>'kind' IS DISTINCT FROM 'wish') THEN RAISE EXCEPTION 'a wrong answer went on'; END IF;
  SELECT allgres_private.step_trial_json(t.trial_id) || jsonb_build_object('before', (SELECT x.max_cost_usd - (allgres_private.step_trial_json(x.trial_id)->>'spent_usd')::numeric FROM allgres_private.step_trials x WHERE x.trial_id = t.follows))
  INTO v FROM allgres_private.step_trials t JOIN step USING (procedure_id, step) WHERE t.follows IS NOT NULL;
  IF v->>'max_cost_usd' <> v->>'before' OR (SELECT string_agg(e->>'model', ', ' ORDER BY (e->>'position')::int) FROM jsonb_array_elements(v->'models') e) <> 'large, medium' THEN
    RAISE EXCEPTION 'more was tried than was approved: %', v;
  END IF;
END;
$slipped$;
\echo step trials e2e passed
