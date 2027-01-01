\set ON_ERROR_STOP on

-- A schedule's work becomes a procedure without a person writing code
-- (docs/adaptive-execution.md, A4), through the real worker and the built-in
-- mock, which plays the creator, the agent and the model step:
--   * nobody asks the creator before a person starts it;
--   * a draft that writes breaks, leaves nothing behind, and is written again once;
--   * the right draft answers past runs, each at its own time, and a new one;
--   * after approval the schedule needs no turn of the agent;
--   * the agent's instructions change: it does the work again, until the
--     procedure is proven and approved once more (6.3);
--   * one run in twenty is the agent's, compared with the procedure's.
DROP TABLE IF EXISTS public.draft_e2e_sales;
CREATE TABLE public.draft_e2e_sales (day date, amount int);
INSERT INTO public.draft_e2e_sales SELECT current_date - i, 100 + i FROM generate_series(0, 8) i;
GRANT SELECT, INSERT ON public.draft_e2e_sales TO allgres_sandbox;

INSERT INTO allgres_private.llm_providers (name, kind, base_url, is_enabled, allow_private_network)
VALUES ('draft_e2e', 'openai_compat', 'http://127.0.0.1:8088/mock', true, true)
ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, is_enabled = true, allow_private_network = true;
INSERT INTO allgres_private.llm_model_prices (provider_id, model, input_price_per_1k, output_price_per_1k)
SELECT provider_id, 'draft-mock', 0.001, 0.001 FROM allgres_private.llm_providers WHERE name = 'draft_e2e' ON CONFLICT DO NOTHING;

-- What the mock creator answers comes from a line of the description, which only the creator is sent.
CREATE FUNCTION pg_temp.draft(p_body text) RETURNS text LANGUAGE sql AS $f$
  SELECT E'Sales of the day.\nMOCK_ACTION: ' || jsonb_build_object('action', 'draft_procedure', 'reason', 'sum, then a title', 'body', p_body,
    'steps', jsonb_build_array(jsonb_build_object('step', 'title', 'instructions', E'Write a title.\nMOCK_ACTION: A quiet day', 'answer_format', NULL)))::text
$f$;

DO $setup$
DECLARE a uuid; sc uuid; t uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'draft_e2e';
  IF a IS NULL THEN a := (allgres_public.fn_create_agent('draft_e2e')->>'agent_id')::uuid; END IF;
  PERFORM allgres_public.fn_set_policy(a, 'MOCK_SCRIPT: 100: A quiet day', NULL, NULL, '{"provider":"draft_e2e","model":"draft-mock"}'::jsonb);
  DELETE FROM allgres_private.schedules WHERE name = 'draft_e2e';
  sc := (allgres_public.fn_create_schedule('draft_e2e', a, 'Sum up the sales of the day', 86400, p_start_at => now() + interval '1 day')->>'schedule_id')::uuid;
  -- Eight days on which the agent did it, as the log keeps them.
  FOR i IN 1..8 LOOP
    t := (allgres_public.fn_create_session(a, 'Sum up the sales of the day', NULL, sc)->>'task_id')::uuid;
    PERFORM allgres_private.append_log(t, 1, 'assistant', to_jsonb(format('{"action":"final_answer","answer":"%s: A quiet day"}', 100 + i)));
    UPDATE allgres_private.tasks SET status = 'completed', created_at = now() - make_interval(days => i), updated_at = now() - make_interval(days => i),
      output = jsonb_build_object('answer', format('%s: A quiet day', 100 + i)) WHERE task_id = t;
  END LOOP;
  PERFORM allgres_public.fn_work_save(NULL, 'draft_e2e', pg_temp.draft($b$BEGIN
    INSERT INTO public.draft_e2e_sales VALUES (now(), 1);
    p_result := '{"answer":"done"}';
  END;$b$), sc);
END;
$setup$;

