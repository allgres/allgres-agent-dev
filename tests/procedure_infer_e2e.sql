\set ON_ERROR_STOP on

-- Model steps inside a procedure (docs/adaptive-execution.md, 4.2 and 4.3),
-- through the real worker and the built-in mock model:
--   * the body stops, the model is asked outside it, the body runs again and its
--     writes are there once; WHEN OTHERS in the body does not catch the stop;
--   * tokens and cost are on each call's row;
--   * while a step waits 15 seconds for a slow model, other work goes on;
--   * an answer that never fits, an input that changes every time, a loop;
--   * a failing function leaves no timer behind that kills the worker.
DELETE FROM allgres_private.outbound_calls WHERE procedure_id IN
  (SELECT procedure_id FROM allgres_private.procedures WHERE name LIKE 'infer_e2e_%');
DELETE FROM allgres_private.procedures WHERE name LIKE 'infer_e2e_%';
DELETE FROM allgres_private.functions WHERE name = 'infer_e2e_broken';

DROP TABLE IF EXISTS public.infer_e2e_writes;
CREATE TABLE public.infer_e2e_writes (run text, what text);
GRANT INSERT ON public.infer_e2e_writes TO allgres_sandbox;

INSERT INTO allgres_private.llm_providers (name, kind, base_url, is_enabled, allow_private_network)
VALUES ('infer_e2e_fast', 'openai_compat', 'http://127.0.0.1:8088/mock', true, true),
       ('infer_e2e_slow', 'openai_compat', 'http://127.0.0.1:8088/mock/slow', true, true)
ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, is_enabled = true, allow_private_network = true;
INSERT INTO allgres_private.llm_model_prices (provider_id, model, input_price_per_1k, output_price_per_1k)
SELECT provider_id, 'allgres-mock', 0.1, 0.2 FROM allgres_private.llm_providers WHERE name = 'infer_e2e_fast'
ON CONFLICT (provider_id, model) DO UPDATE SET input_price_per_1k = 0.1, output_price_per_1k = 0.2;

