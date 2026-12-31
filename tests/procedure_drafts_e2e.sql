\set ON_ERROR_STOP on

-- A schedule's work becomes a procedure without a person writing code
-- (docs/adaptive-execution.md, A4), through the real worker and the built-in
-- mock, which plays the creator, the agent and the model step:
--   * nobody asks the creator before a person starts it;
--   * a draft that writes breaks, leaves nothing behind, and is written again once;
--   * the right draft answers past runs, each at its own time, and a new one;
--   * after approval the schedule needs no turn of the agent.
DROP TABLE IF EXISTS public.draft_e2e_sales;
CREATE TABLE public.draft_e2e_sales (day date, amount int);
INSERT INTO public.draft_e2e_sales SELECT current_date - i, 100 + i FROM generate_series(0, 8) i;
GRANT SELECT, INSERT ON public.draft_e2e_sales TO sandbox;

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
  -- What the agent would say is now something else, so that it shows who answers.
  PERFORM allgres_public.fn_set_policy(agent_id, 'MOCK_SCRIPT: the agent was here') FROM allgres_private.agents WHERE name = 'draft_e2e';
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
DELETE FROM allgres_private.schedules WHERE name = 'draft_e2e';
\echo procedure drafts e2e passed