CREATE TEMP VIEW d AS SELECT x.*, allgres_private.draft_json(x.draft_id) AS j FROM allgres_private.procedure_drafts x JOIN allgres_private.work_kinds k USING (kind_id) WHERE k.name = 'draft_e2e';
CREATE FUNCTION pg_temp.wait_for(p_what text, p_sql text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v boolean;
BEGIN
  FOR i IN 1..400 LOOP
    EXECUTE p_sql INTO v;
    IF v THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
    PERFORM pg_stat_clear_snapshot();
  END LOOP;
  RAISE EXCEPTION 'not within 40 seconds: %; the draft is %', p_what, (SELECT j - 'body' FROM d);
END;
$f$;

DO $start$
BEGIN
  IF EXISTS (SELECT 1 FROM d) THEN RAISE EXCEPTION 'a draft nobody asked for'; END IF;
  PERFORM allgres_public.fn_work_draft_start(kind_id, 5, 1, '{"provider":"draft_e2e","model":"draft-mock"}') FROM allgres_private.work_kinds WHERE name = 'draft_e2e';
END;
$start$;
SELECT pg_temp.wait_for('the draft that writes fails twice', $$SELECT attempt = 2 AND j->>'state' = 'wrong' FROM d$$);
DO $wrong$
BEGIN
  IF (SELECT count(*) FROM public.draft_e2e_sales) <> 9 THEN RAISE EXCEPTION 'a draft wrote to the database'; END IF;
  IF EXISTS (SELECT 1 FROM d, jsonb_array_elements(j->'runs') r WHERE r->>'outcome' <> 'error' OR r->>'reason' NOT LIKE '%read-only%') THEN
    RAISE EXCEPTION 'the reason is lost: %', (SELECT j->'runs' FROM d);
  END IF;
  UPDATE allgres_private.work_kinds SET description = pg_temp.draft($b$DECLARE v_sum bigint; v_title jsonb;
  BEGIN
    SELECT sum(amount) INTO v_sum FROM public.draft_e2e_sales WHERE day = (p_args->>'scheduled_at')::timestamptz::date;
    IF v_sum IS NULL THEN p_result := '{"fallback":true,"reason":"no sales"}'; RETURN; END IF;
    v_title := allgres_private.fn_infer('title', to_jsonb(v_sum));
    p_result := jsonb_build_object('answer', v_sum || ': ' || (v_title #>> '{}'));
  END;$b$) WHERE name = 'draft_e2e';
  PERFORM allgres_public.fn_work_draft_revise(draft_id, 'It may not write.') FROM d;
END;
$wrong$;
SELECT pg_temp.wait_for('the past runs', $$SELECT j->>'state' = 'waiting' FROM d$$);
DO $past$
DECLARE v jsonb := (SELECT j FROM d);
BEGIN
  IF v->'counts' <> '{"proven":4,"right_shown":4,"wrong":0,"open":0,"handed_over":0,"busy":0}' THEN RAISE EXCEPTION 'past runs: %', v - 'body'; END IF;
  BEGIN
    PERFORM allgres_public.fn_work_draft_approve(draft_id) FROM d;
    RAISE EXCEPTION USING ERRCODE = 'Z0009', MESSAGE = 'approved before it was proven';
  EXCEPTION WHEN raise_exception THEN NULL; END;
  -- The model step really was asked, and it is the trial that pays.
  IF (v->>'spent_usd')::numeric <= 0 OR (v->'steps'->0->>'calls')::int < 1 THEN RAISE EXCEPTION 'no cost: %', v - 'body'; END IF;
  IF (SELECT spent_cost_usd FROM allgres_private.schedules WHERE name = 'draft_e2e') > 0 THEN RAISE EXCEPTION 'the schedule paid for the trial'; END IF;
  PERFORM allgres_public.fn_run_schedule_now(schedule_id) FROM allgres_private.schedules WHERE name = 'draft_e2e';
END;
$past$;
SELECT pg_temp.wait_for('a new run', $$SELECT j->>'state' = 'ready' FROM d$$);
DO $approve$
DECLARE v jsonb;
BEGIN
  IF (SELECT count(*) FROM allgres_private.work_results JOIN d USING (kind_id)) <> 9 THEN RAISE EXCEPTION 'trials are counted as work'; END IF;
  PERFORM allgres_public.fn_work_draft_approve(draft_id) FROM d;
  PERFORM allgres_public.fn_run_schedule_now(schedule_id) FROM allgres_private.schedules WHERE name = 'draft_e2e';
END;
$approve$;
SELECT pg_temp.wait_for('the procedure''s run', $$SELECT status = 'completed' FROM allgres_private.schedules s JOIN allgres_private.tasks t ON t.session_id = s.last_session_id WHERE s.name = 'draft_e2e'$$);
DO $done$
DECLARE t uuid; v text;
BEGIN
  SELECT task_id, output->>'answer' INTO t, v FROM allgres_private.schedules s JOIN allgres_private.tasks x ON x.session_id = s.last_session_id WHERE s.name = 'draft_e2e';
  IF v <> '100: A quiet day' THEN RAISE EXCEPTION 'wrong answer: %', v; END IF;
  IF (SELECT array_agg(kind) FROM allgres_private.outbound_calls WHERE task_id = t AND kind IN ('llm', 'infer')) <> ARRAY['infer'] THEN RAISE EXCEPTION 'the agent took a turn'; END IF;
END;
$done$;

-- Who took the turns of the schedule's last run, once it is done.
CREATE TEMP VIEW last_run AS SELECT t.task_id, t.status, t.output->>'answer' AS answer,
  (SELECT string_agg(DISTINCT kind, ',' ORDER BY kind) FROM allgres_private.outbound_calls o WHERE o.task_id = t.task_id AND kind IN ('llm', 'infer')) AS asked
  FROM allgres_private.schedules s JOIN allgres_private.tasks t ON t.session_id = s.last_session_id WHERE s.name = 'draft_e2e';
SELECT allgres_public.fn_set_policy(agent_id, E'Be brief.\nMOCK_SCRIPT: 100: A quiet day') FROM allgres_private.agents WHERE name = 'draft_e2e';
SELECT allgres_public.fn_run_schedule_now(schedule_id) FROM allgres_private.schedules WHERE name = 'draft_e2e';
SELECT pg_temp.wait_for('the agent''s run', $$SELECT status = 'completed' FROM last_run$$);
DO $changed$
BEGIN
  IF (SELECT asked FROM last_run) IS DISTINCT FROM 'llm' OR (SELECT j->>'state' || (j->>'changed') FROM d) IS DISTINCT FROM 'changed["instructions"]' THEN RAISE EXCEPTION 'the procedure went on: %, %', (SELECT asked FROM last_run), (SELECT j->'changed' FROM d); END IF;
  PERFORM allgres_public.fn_work_draft_retry(draft_id, 3, 1) FROM d;
END;
$changed$;
-- Of all the runs so far only this last one was done under the new instructions.
SELECT pg_temp.wait_for('one run proven again', $$SELECT j->>'state' = 'waiting' AND j->'counts'->>'proven' = '1' AND jsonb_array_length(j->'runs') = 1 FROM d$$);
SELECT allgres_public.fn_run_schedule_now(schedule_id) FROM allgres_private.schedules, generate_series(1, 2) WHERE name = 'draft_e2e';
SELECT pg_temp.wait_for('three runs proven again', $$SELECT j->>'state' = 'ready' FROM d$$);
SELECT allgres_public.fn_work_draft_approve(draft_id) FROM d;
UPDATE allgres_private.policies SET max_concurrent_tasks = 30 WHERE agent_id = (SELECT agent_id FROM allgres_private.agents WHERE name = 'draft_e2e');
CREATE TEMP TABLE before AS SELECT count(*) AS n FROM allgres_private.work_results JOIN d USING (kind_id);
SELECT allgres_public.fn_run_schedule_now(schedule_id) FROM allgres_private.schedules, generate_series(1, 19) WHERE name = 'draft_e2e';
SELECT pg_temp.wait_for('nineteen runs', $$SELECT count(*) = (SELECT n + 19 FROM before) FROM allgres_private.work_results JOIN d USING (kind_id)$$);
SELECT allgres_public.fn_run_schedule_now(schedule_id) FROM allgres_private.schedules WHERE name = 'draft_e2e';
SELECT pg_temp.wait_for('the sample', $$SELECT EXISTS (SELECT 1 FROM d, jsonb_array_elements(j->'runs') r WHERE (r->>'sample')::boolean AND r->>'outcome' = 'right')$$);
DO $sample$
BEGIN
  IF (SELECT asked FROM last_run) IS DISTINCT FROM 'llm' OR (SELECT j->>'state' FROM d) <> 'approved' THEN RAISE EXCEPTION 'the twentieth was not the agent''s: %', (SELECT asked FROM last_run); END IF;
  -- The nineteen were the procedure's, and the comparison is no result of its own.
  IF (SELECT count(*) FROM allgres_private.work_results JOIN d USING (kind_id)) <> (SELECT n + 20 FROM before) THEN RAISE EXCEPTION 'the sample was counted twice'; END IF;
  IF (SELECT count(*) FROM allgres_private.work_results w JOIN d USING (kind_id) JOIN allgres_private.procedure_calls c USING (task_id) WHERE c.direct AND c.error IS NULL) <> 20 THEN RAISE EXCEPTION 'the procedure did not do the others'; END IF;
END;
$sample$;
DELETE FROM allgres_private.schedules WHERE name = 'draft_e2e';
\echo procedure drafts e2e passed
