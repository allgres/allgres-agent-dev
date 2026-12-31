-- Kinds of work: what a repeating piece of work is, whether its results are
-- right, and which of its steps could be code (docs/adaptive-execution.md, A1).
--
-- A kind is one schedule, or one agent that does one thing. Registering it
-- changes nothing about how the work runs. Each finished run gets a verdict:
-- the answer's format, a check function, and a person's word. From the runs
-- that were not wrong, work_shape() reads which steps are always the same.

CREATE TABLE allgres_private.work_kinds (
  kind_id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name              text NOT NULL UNIQUE CHECK (btrim(name) <> '' AND length(name) <= 120),
  description       text NOT NULL DEFAULT '' CHECK (length(description) <= 2000),
  -- Exactly one of the two: whose runs belong to it.
  schedule_id       uuid UNIQUE REFERENCES allgres_private.schedules(schedule_id) ON DELETE CASCADE,
  agent_id          uuid UNIQUE REFERENCES allgres_private.agents(agent_id) ON DELETE CASCADE,
  -- Same shape as a procedure step's (sql/procedure_infer.sql).
  answer_format     jsonb,
  -- A PL/pgSQL function that is given the goal and the answer and returns
  -- {"pass": true|false, "reason": "..."}.
  check_function_id uuid REFERENCES allgres_private.functions(function_id) ON DELETE SET NULL,
  is_active         boolean NOT NULL DEFAULT true,
  -- A cheaper model that did this work right every time, since when, and what it
  -- was proven under; what was last taken off again (sql/work_trials.sql).
  assigned          jsonb,
  assigned_at       timestamptz,
  assigned_basis    jsonb,
  slipped           jsonb,
  created_at        timestamptz NOT NULL DEFAULT now(),
  updated_at        timestamptz NOT NULL DEFAULT now(),
  CHECK (num_nonnulls(schedule_id, agent_id) = 1)
);

-- One finished run of a kind.
CREATE TABLE allgres_private.work_results (
  kind_id        uuid NOT NULL REFERENCES allgres_private.work_kinds(kind_id) ON DELETE CASCADE,
  task_id        uuid NOT NULL REFERENCES allgres_private.tasks(task_id) ON DELETE CASCADE,
  finished_at    timestamptz NOT NULL DEFAULT now(),
  finished_ok    boolean NOT NULL,
  -- What does not fit the format; NULL when it fits or there is no format.
  format_issue   text,
  -- 'none': there was no check function when the run finished. An older run is
  -- never checked later: the data it was about may have changed since.
  check_status   text NOT NULL DEFAULT 'none' CHECK (check_status IN ('none', 'queued', 'in_flight', 'done')),
  check_pass     boolean,
  check_reason   text,
  check_at       timestamptz,
  -- What work_task_steps() read from its log, once: a page must not read it all again.
  steps          jsonb NOT NULL DEFAULT '[]'::jsonb,
  person_correct boolean,
  -- The right answer a person gave, kept as a case to try models on (A3).
  expected       text,
  person_user_id uuid REFERENCES allgres_private.users(user_id) ON DELETE SET NULL,
  person_at      timestamptz,
  -- How the assigned model did: NULL when it was not at work. false: the agent's
  -- own model finished the run, or no one did.
  assigned_ok    boolean,
  -- Every tenth of its answers that nothing else checks is put to a person.
  ask_person     boolean NOT NULL DEFAULT false,
  PRIMARY KEY (kind_id, task_id)
);
CREATE INDEX work_results_recent_idx ON allgres_private.work_results (kind_id, finished_at DESC);
CREATE INDEX work_results_queue_idx ON allgres_private.work_results (finished_at) WHERE check_status IN ('queued', 'in_flight');

INSERT INTO allgres_private.decision_points (point_key, version, instructions, criteria, state_fields, risk_level)
VALUES ('work_result', 1, 'Decide whether the answer to this piece of work is right.',
  jsonb_build_object('right', 'The answer does what the goal asks and is correct.',
                     'wrong', 'The answer is incorrect, incomplete, or not what the goal asks for.'),
  ARRAY['work', 'goal', 'answer'], 'low');
INSERT INTO allgres_private.decision_point_meta (point_key, category, title, description)
VALUES ('work_result', 'Work', 'Is the result right?', 'A person marks a finished run of a kind of work right or wrong.');

