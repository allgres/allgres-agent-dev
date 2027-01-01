\set ON_ERROR_STOP on

-- A schedule that runs a procedure (docs/adaptive-execution.md, 4.4), through
-- the real worker and the built-in mock model:
--   * a known case: the procedure does it, no agent turn is spent;
--   * an unknown case ({"fallback": true}) and an error: the writes are undone
--     and the agent finishes the same task, knowing why;
--   * the same from an agent's own run_procedure;
--   * the schedule also fires by itself, with the time it was due.
DELETE FROM allgres_private.schedules WHERE name LIKE 'sched_e2e_%';
DELETE FROM allgres_private.outbound_calls WHERE procedure_id IN
  (SELECT procedure_id FROM allgres_private.procedures WHERE name = 'sched_e2e_proc');
DELETE FROM allgres_private.procedures WHERE name = 'sched_e2e_proc';

DROP TABLE IF EXISTS public.sched_e2e_writes;
CREATE TABLE public.sched_e2e_writes (region text, due text);
GRANT INSERT ON public.sched_e2e_writes TO allgres_sandbox;

INSERT INTO allgres_private.llm_providers (name, kind, base_url, is_enabled, allow_private_network)
VALUES ('sched_e2e', 'openai_compat', 'http://127.0.0.1:8088/mock', true, true)
ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, is_enabled = true, allow_private_network = true;

