\set ON_ERROR_STOP on

-- Kinds of work (docs/adaptive-execution.md, A1) through the real worker and the
-- built-in mock model: a finished run is judged by the check function, which
-- runs as the run's own agent, sees the data that agent sees, and cannot write.
DELETE FROM allgres_private.schedules WHERE name = 'work_e2e';
DROP TABLE IF EXISTS public.work_e2e_facts;
CREATE TABLE public.work_e2e_facts (word text);
INSERT INTO public.work_e2e_facts VALUES ('Allgres mock');
GRANT SELECT, INSERT ON public.work_e2e_facts TO allgres_sandbox;

INSERT INTO allgres_private.llm_providers (name, kind, base_url, is_enabled, allow_private_network)
VALUES ('work_e2e', 'openai_compat', 'http://127.0.0.1:8088/mock', true, true)
ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, is_enabled = true, allow_private_network = true;

DO $setup$
DECLARE a uuid; f record;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'work_e2e';
  IF a IS NULL THEN a := (allgres_public.fn_create_agent('work_e2e')->>'agent_id')::uuid; END IF;
  PERFORM allgres_public.fn_set_policy(a, NULL, NULL, NULL, '{"provider":"work_e2e","model":"allgres-mock"}'::jsonb);
  FOR f IN SELECT * FROM (VALUES
    ('work_e2e_right', $b$BEGIN RETURN jsonb_build_object('pass', EXISTS (SELECT 1 FROM public.work_e2e_facts WHERE position(word IN p_args->>'answer') > 0)
       AND p_args->>'goal' = 'work e2e' AND current_user LIKE 'allgres_agent_%', 'reason', current_user); END;$b$),
    ('work_e2e_wrong', $b$BEGIN RETURN '{"pass":false,"reason":"not what was asked"}'; END;$b$),
    ('work_e2e_writes', $b$BEGIN INSERT INTO public.work_e2e_facts VALUES ('x'); RETURN '{"pass":true}'; END;$b$),
    ('work_e2e_slow', $b$BEGIN PERFORM pg_sleep(60); RETURN '{"pass":true}'; END;$b$)) x(name, body)
  LOOP
    IF NOT EXISTS (SELECT 1 FROM allgres_private.functions WHERE name = f.name) THEN
      PERFORM allgres_public.fn_create_function(f.name, 'a check', 'plpgsql', '{}'::jsonb, f.body);
    END IF;
  END LOOP;
  PERFORM allgres_public.fn_create_schedule('work_e2e', a, 'work e2e', 86400, p_start_at => now() + interval '1 day');
END;
$setup$;

DO $wait$
BEGIN
  FOR i IN 1..300 LOOP
    IF (SELECT bool_and(build_status = 'built') FROM allgres_private.functions WHERE name LIKE 'work_e2e_%') THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
  END LOOP;
  RAISE EXCEPTION 'functions not built';
END;
$wait$;

CREATE TEMP TABLE work_e2e_run (fn text, want text, reason text, task_id uuid);
INSERT INTO work_e2e_run VALUES ('work_e2e_right', 'pass', 'allgres_agent_%'), ('work_e2e_wrong', 'fail', 'not what was asked'),
  ('work_e2e_writes', 'unknown', '%read-only%'), ('work_e2e_slow', 'unknown', '%timeout%');
SELECT allgres_public.fn_work_save(NULL, 'work e2e', '', (SELECT schedule_id FROM allgres_private.schedules WHERE name = 'work_e2e')) \gset

CREATE PROCEDURE pg_temp.go() LANGUAGE plpgsql AS $go$
DECLARE r record; k uuid; t uuid; v_got text; v_why text;
BEGIN
  SELECT kind_id INTO k FROM allgres_private.work_kinds WHERE name = 'work e2e';
  FOR r IN SELECT * FROM work_e2e_run LOOP
    -- What an earlier function said is cleared when another is chosen, so each is read in turn.
    PERFORM allgres_public.fn_work_save(k, 'work e2e', '', NULL, NULL, NULL,
      (SELECT function_id FROM allgres_private.functions WHERE name = r.fn));
    t := (allgres_public.fn_run_schedule_now((SELECT schedule_id FROM allgres_private.schedules WHERE name = 'work_e2e'))->>'task_id')::uuid;
    COMMIT;
    FOR i IN 1..300 LOOP
      SELECT allgres_private.work_verdict(w), check_reason INTO v_got, v_why FROM allgres_private.work_results w WHERE task_id = t;
      EXIT WHEN v_got <> 'checking';
      COMMIT;
      PERFORM pg_sleep(0.1);
    END LOOP;
    IF v_got IS DISTINCT FROM r.want OR v_why NOT LIKE r.reason THEN
      RAISE EXCEPTION '%: % (%), expected %', r.fn, v_got, v_why, r.want;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM public.work_e2e_facts) <> 1 THEN RAISE EXCEPTION 'a check wrote to the database'; END IF;
  RAISE NOTICE 'kinds of work: right, wrong, a check that writes and one that hangs passed';
END;
$go$;
CALL pg_temp.go();
SELECT allgres_public.fn_work_delete(kind_id) FROM allgres_private.work_kinds WHERE name = 'work e2e';