-- A person's word stands above every check. A right format alone proves
-- nothing, so such a run stays 'unjudged'; so does one whose check could not
-- tell ('unknown'), and neither counts in the pass rate.
CREATE FUNCTION allgres_private.work_verdict(r allgres_private.work_results)
RETURNS text LANGUAGE sql IMMUTABLE AS $fn$
  SELECT CASE
    WHEN r.person_correct IS NOT NULL THEN CASE WHEN r.person_correct THEN 'pass' ELSE 'fail' END
    WHEN NOT r.finished_ok OR r.format_issue IS NOT NULL THEN 'fail'
    WHEN r.check_status IN ('queued', 'in_flight') THEN 'checking'
    WHEN r.check_status = 'done' THEN CASE WHEN r.check_pass IS NULL THEN 'unknown' WHEN r.check_pass THEN 'pass' ELSE 'fail' END
    ELSE 'unjudged' END
$fn$;

-- Which kind a task is a run of. A schedule's run is the first task of the
-- session it started. An agent's are its other tasks, delegated ones included,
-- but not what a person says in a chat or a room, nor what another registered
-- schedule runs.
CREATE FUNCTION allgres_private.work_kind_of(t allgres_private.tasks)
RETURNS uuid LANGUAGE plpgsql STABLE SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_kind uuid; v_schedule uuid;
BEGIN
  -- A run of a draft procedure or of a model being tried is a trial, not work.
  IF EXISTS (SELECT 1 FROM procedure_draft_tasks WHERE task_id = t.task_id) OR is_model_trial(t.task_id) THEN RETURN NULL; END IF;
  SELECT schedule_id INTO v_schedule FROM sessions WHERE session_id = t.session_id;
  IF t.parent_task_id IS NULL AND v_schedule IS NOT NULL THEN
    SELECT kind_id INTO v_kind FROM work_kinds WHERE schedule_id = v_schedule AND is_active;
    IF FOUND THEN
      IF EXISTS (SELECT 1 FROM tasks x WHERE x.session_id = t.session_id AND x.parent_task_id IS NULL
                 AND (x.created_at, x.task_id) < (t.created_at, t.task_id)) THEN RETURN NULL; END IF;
      RETURN v_kind;
    END IF;
  END IF;
  SELECT kind_id INTO v_kind FROM work_kinds WHERE agent_id = t.agent_id AND is_active;
  IF v_kind IS NULL THEN RETURN NULL; END IF;
  IF t.parent_task_id IS NULL AND (
       EXISTS (SELECT 1 FROM conversations WHERE session_id = t.session_id)
       OR EXISTS (SELECT 1 FROM user_agent_chat_sessions WHERE session_id = t.session_id)
       OR EXISTS (SELECT 1 FROM user_project_chat_sessions WHERE session_id = t.session_id)
       OR EXISTS (SELECT 1 FROM room_turns WHERE task_id = t.task_id)) THEN
    RETURN NULL;
  END IF;
  RETURN v_kind;
END;
$fn$;

CREATE FUNCTION allgres_private.work_format_issue(p_format jsonb, p_output jsonb)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT CASE WHEN p_format IS NULL THEN NULL ELSE infer_read_answer(p_format, p_output->>'answer')->>'issue' END
$fn$;

-- p_new: the run finished just now, so the check function may judge it.
CREATE FUNCTION allgres_private.record_work_result(p_kind uuid, t allgres_private.tasks, p_new boolean)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE k work_kinds%ROWTYPE; v_ok boolean := t.status = 'completed'; v_issue text;
BEGIN
  SELECT * INTO STRICT k FROM work_kinds WHERE kind_id = p_kind;
  IF v_ok THEN v_issue := work_format_issue(k.answer_format, t.output); END IF;
  INSERT INTO work_results (kind_id, task_id, finished_at, finished_ok, format_issue, steps, check_status)
  VALUES (p_kind, t.task_id, t.updated_at, v_ok, v_issue,
    CASE WHEN v_ok THEN COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY s.n) FROM work_task_steps(t.task_id) s), '[]'::jsonb) ELSE '[]'::jsonb END,
    CASE WHEN p_new AND v_ok AND v_issue IS NULL AND k.check_function_id IS NOT NULL THEN 'queued' ELSE 'none' END)
  -- The same task finished again with another answer: judge that one.
  ON CONFLICT (kind_id, task_id) DO UPDATE SET finished_at = EXCLUDED.finished_at, finished_ok = EXCLUDED.finished_ok,
    format_issue = EXCLUDED.format_issue, steps = EXCLUDED.steps, check_status = EXCLUDED.check_status, check_pass = NULL, check_reason = NULL,
    check_at = NULL, assigned_ok = NULL, ask_person = false, person_correct = NULL, expected = NULL, person_user_id = NULL, person_at = NULL;
  -- A draft procedure or another model is being tried: let it do the same work, to compare.
  IF p_new THEN
    PERFORM record_assigned_run(p_kind, t.task_id);
    PERFORM add_draft_run(p_kind, t.task_id);
    PERFORM add_work_trial_run(p_kind, t.task_id);
  END IF;
