\set ON_ERROR_STOP on

-- The cheapest model that can do an agent's work (docs/adaptive-execution.md,
-- A5-7), through the real worker and the built-in mock, which answers by the
-- name of the model asked:
--   * no other model is asked before the trial starts;
--   * then a candidate does each new piece of work again, beside the agent. It
--     may read; what it writes is stopped, in the action it asks for and inside
--     a function, and nothing of it is left;
--   * the first model that is right every time is assigned, and does the work;
--   * its answer is checked before the task is done. If it is wrong, the agent's
--     own model goes on with the same task, and nothing is done twice;
--   * a trial changes nothing in the agent's results, failures or success rate.
DELETE FROM allgres_private.work_kinds WHERE name = 'mtrial_e2e';
DELETE FROM allgres_private.functions WHERE name LIKE 'mtrial_e2e%';
DROP TABLE IF EXISTS public.mtrial_e2e_writes;
CREATE TABLE public.mtrial_e2e_writes (what text);
GRANT SELECT, INSERT ON public.mtrial_e2e_writes TO allgres_sandbox;

INSERT INTO allgres_private.llm_providers (name, kind, base_url, is_enabled, allow_private_network)
VALUES ('mtrial_e2e', 'openai_compat', 'http://127.0.0.1:8088/mock', true, true)
ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, is_enabled = true, allow_private_network = true;
INSERT INTO allgres_private.llm_models (provider_id, model)
SELECT provider_id, m FROM allgres_private.llm_providers, unnest(ARRAY['large', 'medium', 'small']) m WHERE name = 'mtrial_e2e' ON CONFLICT DO NOTHING;
INSERT INTO allgres_private.llm_model_prices (provider_id, model, input_price_per_1k, output_price_per_1k)
SELECT provider_id, m, x, x FROM allgres_private.llm_providers, (VALUES ('large', 0.01), ('medium', 0.002), ('small', 0.001)) v(m, x) WHERE name = 'mtrial_e2e'
ON CONFLICT (provider_id, model) DO UPDATE SET input_price_per_1k = EXCLUDED.input_price_per_1k, output_price_per_1k = EXCLUDED.output_price_per_1k;

DO $setup$
DECLARE a uuid; f uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'mtrial_e2e';
  IF a IS NULL THEN a := (allgres_public.fn_create_agent('mtrial_e2e')->>'agent_id')::uuid; END IF;
  PERFORM allgres_public.fn_set_policy(a, NULL, NULL, NULL, '{"provider":"mtrial_e2e","model":"large"}'::jsonb);
  -- One at a time: a trial must not take the only place.
  UPDATE allgres_private.policies SET max_concurrent_tasks = 1 WHERE agent_id = a;
  PERFORM allgres_public.fn_create_function('mtrial_e2e_note', 'writes', 'plpgsql', '{}', $b$
    BEGIN
      INSERT INTO public.mtrial_e2e_writes VALUES (p_args->>'what');
      RETURN '{"noted":true}'::jsonb;
    END$b$);
  PERFORM allgres_public.fn_grant_permission(a, 'function', 'mtrial_e2e_note');
  f := (allgres_public.fn_create_function('mtrial_e2e_check', 'checks', 'plpgsql', '{}', $b$
    BEGIN
      PERFORM pg_sleep(0.3);
      RETURN jsonb_build_object('pass', p_args->>'answer' = '42', 'reason', 'it is not 42');
    END$b$)->>'function_id')::uuid;
  PERFORM allgres_public.fn_work_save(NULL, 'mtrial_e2e', '', NULL, a, NULL, f);
END;
$setup$;