DO $setup$
DECLARE a uuid; p uuid; f uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'infer_e2e';
  IF a IS NULL THEN a := (allgres_public.fn_create_agent('infer_e2e')->>'agent_id')::uuid; END IF;
  PERFORM allgres_public.fn_set_policy(a, NULL, NULL, NULL, '{"provider":"infer_e2e_fast","model":"allgres-mock"}'::jsonb);
  UPDATE allgres_private.policies SET max_concurrent_tasks = 20 WHERE agent_id = a;

  p := (allgres_public.fn_create_procedure('infer_e2e_two_steps', 'two steps', $b$
    DECLARE v_kind jsonb; v_title jsonb;
    BEGIN
      INSERT INTO public.infer_e2e_writes VALUES ('two_steps', 'start');
      BEGIN
        v_kind := allgres_private.fn_infer('classify', p_args->'text');
      EXCEPTION WHEN OTHERS THEN
        INSERT INTO public.infer_e2e_writes VALUES ('two_steps', 'swallowed');
      END;
      v_title := allgres_private.fn_infer('title', v_kind);
      INSERT INTO public.infer_e2e_writes VALUES ('two_steps', 'end');
      p_result := jsonb_build_object('kind', v_kind->>'category', 'title', v_title #>> '{}');
    END$b$)->>'procedure_id')::uuid;
  PERFORM allgres_public.fn_set_procedure_step(p, 'classify', E'Classify the message.\nMOCK_ACTION: {"category":"bug"}',
    '{"type":"object","fields":{"category":{"type":"string","one_of":["bug","question"]}}}');
  PERFORM allgres_public.fn_set_procedure_step(p, 'title', E'Write a title.\nMOCK_ACTION: A short title', '{"type":"text","max_length":40}');

  p := (allgres_public.fn_create_procedure('infer_e2e_slow_step', 'slow step', $b$
    BEGIN p_result := jsonb_build_object('answer', allgres_private.fn_infer('slow', p_args)); END$b$)->>'procedure_id')::uuid;
  PERFORM allgres_public.fn_set_procedure_step(p, 'slow', E'Think.\nMOCK_ACTION: done', NULL, NULL,
    '{"provider":"infer_e2e_slow","model":"allgres-mock"}');

  p := (allgres_public.fn_create_procedure('infer_e2e_never_fits', 'never fits', $b$
    BEGIN
      p_result := allgres_private.fn_infer('pick', p_args);
    EXCEPTION WHEN OTHERS THEN
      p_result := jsonb_build_object('step_failed', SQLERRM);
    END$b$)->>'procedure_id')::uuid;
  PERFORM allgres_public.fn_set_procedure_step(p, 'pick', E'Pick one.\nMOCK_ACTION: maybe', '{"type":"text","one_of":["yes","no"]}');

  p := (allgres_public.fn_create_procedure('infer_e2e_drift', 'input changes every run', $b$
    BEGIN p_result := allgres_private.fn_infer('say', to_jsonb(clock_timestamp())); END$b$)->>'procedure_id')::uuid;
  PERFORM allgres_public.fn_set_procedure_step(p, 'say', E'Say.\nMOCK_ACTION: hello');

  p := (allgres_public.fn_create_procedure('infer_e2e_loop', 'one step in a loop', $b$
    DECLARE i int; v jsonb := '[]'; BEGIN
      FOR i IN 1..6 LOOP v := v || jsonb_build_array(allgres_private.fn_infer('each', to_jsonb(i))); END LOOP;
      p_result := v;
    END$b$)->>'procedure_id')::uuid;
  PERFORM allgres_public.fn_set_procedure_step(p, 'each', E'Each.\nMOCK_ACTION: item', NULL, 6);

  f := (allgres_public.fn_create_function('infer_e2e_broken', 'always fails', 'plpgsql', '{}', 'BEGIN RAISE EXCEPTION ''broken on purpose''; END')->>'function_id')::uuid;
END;
$setup$;

DO $wait$
BEGIN
  FOR i IN 1..300 LOOP
    IF EXISTS (SELECT 1 FROM allgres_private.procedures WHERE name LIKE 'infer_e2e_%' AND build_status = 'failed') THEN
      RAISE EXCEPTION 'build failed: %', (SELECT string_agg(build_error, '; ') FROM allgres_private.procedures WHERE name LIKE 'infer_e2e_%');
    END IF;
    IF NOT EXISTS (SELECT 1 FROM allgres_private.procedures WHERE name LIKE 'infer_e2e_%' AND build_status <> 'built')
       AND EXISTS (SELECT 1 FROM allgres_private.functions WHERE name = 'infer_e2e_broken' AND build_status = 'built') THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'procedures were not built in 30 seconds';
END;
$wait$;

CREATE TEMP TABLE infer_e2e_run (name text, call_id uuid, task_id uuid);
CREATE TEMP TABLE infer_e2e_worker AS
  SELECT pid, backend_start FROM pg_stat_activity WHERE backend_type = 'allgres runtime';
DO $check$ BEGIN IF (SELECT count(*) FROM infer_e2e_worker) <> 1 THEN RAISE EXCEPTION 'runtime worker not found'; END IF; END $check$;

DO $queue$
DECLARE a uuid; t uuid; c uuid; r record;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'infer_e2e';
  FOR r IN SELECT procedure_id, name FROM allgres_private.procedures WHERE name LIKE 'infer_e2e_%' LOOP
    PERFORM allgres_public.fn_grant_permission(a, 'procedure', r.name);
    t := (allgres_public.fn_create_session(a, r.name)->>'task_id')::uuid;
    UPDATE allgres_private.tasks SET status = 'running' WHERE task_id = t;
    INSERT INTO allgres_private.procedure_calls (task_id, procedure_id, agent_id, args)
    VALUES (t, r.procedure_id, a, '{"text":"it crashes"}') RETURNING call_id INTO c;
    INSERT INTO infer_e2e_run VALUES (r.name, c, t);
  END LOOP;
END;
$queue$;

-- Everything except the slow one finishes while the slow one still waits.
DO $others$
DECLARE v_open int;
BEGIN
  FOR i IN 1..100 LOOP
    SELECT count(*) INTO v_open FROM infer_e2e_run r JOIN allgres_private.sessions s ON s.session_id =
      (SELECT session_id FROM allgres_private.tasks WHERE task_id = r.task_id)
    WHERE r.name <> 'infer_e2e_slow_step' AND s.status = 'open';
    EXIT WHEN v_open = 0;
    PERFORM pg_sleep(0.1);
  END LOOP;
  IF v_open <> 0 THEN RAISE EXCEPTION '% other tasks were held up', v_open; END IF;
  IF (SELECT status FROM allgres_private.procedure_calls WHERE call_id = (SELECT call_id FROM infer_e2e_run WHERE name = 'infer_e2e_slow_step')) <> 'waiting' THEN
    RAISE EXCEPTION 'the slow procedure is not waiting';
  END IF;
END;
$others$;

DO $slow$
DECLARE v text;
BEGIN
  FOR i IN 1..300 LOOP
    SELECT status INTO v FROM allgres_private.procedure_calls WHERE call_id = (SELECT call_id FROM infer_e2e_run WHERE name = 'infer_e2e_slow_step');
    EXIT WHEN v IN ('harvested', 'lost');
    PERFORM pg_sleep(0.1);
  END LOOP;
  IF v <> 'harvested' THEN RAISE EXCEPTION 'the slow procedure ended as %', v; END IF;
END;
$slow$;

DO $result$
DECLARE v jsonb; n int;
BEGIN
  SELECT content->'result' INTO v FROM allgres_private.execution_logs l JOIN infer_e2e_run r USING (task_id)
  WHERE r.name = 'infer_e2e_two_steps' AND l.role = 'procedure';
  IF v IS DISTINCT FROM '{"kind":"bug","title":"A short title"}'::jsonb THEN RAISE EXCEPTION 'two steps returned %', v; END IF;
  IF (SELECT array_agg(what ORDER BY what) FROM public.infer_e2e_writes) IS DISTINCT FROM ARRAY['end', 'start'] THEN
    RAISE EXCEPTION 'writes: %', (SELECT array_agg(what) FROM public.infer_e2e_writes);
  END IF;
  SELECT count(*) INTO n FROM allgres_private.outbound_calls o JOIN infer_e2e_run r USING (task_id)
  WHERE r.name = 'infer_e2e_two_steps' AND o.kind = 'infer' AND o.outcome = 'success'
    AND o.prompt_tokens = 120 AND o.completion_tokens = 30 AND o.cost_usd = 0.018;
  IF n <> 2 THEN RAISE EXCEPTION '% of 2 model steps have their cost', n; END IF;

  SELECT content->'result' INTO v FROM allgres_private.execution_logs l JOIN infer_e2e_run r USING (task_id)
  WHERE r.name = 'infer_e2e_slow_step' AND l.role = 'procedure';
  IF v->>'answer' IS DISTINCT FROM 'done' THEN RAISE EXCEPTION 'slow step returned %', v; END IF;

  SELECT content->'result' INTO v FROM allgres_private.execution_logs l JOIN infer_e2e_run r USING (task_id)
  WHERE r.name = 'infer_e2e_never_fits' AND l.role = 'procedure';
  SELECT count(*) INTO n FROM allgres_private.outbound_calls o JOIN infer_e2e_run r USING (task_id)
  WHERE r.name = 'infer_e2e_never_fits' AND o.kind = 'infer' AND o.outcome = 'failure';
  IF v->>'step_failed' NOT LIKE '%not one of%' OR n <> 3 THEN RAISE EXCEPTION 'never fits: % after % attempts', v, n; END IF;

  SELECT content INTO v FROM allgres_private.execution_logs l JOIN infer_e2e_run r USING (task_id)
  WHERE r.name = 'infer_e2e_drift' AND l.role = 'error' ORDER BY l.created_at LIMIT 1;
  SELECT count(*) INTO n FROM allgres_private.outbound_calls o JOIN infer_e2e_run r USING (task_id)
  WHERE r.name = 'infer_e2e_drift' AND o.kind = 'infer';
  IF v::text NOT LIKE '%more than 4 different inputs%' OR n <> 4 THEN RAISE EXCEPTION 'drift: % after % calls', v, n; END IF;

  SELECT content->'result' INTO v FROM allgres_private.execution_logs l JOIN infer_e2e_run r USING (task_id)
  WHERE r.name = 'infer_e2e_loop' AND l.role = 'procedure';
  IF jsonb_array_length(v) IS DISTINCT FROM 6 THEN RAISE EXCEPTION 'loop returned %', v; END IF;

  RAISE NOTICE 'procedure model steps: pause and resume, one set of writes, cost, slow model, refused answers, drift and loop passed';
END;
$result$;

-- A function that fails must not leave its 5-second timer behind: it used to
-- cancel, and so restart, the idle worker.
DO $broken$
DECLARE a uuid; t uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'infer_e2e';
  PERFORM allgres_public.fn_grant_permission(a, 'function', 'infer_e2e_broken');
  t := (allgres_public.fn_create_session(a, 'broken function')->>'task_id')::uuid;
  UPDATE allgres_private.tasks SET status = 'running' WHERE task_id = t;
  INSERT INTO allgres_private.function_calls (task_id, function_id, agent_id, args)
  SELECT t, function_id, a, '{}' FROM allgres_private.functions WHERE name = 'infer_e2e_broken';
END;
$broken$;
SELECT pg_sleep(7);
DO $alive$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM allgres_private.function_calls c JOIN allgres_private.functions f USING (function_id)
                 WHERE f.name = 'infer_e2e_broken' AND c.status = 'harvested') THEN
    RAISE EXCEPTION 'the failing function did not run';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM infer_e2e_worker w JOIN pg_stat_activity a USING (pid, backend_start)) THEN
    RAISE EXCEPTION 'the runtime worker restarted during the test';
  END IF;
END;
$alive$;

DROP TABLE public.infer_e2e_writes;