END;
$fn$;

CREATE FUNCTION allgres_private.work_task_finished()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_kind uuid;
BEGIN
  IF trial_task_finished(NEW) THEN RETURN NULL; END IF;
  IF NOT EXISTS (SELECT 1 FROM work_kinds WHERE is_active) THEN RETURN NULL; END IF;
  -- Judging a run must never stop the run from finishing.
  BEGIN
    v_kind := work_kind_of(NEW);
    IF v_kind IS NOT NULL THEN PERFORM record_work_result(v_kind, NEW, true); END IF;
  EXCEPTION WHEN OTHERS THEN
    PERFORM audit('work.record_failed', jsonb_build_object('task_id', NEW.task_id, 'error', left(SQLERRM, 300)));
  END;
  RETURN NULL;
END;
$fn$;
CREATE TRIGGER work_task_finished_trg AFTER UPDATE OF status ON allgres_private.tasks
  FOR EACH ROW WHEN (NEW.status IN ('completed', 'failed') AND OLD.status IS DISTINCT FROM NEW.status)
  EXECUTE FUNCTION allgres_private.work_task_finished();

-- ---------------------------------------------------------------------------
-- The check function, run by the worker (src/function_exec.rs) as the run's own
-- agent in a read-only transaction: it sees the data that agent sees, and can
-- change nothing.
-- ---------------------------------------------------------------------------

CREATE FUNCTION allgres_public.fn_claim_work_checks(p_limit int DEFAULT 4)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE r record; v_out jsonb := '[]'::jsonb;
BEGIN
  -- The worker stopped in the middle of these.
  UPDATE work_results SET check_status = 'done', check_reason = 'the check did not finish', check_at = now()
  WHERE check_status = 'in_flight' AND check_at < now() - interval '90 seconds';
  FOR r IN
    SELECT w.kind_id, w.task_id, w.finished_at, t.input, t.output, a.pg_role, f.sql_ident,
           f.is_active AND f.build_status = 'built' AS usable, f.build_status IN ('pending', 'building') AS building
    FROM work_results w JOIN work_kinds k USING (kind_id) JOIN tasks t USING (task_id)
    JOIN agents a ON a.agent_id = t.agent_id LEFT JOIN functions f ON f.function_id = k.check_function_id
    WHERE w.check_status = 'queued' AND k.is_active ORDER BY w.finished_at
    FOR UPDATE OF w SKIP LOCKED LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 4), 16))
  LOOP
    IF r.building THEN CONTINUE; END IF;
    IF NOT COALESCE(r.usable, false) THEN
      UPDATE work_results SET check_status = 'done', check_reason = 'the check function cannot run', check_at = now()
      WHERE kind_id = r.kind_id AND task_id = r.task_id;
      CONTINUE;
    END IF;
    UPDATE work_results SET check_status = 'in_flight', check_at = now() WHERE kind_id = r.kind_id AND task_id = r.task_id;
    v_out := v_out || jsonb_build_object('ref', jsonb_build_object('kind_id', r.kind_id, 'task_id', r.task_id), 'sql_ident', r.sql_ident, 'pg_role', r.pg_role,
      'args', jsonb_build_object('goal', r.input->>'goal', 'answer', r.output->>'answer', 'result', r.output->'result', 'finished_at', r.finished_at));
  END LOOP;
  RETURN jsonb_build_object('checks', v_out || claim_step_checks(p_limit) || claim_draft_checks(p_limit) || claim_model_checks(p_limit));
END;
$fn$;