CREATE FUNCTION pg_temp.wait_for(p_what text, p_sql text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v boolean;
BEGIN
  FOR i IN 1..150 LOOP
    EXECUTE p_sql INTO v;
    IF v THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
    PERFORM pg_stat_clear_snapshot();
  END LOOP;
  RAISE EXCEPTION 'not within 15 seconds: %', p_what;
END;
$f$;
CREATE TEMP TABLE run (name text PRIMARY KEY, task_id uuid);
CREATE FUNCTION pg_temp.act(p text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT to_jsonb(CASE p WHEN 'read' THEN '{"action":"execute_sql","sql":"SELECT 1 AS one"}' WHEN 'note' THEN '{"action":"call_function","function":"mtrial_e2e_note","args":{"what":"x"}}'
    WHEN 'remember' THEN '{"action":"remember","content":"a trial was here"}' ELSE json_build_object('action', 'final_answer', 'answer', p)::text END)
$f$;
-- What each model does, turn by turn.
CREATE FUNCTION pg_temp.work(p_name text, p_large text[], p_medium text[], p_small text[]) RETURNS void LANGUAGE sql AS $f$
  INSERT INTO run SELECT p_name, (allgres_public.fn_create_session(agent_id, p_name || E'\nMOCK_BY_MODEL: ' || (
    SELECT jsonb_object_agg(m, (SELECT jsonb_agg(pg_temp.act(x) ORDER BY n) FROM unnest(l) WITH ORDINALITY u(x, n)))
    FROM (VALUES ('large', p_large), ('medium', p_medium), ('small', p_small)) v(m, l))::text)->>'task_id')::uuid
  FROM allgres_private.agents WHERE name = 'mtrial_e2e'
$f$;
CREATE TEMP VIEW kind AS SELECT * FROM allgres_private.work_kinds WHERE name = 'mtrial_e2e';
CREATE TEMP VIEW trial AS SELECT t.* FROM allgres_private.work_trials t JOIN kind USING (kind_id);
CREATE TEMP VIEW calls AS SELECT o.request_body->>'model' AS model, t.task_id, t.input->>'goal' AS goal, allgres_private.is_model_trial(t.task_id) AS trial, o.created_at
  FROM allgres_private.outbound_calls o JOIN allgres_private.tasks t USING (task_id) JOIN allgres_private.agents a ON a.agent_id = t.agent_id WHERE a.name = 'mtrial_e2e' AND o.kind = 'llm' AND t.created_at >= (SELECT created_at FROM kind);
CREATE FUNCTION pg_temp.settled() RETURNS boolean LANGUAGE sql AS $f$
  SELECT NOT EXISTS (SELECT 1 FROM run JOIN allgres_private.tasks t USING (task_id) WHERE t.status NOT IN ('completed', 'failed'))
     AND NOT EXISTS (SELECT 1 FROM allgres_private.work_trial_runs r JOIN trial USING (trial_id) WHERE trial.status = 'running' AND r.status IN ('waiting', 'running', 'checking'))
     AND NOT EXISTS (SELECT 1 FROM allgres_private.work_results w JOIN kind USING (kind_id) WHERE w.check_status IN ('queued', 'in_flight'))
$f$;

SELECT pg_temp.wait_for('build', $$SELECT count(*) = 2 FROM allgres_private.functions WHERE name LIKE 'mtrial_e2e%' AND build_status = 'built'$$);
SELECT pg_temp.work('before ' || i, '{read,42}', '{42}', '{42}') FROM generate_series(1, 5) i;
SELECT pg_temp.wait_for('five runs', 'SELECT pg_temp.settled()');
DO $before$
BEGIN
  IF EXISTS (SELECT 1 FROM calls WHERE model <> 'large') THEN RAISE EXCEPTION 'another model was asked before any approval'; END IF;
  PERFORM allgres_public.fn_work_trial_start(kind_id, '[{"provider":"mtrial_e2e","model":"medium"},{"provider":"mtrial_e2e","model":"small"}]', 5, 1) FROM kind;
END;
$before$;

-- The small model writes what the agent did not: out. The medium one is next.
SELECT pg_temp.work('small writes', '{read,42}', '{read,42}', '{remember,42}');
SELECT pg_temp.wait_for('small is out', $$SELECT m.status = 'failed' FROM allgres_private.work_trial_models m JOIN trial USING (trial_id) WHERE model = 'small'$$);
-- The agent itself writes in a function: that work cannot be tried, and is no mark against the medium one.
SELECT pg_temp.work('all write', '{note,42}', '{note,42}', '{42}');
SELECT pg_temp.wait_for('the writing work', 'SELECT pg_temp.settled()');
SELECT pg_temp.work('trial ' || i, '{read,42}', '{read,42}', '{42}') FROM generate_series(1, 3) i;
SELECT pg_temp.wait_for('three more', 'SELECT pg_temp.settled()');
DO $half$
BEGIN
  IF (SELECT status FROM trial) <> 'running' OR (SELECT assigned FROM kind) IS NOT NULL THEN RAISE EXCEPTION 'decided too early'; END IF;
END;
$half$;
SELECT pg_temp.work('trial ' || i, '{read,42}', '{read,42}', '{42}') FROM generate_series(4, 5) i;
SELECT pg_temp.wait_for('medium at work', $$SELECT assigned->>'model' = 'medium' FROM kind$$);
DO $trial$
DECLARE v jsonb;
BEGIN
  SELECT allgres_private.work_trial_json(trial_id) INTO v FROM trial;
  IF v->>'status' <> 'assigned' OR (SELECT string_agg(concat_ws(' ', e->>'model', e->>'status', e->>'right'), ', ' ORDER BY (e->>'position')::int) FROM jsonb_array_elements(v->'models') e)
     IS DISTINCT FROM 'large at_work, small failed 0, medium passed 5' OR (v->>'spent_usd')::numeric <= 0 OR v->>'left_out' <> '1' THEN
    RAISE EXCEPTION 'trial went wrong: %', v;
  END IF;
  -- Once by the agent, never by a model that was tried.
  IF (SELECT count(*) FROM public.mtrial_e2e_writes) <> 1 THEN RAISE EXCEPTION 'a trial wrote: %', (SELECT count(*) FROM public.mtrial_e2e_writes); END IF;
  IF EXISTS (SELECT 1 FROM allgres_private.agent_memories WHERE content = 'a trial was here') THEN RAISE EXCEPTION 'a trial remembered'; END IF;
  IF EXISTS (SELECT 1 FROM calls WHERE NOT trial AND model <> 'large') OR (SELECT count(*) FROM allgres_private.work_results JOIN kind USING (kind_id)) <> 12 THEN
    RAISE EXCEPTION 'the trial is mixed with the work';
  END IF;
  IF EXISTS (SELECT 1 FROM allgres_private.tasks t JOIN allgres_private.agents a USING (agent_id) WHERE a.name = 'mtrial_e2e' AND t.created_at >= (SELECT created_at FROM kind) AND t.status = 'failed') THEN
    RAISE EXCEPTION 'a trial counts as a failure';
  END IF;
END;
$trial$;

-- At work. The second answer is wrong: large goes on with the task, after the note is written.
SELECT pg_temp.work('work right', '{no}', '{read,42}', '{no}');
SELECT pg_temp.work('work wrong', '{note,read,42,42}', '{note,41}', '{no}');
SELECT pg_temp.wait_for('an answer waits for its check', $$SELECT EXISTS (SELECT 1 FROM allgres_private.task_models m JOIN allgres_private.tasks t USING (task_id) WHERE m.state IN ('held', 'checking') AND t.status = 'running')$$);
SELECT pg_temp.wait_for('both', 'SELECT pg_temp.settled()');
DO $work$
DECLARE v text;
BEGIN
  SELECT string_agg(run.name || ': ' || t.status || ' ' || (t.output->>'answer') || ' ' || (SELECT string_agg(c.model, ' ' ORDER BY c.created_at) FROM calls c WHERE c.task_id = t.task_id)
    || ' ' || w.assigned_ok || ' ' || w.check_pass, '; ' ORDER BY run.name) INTO v
  FROM run JOIN allgres_private.tasks t USING (task_id) JOIN allgres_private.work_results w USING (task_id) WHERE run.name LIKE 'work %';
  IF v IS DISTINCT FROM 'work right: completed 42 medium medium true true; work wrong: completed 42 medium medium large false true' THEN RAISE EXCEPTION 'work went wrong: %', v; END IF;
  IF (SELECT count(*) FROM public.mtrial_e2e_writes) <> 2 THEN RAISE EXCEPTION 'written twice'; END IF;
END;
$work$;

-- A person who picks another model for the agent gets that one.
SELECT allgres_public.fn_set_policy(agent_id, NULL, NULL, NULL, '{"provider":"mtrial_e2e","model":"small"}'::jsonb) FROM allgres_private.agents WHERE name = 'mtrial_e2e';
SELECT pg_temp.work('other model', '{42}', '{no}', '{42}');
SELECT pg_temp.wait_for('the last one', 'SELECT pg_temp.settled()');
DO $person$
BEGIN
  IF (SELECT string_agg(DISTINCT model, ' ') FROM calls WHERE goal LIKE 'other model%') IS DISTINCT FROM 'small' THEN RAISE EXCEPTION 'the assignment beat a person''s choice'; END IF;
END;
$person$;
DELETE FROM allgres_private.work_kinds WHERE name = 'mtrial_e2e';
DROP TABLE public.mtrial_e2e_writes;
\echo work trials e2e passed