DO $setup$
DECLARE a uuid; p uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'sched_e2e';
  IF a IS NULL THEN a := (allgres_public.fn_create_agent('sched_e2e')->>'agent_id')::uuid; END IF;
  PERFORM allgres_public.fn_set_policy(a, NULL, NULL, NULL, '{"provider":"sched_e2e","model":"allgres-mock"}'::jsonb);
  UPDATE allgres_private.policies SET max_concurrent_tasks = 20 WHERE agent_id = a;
  p := (allgres_public.fn_create_procedure('sched_e2e_proc', 'daily report', $b$
    DECLARE v_title jsonb;
    BEGIN
      INSERT INTO public.sched_e2e_writes VALUES (p_args->>'region', p_args->>'scheduled_at');
      v_title := allgres_private.fn_infer('title', p_args->'region');
      IF p_args->>'region' = 'mars' THEN
        p_result := jsonb_build_object('fallback', true, 'reason', 'unknown region mars');
        RETURN;
      ELSIF p_args->>'region' = 'zero' THEN
        PERFORM 1 / 0;
      END IF;
      p_result := jsonb_build_object('answer', (v_title #>> '{}') || ' for ' || (p_args->>'region'));
    END$b$)->>'procedure_id')::uuid;
  PERFORM allgres_public.fn_set_procedure_step(p, 'title', E'Write a title.\nMOCK_ACTION: Report');
  PERFORM allgres_public.fn_grant_permission(a, 'procedure', 'sched_e2e_proc');
END;
$setup$;

DO $wait$
BEGIN
  FOR i IN 1..300 LOOP
    IF (SELECT build_status FROM allgres_private.procedures WHERE name = 'sched_e2e_proc') = 'built' THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'procedure not built: %', (SELECT build_error FROM allgres_private.procedures WHERE name = 'sched_e2e_proc');
END;
$wait$;

CREATE TEMP TABLE sched_e2e_run (region text, session_id uuid);
DO $fire$
DECLARE a uuid; p uuid; v_sched uuid; r text; t uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'sched_e2e';
  SELECT procedure_id INTO p FROM allgres_private.procedures WHERE name = 'sched_e2e_proc';
  FOREACH r IN ARRAY ARRAY['seoul', 'mars', 'zero'] LOOP
    v_sched := (allgres_public.fn_create_schedule('sched_e2e_' || r, a, 'report for ' || r, 3600, 1, NULL, now() + interval '1 day', NULL,
      p, jsonb_build_object('region', r))->>'schedule_id')::uuid;
    INSERT INTO sched_e2e_run VALUES (r, (allgres_public.fn_run_schedule_now(v_sched)->>'session_id')::uuid);
  END LOOP;
  -- Due by itself, a minute ago.
  PERFORM allgres_public.fn_create_schedule('sched_e2e_due', a, 'report', 3600, 1, NULL, '2026-01-02 03:04:05+00', NULL, p, '{"region":"busan"}');
  -- An agent's own run_procedure of the unknown case.
  t := (allgres_public.fn_create_session(a, 'run it yourself')->>'task_id')::uuid;
  UPDATE allgres_private.tasks SET status = 'running' WHERE task_id = t;
  INSERT INTO allgres_private.procedure_calls (task_id, procedure_id, agent_id, args) VALUES (t, p, a, '{"region":"mars"}');
  INSERT INTO sched_e2e_run SELECT 'own', session_id FROM allgres_private.tasks WHERE task_id = t;
END;
$fire$;

DO $done$
BEGIN
  FOR i IN 1..300 LOOP
    IF NOT EXISTS (SELECT 1 FROM sched_e2e_run r JOIN allgres_private.sessions s USING (session_id) WHERE s.status = 'open')
       AND (SELECT s.status FROM allgres_private.schedules c JOIN allgres_private.sessions s ON s.session_id = c.last_session_id
            WHERE c.name = 'sched_e2e_due') IS NOT DISTINCT FROM 'completed' THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'not finished in 30 seconds: %', (SELECT string_agg(r.region || '=' || s.status, ', ') FROM sched_e2e_run r JOIN allgres_private.sessions s USING (session_id));
END;
$done$;

DO $result$
DECLARE r record; v jsonb;
BEGIN
  FOR r IN
    SELECT x.region, s.status, s.final_answer, t.task_id,
      (SELECT count(*) FROM allgres_private.outbound_calls o WHERE o.task_id = t.task_id AND o.kind = 'llm') AS turns,
      (SELECT string_agg(o.request_body::text, ' ') FROM allgres_private.outbound_calls o WHERE o.task_id = t.task_id AND o.kind = 'llm') AS asked
    FROM sched_e2e_run x JOIN allgres_private.sessions s USING (session_id) JOIN allgres_private.tasks t USING (session_id)
  LOOP
    IF r.status <> 'completed' THEN RAISE EXCEPTION '% ended as %', r.region, r.status; END IF;
    IF r.region = 'seoul' THEN
      IF r.final_answer IS DISTINCT FROM 'Report for seoul' OR r.turns <> 0 THEN
        RAISE EXCEPTION 'seoul: answer "%", % agent turns', r.final_answer, r.turns;
      END IF;
    ELSIF r.turns <> 1 OR r.final_answer IS DISTINCT FROM 'Allgres mock runtime OK'
       OR r.asked NOT LIKE (CASE r.region WHEN 'zero' THEN '%division by zero%' ELSE '%unknown region mars%' END)
       OR (r.region <> 'own' AND (r.asked NOT LIKE '%step_answers%Report%' OR r.asked NOT LIKE '%report for %')) THEN
      RAISE EXCEPTION '%: answer "%", % agent turns, asked %', r.region, r.final_answer, r.turns, r.asked;
    END IF;
  END LOOP;
  SELECT jsonb_object_agg(region, due) INTO v FROM public.sched_e2e_writes;
  IF (SELECT count(*) FROM public.sched_e2e_writes) <> 2 OR NOT v ?& ARRAY['seoul', 'busan']
     OR (v->>'busan')::timestamptz <> '2026-01-02 03:04:05+00' THEN
    RAISE EXCEPTION 'writes: %', v;
  END IF;
  RAISE NOTICE 'scheduled procedures: known case, unknown case, error, own run and due time passed';
END;
$result$;

DELETE FROM allgres_private.schedules WHERE name LIKE 'sched_e2e_%';
DROP TABLE public.sched_e2e_writes;