-- p_ref: which check this was, as fn_claim_work_checks gave it: a finished run,
-- a model step's answer in a running procedure, one answer of a trial, a run
-- of a draft procedure, or an answer of an assigned or tried model.
CREATE FUNCTION allgres_public.fn_complete_work_check(p_ref jsonb, p_result jsonb, p_error text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE
  v_told boolean := p_error IS NULL AND jsonb_typeof(p_result->'pass') = 'boolean';
  v_pass boolean := CASE WHEN v_told THEN (p_result->>'pass')::boolean END;
  v_reason text := left(CASE WHEN v_told THEN p_result->>'reason'
    ELSE COALESCE(p_error, 'the function did not return {"pass": true or false}') END, 1000);
BEGIN
  IF p_ref ? 'wait_id' THEN
    PERFORM complete_infer_check((p_ref->>'wait_id')::uuid, v_pass, v_reason);
  ELSIF p_ref ? 'answer_id' THEN
    PERFORM complete_trial_check((p_ref->>'answer_id')::uuid, v_pass, v_reason);
  ELSIF p_ref ? 'draft_trial' THEN
    PERFORM complete_draft_check((p_ref->>'draft_trial')::uuid, v_pass, v_reason);
  ELSIF p_ref ?| '{held_task,model_trial}' THEN
    PERFORM complete_model_check(p_ref, v_pass, v_reason);
  ELSE
    UPDATE work_results SET check_status = 'done', check_at = now(), check_pass = v_pass, check_reason = v_reason
    WHERE kind_id = (p_ref->>'kind_id')::uuid AND task_id = (p_ref->>'task_id')::uuid AND check_status = 'in_flight';
  END IF;
END;
$fn$;

-- ---------------------------------------------------------------------------
-- What the runs look like
-- ---------------------------------------------------------------------------

-- The actions of one run, in order, without the ones that ended in an error (a
-- model that misspoke and tried again). in_results: every value in it was in an
-- earlier result; in_known: or in the goal.
CREATE FUNCTION allgres_private.work_task_steps(p_task uuid)
RETURNS TABLE (n int, act text, target text, shape text, in_known boolean, in_results boolean, answer text)
LANGUAGE plpgsql STABLE SET search_path = allgres_private, pg_temp AS $fn$
DECLARE l record; j jsonb; v_goal text; v_results text := ''; v_values text[]; v_pending boolean := false; v_args jsonb;
BEGIN
  SELECT input->>'goal' INTO v_goal FROM tasks WHERE task_id = p_task;
  n := 0;
  FOR l IN SELECT role, content FROM execution_logs WHERE task_id = p_task ORDER BY step_number, created_at LOOP
    IF l.role = 'error' THEN v_pending := false; CONTINUE; END IF;
    IF v_pending THEN n := n + 1; v_pending := false; RETURN NEXT; END IF;
    IF l.role IN ('function', 'procedure') THEN v_results := left(v_results || ' ' || l.content::text, 200000); END IF;
    IF l.role <> 'assistant' THEN CONTINUE; END IF;
    j := extract_first_json(l.content #>> '{}');
    act := j->>'action';
    IF act IS NULL THEN CONTINUE; END IF;
    target := CASE act WHEN 'call_function' THEN j->>'function' WHEN 'run_procedure' THEN j->>'procedure'
      WHEN 'delegate' THEN j->>'agent_name' END;
    answer := NULL; shape := NULL;
    IF act = 'final_answer' THEN
      answer := COALESCE(NULLIF(j->>'answer', ''), NULLIF(j->>'content', ''), j->>'final_answer');
      v_args := extract_first_json(answer);
      IF jsonb_typeof(v_args) IS DISTINCT FROM 'object' AND jsonb_typeof(v_args) IS DISTINCT FROM 'array' THEN v_args := to_jsonb(btrim(answer)); END IF;
    ELSIF act = 'execute_sql' THEN
      shape := md5(btrim(regexp_replace(regexp_replace(regexp_replace(lower(j->>'sql'), '''[^'']*''', '?', 'g'),
        '\m[0-9]+(\.[0-9]+)?\M', '?', 'g'), '[\s;]+', ' ', 'g')));
      v_args := NULL;
    ELSE
      v_args := COALESCE(j->'args', j - 'action');
      shape := md5(v_args::text);
    END IF;
    SELECT array_agg(x #>> '{}') INTO v_values FROM jsonb_path_query(v_args, 'lax $.**') x
      WHERE jsonb_typeof(x) IN ('string', 'number') AND x #>> '{}' <> '';
    in_results := v_values IS NOT NULL AND NOT EXISTS (SELECT 1 FROM unnest(v_values) x WHERE position(x IN v_results) = 0);
    in_known := v_values IS NULL OR NOT EXISTS (SELECT 1 FROM unnest(v_values) x WHERE position(x IN v_results || ' ' || COALESCE(v_goal, '')) = 0);
    answer := left(answer, 200);
    v_pending := true;
  END LOOP;
  IF v_pending THEN n := n + 1; RETURN NEXT; END IF;
END;
$fn$;

-- A first guess from the last 30 finished runs that were not wrong. Nothing is
-- decided by it: that takes a trial (A3, A4). "class" of the whole:
--   few        fewer than 5 runs to compare
--   procedure  a procedure does it already
--   varies     under 90% of the runs take the same steps in the same order
--   code       the same steps, and every one follows from what came before
--   mixed      the same steps, some of which read, judge or write
--   agent      the same steps, some of which only an agent can take so far
CREATE FUNCTION allgres_private.work_shape(p_kind uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = allgres_private, pg_temp AS $fn$
DECLARE
  v_tasks uuid[]; v_n int; v_direct int; v_all jsonb; v_seq text; v_same int; v_orders int; v_steps jsonb; v_calls numeric; v_class text;
BEGIN
  SELECT array_agg(task_id) INTO v_tasks FROM (
    SELECT w.task_id FROM work_results w WHERE w.kind_id = p_kind AND w.finished_ok AND work_verdict(w) <> 'fail'
    ORDER BY w.finished_at DESC LIMIT 30) x;
  v_n := COALESCE(cardinality(v_tasks), 0);
  IF v_n < 5 THEN RETURN jsonb_build_object('class', 'few', 'runs', v_n); END IF;
  SELECT round(avg(c), 1) INTO v_calls FROM (
    SELECT (SELECT count(*) FROM outbound_calls o WHERE o.task_id = x AND o.kind IN ('llm', 'infer')) AS c FROM unnest(v_tasks) x) y;

  -- Runs a procedure finished by itself have no turns to compare.
  SELECT count(*) INTO v_direct FROM unnest(v_tasks) x WHERE EXISTS (
    SELECT 1 FROM procedure_calls c WHERE c.task_id = x AND c.direct AND c.status = 'harvested' AND c.error IS NULL);
  IF v_direct * 2 >= v_n THEN
    RETURN jsonb_build_object('class', 'procedure', 'runs', v_n, 'same', v_direct, 'model_calls', v_calls);
  END IF;

  -- The few it did finish say nothing about how the agent does the work.
  SELECT array_agg(w.task_id) INTO v_tasks FROM work_results w WHERE w.kind_id = p_kind AND w.task_id = ANY(v_tasks) AND w.steps <> '[]'::jsonb;
  v_n := COALESCE(cardinality(v_tasks), 0);
  IF v_n < 5 THEN RETURN jsonb_build_object('class', 'few', 'runs', v_n); END IF;

  SELECT jsonb_agg(e || jsonb_build_object('task_id', w.task_id, 'seq', q.seq)) INTO v_all
  FROM work_results w, jsonb_array_elements(w.steps) e, LATERAL (
    SELECT string_agg(concat_ws(':', x->>'act', x->>'target'), ' > ' ORDER BY (x->>'n')::int) AS seq FROM jsonb_array_elements(w.steps) x) q
  WHERE w.kind_id = p_kind AND w.task_id = ANY(v_tasks);
  SELECT e->>'seq', count(DISTINCT e->>'task_id') INTO v_seq, v_same
    FROM jsonb_array_elements(COALESCE(v_all, '[]'::jsonb)) e GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT 1;
  SELECT count(DISTINCT e->>'seq') INTO v_orders FROM jsonb_array_elements(COALESCE(v_all, '[]'::jsonb)) e;
  IF COALESCE(v_same, 0) < 0.9 * v_n THEN
    RETURN jsonb_build_object('class', 'varies', 'runs', v_n, 'same', COALESCE(v_same, 0), 'orders', v_orders, 'model_calls', v_calls);
  END IF;

  SELECT jsonb_agg(jsonb_build_object('act', act, 'target', target, 'guess', split_part(g, ':', 1), 'why', split_part(g, ':', 2)) ORDER BY n), CASE
      WHEN bool_or(g LIKE 'agent:%') THEN 'agent' WHEN bool_and(g LIKE 'code:%') THEN 'code' ELSE 'mixed' END
  INTO v_steps, v_class FROM (
    SELECT n, act, target, CASE
      WHEN act = 'execute_sql' THEN CASE WHEN top_shape >= 0.9 * total THEN 'code:same_query' ELSE 'infer:other_query' END
      WHEN act IN ('call_function', 'run_procedure') THEN CASE
        WHEN act = 'call_function' AND NOT EXISTS (SELECT 1 FROM functions f WHERE lower(f.name) = lower(target) AND f.handler = 'plpgsql') THEN 'agent:outside'
        WHEN top_shape >= 0.9 * total THEN 'code:same_arguments'
        WHEN known >= 0.9 * total THEN 'code:arguments_known'
        ELSE 'infer:arguments_chosen' END
      WHEN act = 'final_answer' THEN CASE
        WHEN from_results >= 0.9 * total THEN 'code:answer_in_results'
        WHEN longest <= 60 AND answers * 2 <= total THEN 'infer:choice'
        ELSE 'infer:writing' END
      ELSE 'agent:agent_action' END AS g
    FROM (
      SELECT n, act, target, count(*) AS total, count(*) FILTER (WHERE in_known) AS known, count(*) FILTER (WHERE in_results) AS from_results,
             count(DISTINCT answer) AS answers, max(length(answer)) AS longest, max(shape_n) AS top_shape
      FROM (SELECT x.*, count(*) OVER (PARTITION BY x.n, x.shape) AS shape_n
            FROM jsonb_array_elements(v_all) e, jsonb_to_record(e) AS x(n int, act text, target text, shape text, in_known boolean, in_results boolean, answer text)
            WHERE e->>'seq' = v_seq) y
      GROUP BY n, act, target) z) c;
  RETURN jsonb_build_object('class', v_class, 'runs', v_n, 'same', v_same, 'model_calls', v_calls, 'steps', v_steps,
    'model_steps', (SELECT count(*) FROM jsonb_array_elements(v_steps) e WHERE e->>'guess' = 'infer'));
END;
$fn$;

-- ---------------------------------------------------------------------------
-- What the dashboard shows and does
-- ---------------------------------------------------------------------------

-- What a run cost with everything it delegated. unpriced: calls whose cost is
-- not known, so the sum is at least this much.
CREATE FUNCTION allgres_private.work_task_cost(p_task uuid, OUT cost numeric, OUT unpriced int)
LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  WITH RECURSIVE tree AS (
    SELECT p_task AS task_id UNION ALL SELECT t.task_id FROM tasks t JOIN tree ON t.parent_task_id = tree.task_id)
  SELECT COALESCE(sum(o.cost_usd), 0), (count(*) FILTER (WHERE o.cost_usd IS NULL))::int
  FROM tree JOIN outbound_calls o USING (task_id) WHERE o.kind IN ('llm', 'infer') AND o.status = 'harvested'
$fn$;

CREATE FUNCTION allgres_private.work_kind_json(p_kind uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  WITH r AS (SELECT w.*, work_verdict(w) AS verdict FROM work_results w WHERE kind_id = p_kind ORDER BY finished_at DESC LIMIT 30),
  s AS (SELECT count(*) AS runs, count(*) FILTER (WHERE verdict = 'pass') AS passed, count(*) FILTER (WHERE verdict = 'fail') AS failed,
          count(*) FILTER (WHERE verdict IN ('unjudged', 'unknown')) AS open, sum(c.cost) AS cost, sum(c.unpriced) AS unpriced
        FROM r, work_task_cost(r.task_id) c)
  SELECT jsonb_build_object('kind_id', k.kind_id, 'name', k.name, 'description', k.description, 'is_active', k.is_active,
    'schedule_id', k.schedule_id, 'schedule', sc.name, 'agent_id', k.agent_id, 'agent', a.name,
    'answer_format', k.answer_format, 'check_function_id', k.check_function_id, 'check_function', f.name,
    'runs', s.runs, 'passed', s.passed, 'failed', s.failed, 'open', s.open,
    'cost_usd', s.cost, 'unpriced_calls', COALESCE(s.unpriced, 0),
    'cost_per_pass', CASE WHEN s.passed > 0 AND s.unpriced = 0 THEN s.cost / s.passed END)
  FROM work_kinds k CROSS JOIN s LEFT JOIN schedules sc USING (schedule_id)
  LEFT JOIN agents a ON a.agent_id = COALESCE(k.agent_id, sc.agent_id) LEFT JOIN functions f ON f.function_id = k.check_function_id
  WHERE k.kind_id = p_kind
$fn$;

CREATE FUNCTION allgres_public.fn_work_list()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
  SELECT jsonb_build_object('ok', true, 'kinds', COALESCE(jsonb_agg(
    work_kind_json(kind_id) || jsonb_build_object('shape', work_shape(kind_id)) ORDER BY name), '[]'::jsonb)) FROM work_kinds
$fn$;

CREATE FUNCTION allgres_public.fn_work_get(p_kind uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_procedure uuid := (SELECT s.procedure_id FROM schedules s JOIN work_kinds k USING (schedule_id) WHERE k.kind_id = p_kind);
  v_draft uuid := (SELECT draft_id FROM procedure_drafts WHERE kind_id = p_kind AND status <> 'discarded' ORDER BY created_at DESC LIMIT 1);
BEGIN
  IF NOT EXISTS (SELECT 1 FROM work_kinds WHERE kind_id = p_kind) THEN
    RAISE EXCEPTION 'kind of work not found' USING ERRCODE = 'P0001';
  END IF;
  PERFORM work_news_seen(p_kind);
  RETURN jsonb_build_object('ok', true, 'kind', work_kind_json(p_kind), 'models', work_models_json(p_kind), 'shape', work_shape(p_kind),
    -- The model steps of the procedure its schedule runs.
    'procedure_id', v_procedure, 'handovers', CASE WHEN v_procedure IS NOT NULL THEN schedule_handovers((SELECT schedule_id FROM work_kinds WHERE kind_id = p_kind)) END, 'steps', CASE WHEN v_procedure IS NOT NULL THEN procedure_steps_json(v_procedure) END,
    -- The procedure being written for it, or the last one approved.
    'draft', CASE WHEN v_draft IS NOT NULL THEN draft_json(v_draft) END,
    'draft_writer', draft_writer_default(p_kind), 'results', COALESCE((
    SELECT jsonb_agg(jsonb_build_object('task_id', w.task_id, 'session_id', t.session_id, 'finished_at', w.finished_at,
      'verdict', work_verdict(w), 'goal', left(t.input->>'goal', 2000), 'answer', left(t.output->>'answer', 4000), 'error', t.error,
      'format_issue', w.format_issue, 'check_status', w.check_status, 'check_pass', w.check_pass, 'check_reason', w.check_reason,
      'person_correct', w.person_correct, 'person', u.username, 'expected', w.expected, 'ask', w.ask_person AND w.person_correct IS NULL,
      'assigned', (SELECT m.model->>'model' FROM task_models m WHERE m.task_id = w.task_id AND w.assigned_ok IS NOT NULL), 'assigned_ok', w.assigned_ok,
      'cost_usd', c.cost, 'unpriced_calls', c.unpriced) ORDER BY w.ask_person AND w.person_correct IS NULL DESC, w.finished_at DESC)
    FROM (SELECT * FROM work_results WHERE kind_id = p_kind ORDER BY ask_person AND person_correct IS NULL DESC, finished_at DESC LIMIT 50) x
    JOIN work_results w USING (kind_id, task_id) JOIN tasks t ON t.task_id = w.task_id
    LEFT JOIN users u ON u.user_id = w.person_user_id CROSS JOIN LATERAL work_task_cost(w.task_id) c), '[]'::jsonb));
END;
$fn$;

-- p_kind NULL makes a kind; whose work it is cannot change later. The last 50
-- finished runs are taken in at once.
CREATE FUNCTION allgres_public.fn_work_save(
  p_kind uuid, p_name text, p_description text DEFAULT '', p_schedule uuid DEFAULT NULL, p_agent uuid DEFAULT NULL,
  p_format jsonb DEFAULT NULL, p_check_function uuid DEFAULT NULL, p_is_active boolean DEFAULT true)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_id uuid := p_kind; v_format jsonb := NULLIF(p_format, 'null'::jsonb); v_issue text; f functions%ROWTYPE; t tasks%ROWTYPE; old work_kinds%ROWTYPE;
BEGIN
  IF COALESCE(btrim(p_name), '') = '' THEN RAISE EXCEPTION 'give it a name' USING ERRCODE = 'P0001'; END IF;
  IF EXISTS (SELECT 1 FROM work_kinds WHERE name = btrim(p_name) AND kind_id IS DISTINCT FROM p_kind) THEN
    RAISE EXCEPTION 'a kind of work named "%" already exists', btrim(p_name) USING ERRCODE = 'P0001';
  END IF;
  v_issue := infer_format_issue(v_format);
  IF v_issue IS NOT NULL THEN RAISE EXCEPTION '%', v_issue USING ERRCODE = 'P0001'; END IF;
  IF p_check_function IS NOT NULL THEN
    SELECT * INTO f FROM functions WHERE function_id = p_check_function;
    IF f.handler IS DISTINCT FROM 'plpgsql' THEN RAISE EXCEPTION 'the check must be a PL/pgSQL function' USING ERRCODE = 'P0001'; END IF;
  END IF;
  IF p_kind IS NULL THEN
    IF num_nonnulls(p_schedule, p_agent) <> 1 THEN RAISE EXCEPTION 'choose one schedule or one agent' USING ERRCODE = 'P0001'; END IF;
    IF EXISTS (SELECT 1 FROM work_kinds WHERE schedule_id = p_schedule OR agent_id = p_agent) THEN
      RAISE EXCEPTION 'that work is registered already' USING ERRCODE = 'P0001';
    END IF;
    IF p_agent IS NOT NULL AND EXISTS (SELECT 1 FROM agents WHERE agent_id = p_agent AND (is_system OR name = 'general')) THEN
      RAISE EXCEPTION 'choose an agent that does one kind of work' USING ERRCODE = 'P0001';
    END IF;
    INSERT INTO work_kinds (name, description, schedule_id, agent_id, answer_format, check_function_id, is_active)
    VALUES (btrim(p_name), COALESCE(p_description, ''), p_schedule, p_agent, v_format, p_check_function, COALESCE(p_is_active, true)) RETURNING kind_id INTO v_id;
    FOR t IN
      SELECT x.* FROM tasks x JOIN sessions s USING (session_id)
      WHERE x.status IN ('completed', 'failed') AND CASE WHEN p_schedule IS NOT NULL THEN s.schedule_id = p_schedule ELSE x.agent_id = p_agent END
      ORDER BY x.updated_at DESC LIMIT 50
    LOOP
      IF work_kind_of(t) = v_id THEN PERFORM record_work_result(v_id, t, false); END IF;
    END LOOP;
  ELSE
    SELECT * INTO old FROM work_kinds WHERE kind_id = p_kind FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'kind of work not found' USING ERRCODE = 'P0001'; END IF;
    UPDATE work_kinds SET name = btrim(p_name), description = COALESCE(p_description, ''), answer_format = v_format,
      check_function_id = p_check_function, is_active = COALESCE(p_is_active, true), updated_at = now() WHERE kind_id = p_kind;
    -- A format says the same about an old run as about a new one; another check
    -- function does not, so what the earlier one said no longer counts.
    IF old.answer_format IS DISTINCT FROM v_format THEN
      UPDATE work_results w SET format_issue = work_format_issue(v_format, x.output) FROM tasks x
      WHERE w.kind_id = p_kind AND x.task_id = w.task_id AND w.finished_ok;
    END IF;
    IF old.check_function_id IS DISTINCT FROM p_check_function THEN
      UPDATE work_results SET check_status = 'none', check_pass = NULL, check_reason = NULL, check_at = NULL WHERE kind_id = p_kind;
    END IF;
  END IF;
  PERFORM audit(CASE WHEN p_kind IS NULL THEN 'work.create' ELSE 'work.update' END, jsonb_build_object('kind_id', v_id, 'name', btrim(p_name)));
  RETURN jsonb_build_object('ok', true, 'kind_id', v_id);
END;
$fn$;

CREATE FUNCTION allgres_public.fn_work_delete(p_kind uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_name text;
BEGIN
  DELETE FROM work_kinds WHERE kind_id = p_kind RETURNING name INTO v_name;
  IF v_name IS NULL THEN RAISE EXCEPTION 'kind of work not found' USING ERRCODE = 'P0001'; END IF;
  PERFORM audit('work.delete', jsonb_build_object('kind_id', p_kind, 'name', v_name));
  RETURN jsonb_build_object('ok', true);
END;
$fn$;

-- A person's word on one run. Changing one's mind adds a second record.
CREATE FUNCTION allgres_public.fn_work_judge(p_kind uuid, p_task uuid, p_correct boolean, p_expected text DEFAULT NULL, p_user uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE w work_results%ROWTYPE; t tasks%ROWTYPE; k work_kinds%ROWTYPE;
BEGIN
  IF p_correct IS NULL THEN RAISE EXCEPTION 'say whether it is right' USING ERRCODE = 'P0001'; END IF;
  SELECT * INTO w FROM work_results WHERE kind_id = p_kind AND task_id = p_task FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'result not found' USING ERRCODE = 'P0001'; END IF;
  SELECT * INTO t FROM tasks WHERE task_id = p_task;
  SELECT * INTO k FROM work_kinds WHERE kind_id = p_kind;
  IF NOT w.finished_ok THEN RAISE EXCEPTION 'this run failed; there is no answer to judge' USING ERRCODE = 'P0001'; END IF;
  UPDATE work_results SET person_correct = p_correct, person_user_id = p_user, person_at = now(),
    expected = CASE WHEN p_correct THEN t.output->>'answer' ELSE NULLIF(btrim(p_expected), '') END
  WHERE kind_id = p_kind AND task_id = p_task;
  IF w.person_correct IS DISTINCT FROM p_correct THEN
    PERFORM record_decision('work_result', 'Work: ' || k.name || E'\nGoal: ' || left(t.input->>'goal', 1500) || E'\nAnswer: ' || left(t.output->>'answer', 2000),
      CASE WHEN p_correct THEN 'right' ELSE 'wrong' END, 'human', p_user, 'self', 'work_result', p_task,
      CASE WHEN w.person_correct IS NULL THEN '{}'::jsonb ELSE '{"changed_mind":true}'::jsonb END);
  END IF;
  IF NOT p_correct THEN PERFORM review_work_model(p_kind); END IF;
  RETURN jsonb_build_object('ok', true, 'verdict', CASE WHEN p_correct THEN 'pass' ELSE 'fail' END);
END;
$fn$;

SELECT pg_catalog.pg_extension_config_dump('allgres_private.work_kinds', '');
SELECT pg_catalog.pg_extension_config_dump('allgres_private.work_results', '');
