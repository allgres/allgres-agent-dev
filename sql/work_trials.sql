-- The cheapest model that can do an agent's work (docs/adaptive-execution.md, 5
-- and 6; docs/work-kinds.md, "A cheaper model for the agent").
--
-- For work that takes other steps each time, so that it cannot become a
-- procedure. An administrator starts a trial: which models, how many runs, how
-- much money. From then on, whenever the agent has done a piece of work on its
-- own model, the cheapest candidate does the same work beside it, only reading,
-- and the two results are compared. One wrong run ends a model's turn; the first
-- to get every run right is assigned to the kind of work. Until a trial is
-- started no other model is ever asked.

CREATE TABLE allgres_private.work_trials (
  trial_id     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  kind_id      uuid NOT NULL REFERENCES allgres_private.work_kinds(kind_id) ON DELETE CASCADE,
  agent_id     uuid NOT NULL REFERENCES allgres_private.agents(agent_id) ON DELETE CASCADE,
  -- The same words as step_trials.status.
  status       text NOT NULL DEFAULT 'running'
               CHECK (status IN ('running', 'assigned', 'none', 'own_failed', 'budget', 'stopped')),
  note         text,
  cases        int NOT NULL CHECK (cases BETWEEN 5 AND 200),
  max_cost_usd numeric NOT NULL CHECK (max_cost_usd > 0),
  -- The agent's own model, and what one run on it is expected to cost.
  own          jsonb NOT NULL,
  own_cost     numeric NOT NULL,
  -- What the result holds for (work_basis).
  basis        jsonb NOT NULL,
  started_by   uuid REFERENCES allgres_private.users(user_id) ON DELETE SET NULL,
  follows      uuid REFERENCES allgres_private.work_trials(trial_id) ON DELETE SET NULL,
  known        jsonb NOT NULL DEFAULT '{}'::jsonb,
  seen         boolean NOT NULL DEFAULT false,
  created_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
  ended_at     timestamptz
);
CREATE UNIQUE INDEX work_trials_running_idx ON allgres_private.work_trials (kind_id) WHERE status = 'running';
CREATE INDEX work_trials_kind_idx ON allgres_private.work_trials (kind_id, created_at DESC);

CREATE TABLE allgres_private.work_trial_models (
  trial_id uuid NOT NULL REFERENCES allgres_private.work_trials(trial_id) ON DELETE CASCADE,
  position int NOT NULL CHECK (position > 0),
  provider text NOT NULL,
  model    text NOT NULL,
  -- One run, from the tokens the work usually takes.
  est_cost numeric NOT NULL,
  status   text NOT NULL DEFAULT 'waiting'
           CHECK (status IN ('waiting', 'running', 'passed', 'failed', 'error', 'not_cheaper', 'not_tried')),
  note     text,
  PRIMARY KEY (trial_id, position)
);

-- One finished piece of work, done again by a candidate.
CREATE TABLE allgres_private.work_trial_runs (
  run_id        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  trial_id      uuid NOT NULL,
  position      int NOT NULL,
  -- What the agent did for real, on its own model.
  task_id       uuid NOT NULL REFERENCES allgres_private.tasks(task_id) ON DELETE CASCADE,
  trial_task_id uuid UNIQUE REFERENCES allgres_private.tasks(task_id) ON DELETE SET NULL,
  -- open: a person has to say. skipped: this work cannot be tried without writing,
  -- or the run was stopped; it counts for nothing.
  status        text NOT NULL DEFAULT 'waiting'
                CHECK (status IN ('waiting', 'running', 'checking', 'pass', 'fail', 'open', 'error', 'skipped')),
  answer        text,
  reason        text,
  person        boolean,
  person_user_id uuid REFERENCES allgres_private.users(user_id) ON DELETE SET NULL,
  cost_usd      numeric NOT NULL DEFAULT 0,
  check_at      timestamptz,
  created_at    timestamptz NOT NULL DEFAULT clock_timestamp(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (trial_id, task_id),
  FOREIGN KEY (trial_id, position) REFERENCES allgres_private.work_trial_models ON DELETE CASCADE
);
CREATE INDEX work_trial_runs_task_idx ON allgres_private.work_trial_runs (task_id);
CREATE INDEX work_trial_runs_checking_idx ON allgres_private.work_trial_runs (updated_at) WHERE status = 'checking';

-- A task that runs on a model the system chose, not a person: the one assigned
-- to its kind of work, or a candidate being tried. Apart from tasks.llm_override,
-- which is a person's choice and always wins (task_llm_config).
CREATE TABLE allgres_private.task_models (
  task_id    uuid PRIMARY KEY REFERENCES allgres_private.tasks(task_id) ON DELETE CASCADE,
  kind_id    uuid NOT NULL REFERENCES allgres_private.work_kinds(kind_id) ON DELETE CASCADE,
  trial      boolean NOT NULL,
  model      jsonb NOT NULL,
  -- held, checking: it gave its answer, which waits for the check function. The
  -- task stays 'running', but fn_dispatch_tasks leaves it alone.
  -- wrong, unreachable: the agent's own model has taken the task over.
  state      text NOT NULL DEFAULT 'using'
             CHECK (state IN ('using', 'held', 'checking', 'accepted', 'wrong', 'unreachable')),
  answer     text,
  reason     text,
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX task_models_held_idx ON allgres_private.task_models (updated_at) WHERE state IN ('held', 'checking');

CREATE FUNCTION allgres_private.is_model_trial(p_task uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT EXISTS (SELECT 1 FROM task_models WHERE task_id = p_task AND trial)
$fn$;

-- ---------------------------------------------------------------------------
-- What a trial needs to know about the work
-- ---------------------------------------------------------------------------

CREATE FUNCTION allgres_private.work_agent(p_kind uuid)
RETURNS uuid LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT COALESCE(k.agent_id, s.agent_id) FROM work_kinds k LEFT JOIN schedules s USING (schedule_id) WHERE k.kind_id = p_kind
$fn$;

CREATE FUNCTION allgres_private.work_own_model(p_kind uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT COALESCE((SELECT sanitize_llm_config(llm_config) FROM policies WHERE agent_id = work_agent(p_kind)), '{}'::jsonb)
$fn$;

-- As for a draft procedure, and the agent's own model: a person who picks
-- another one for the agent wants that one.
CREATE FUNCTION allgres_private.work_basis(p_kind uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT draft_basis(p_kind) || jsonb_build_object('model', jsonb_build_array(o->'provider', o->'model')) FROM work_own_model(p_kind) o
$fn$;

CREATE FUNCTION allgres_private.work_basis_changed(p_kind uuid, p_basis jsonb)
RETURNS text[] LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT COALESCE(array_agg(b.key ORDER BY b.key), '{}') FROM jsonb_each(work_basis(p_kind)) b WHERE b.value IS DISTINCT FROM p_basis->b.key
$fn$;

-- Tokens of a whole run: the average of the last 30 that finished. NULL when
-- fewer than five say.
CREATE FUNCTION allgres_private.work_usual_tokens(p_kind uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT CASE WHEN count(*) >= 5 THEN jsonb_build_object('prompt_tokens', avg(p), 'completion_tokens', avg(c)) END FROM (
    SELECT x.p, x.c FROM work_results w CROSS JOIN LATERAL (
      SELECT sum(prompt_tokens) AS p, sum(completion_tokens) AS c FROM outbound_calls o WHERE o.task_id = w.task_id AND o.kind = 'llm') x
    WHERE w.kind_id = p_kind AND w.finished_ok AND x.p IS NOT NULL ORDER BY w.finished_at DESC LIMIT 30) y
$fn$;

-- Why a trial may not do this, or NULL when it only reads. A function in the
-- database is let through: it runs in a read-only transaction. p_args: NULL when
-- only the names are known, from a past run.
CREATE FUNCTION allgres_private.trial_refuses(p_action text, p_target text, p_args jsonb DEFAULT NULL)
RETURNS text LANGUAGE plpgsql STABLE SET search_path = allgres_private, pg_temp AS $fn$
DECLARE f functions%ROWTYPE; v_method text;
BEGIN
  IF p_action IN ('final_answer', 'execute_sql', 'search_agents', 'search_capabilities', 'recall') THEN RETURN NULL; END IF;
  IF p_action = 'run_procedure' THEN
    RETURN (SELECT format('the procedure "%s" may write', name) FROM procedures WHERE name = p_target AND (NOT read_only
      OR EXISTS (SELECT 1 FROM procedure_function_bindings b JOIN functions x USING (function_id) WHERE b.procedure_id = procedures.procedure_id AND x.handler = 'mcp_call' AND function_writes(x.function_id))));
  ELSIF p_action <> 'call_function' THEN
    RETURN format('"%s" is more than reading', p_action);
  END IF;
  SELECT * INTO f FROM functions WHERE lower(name) = lower(p_target) ORDER BY is_active DESC LIMIT 1;
  IF f.requires_approval OR f.handler = 'mcp_call' AND function_writes(f.function_id) THEN
    RETURN format('the function "%s" may write', p_target);
  END IF;
  v_method := upper(COALESCE(NULLIF(btrim(p_args->>'method'), ''), 'GET'));
  IF lower(p_target) = 'http_request' AND v_method <> 'GET' THEN RETURN format('"%s" sends %s, which may write', p_target, v_method); END IF;
  RETURN NULL;
END;
$fn$;

-- Did the run do anything a trial may not?
CREATE FUNCTION allgres_private.work_only_reads(p_steps jsonb)
RETURNS boolean LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_steps) e WHERE trial_refuses(e->>'act', e->>'target') IS NOT NULL)
$fn$;

-- What keeps a trial from being started, or NULL.
CREATE FUNCTION allgres_private.work_trial_issue(p_kind uuid)
RETURNS text LANGUAGE plpgsql STABLE SET search_path = allgres_private, pg_temp AS $fn$
DECLARE k work_kinds%ROWTYPE; v_tokens jsonb := work_usual_tokens(p_kind); v_own jsonb := work_own_model(p_kind);
BEGIN
  SELECT * INTO k FROM work_kinds WHERE kind_id = p_kind;
  IF NOT k.is_active THEN RETURN 'new runs of this work are not judged: turn that on first'; END IF;
  IF EXISTS (SELECT 1 FROM schedules WHERE schedule_id = k.schedule_id AND procedure_id IS NOT NULL) THEN RETURN 'a procedure does this work'; END IF;
  IF v_tokens IS NULL THEN RETURN 'at least 5 finished runs are needed first'; END IF;
  IF NOT EXISTS (SELECT 1 FROM (SELECT steps FROM work_results WHERE kind_id = p_kind AND finished_ok ORDER BY finished_at DESC LIMIT 30) x WHERE work_only_reads(x.steps)) THEN
    RETURN 'every run writes, asks a person or hands work over, so no model can be tried on it';
  END IF;
  IF (SELECT llm_call_cost(provider_id, v_own->>'model', v_tokens) FROM llm_providers WHERE name = v_own->>'provider') IS NULL THEN
    RETURN 'set a price for the agent''s model first';
  END IF;
  RETURN NULL;
END;
$fn$;

-- An answered call whose cost is not known counts as a whole run.
CREATE FUNCTION allgres_private.trial_task_cost(p_task uuid, p_est numeric)
RETURNS numeric LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT COALESCE(sum(COALESCE(cost_usd, CASE WHEN response_status BETWEEN 200 AND 299 THEN p_est ELSE 0 END)), 0)
  FROM outbound_calls WHERE task_id = p_task AND kind IN ('llm', 'infer')
$fn$;

CREATE FUNCTION allgres_private.work_trial_spent(p_trial uuid)
RETURNS numeric LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT COALESCE(sum(CASE WHEN r.status = 'running' THEN trial_task_cost(r.trial_task_id, m.est_cost) ELSE r.cost_usd END), 0)
  FROM work_trial_runs r JOIN work_trial_models m USING (trial_id, position) WHERE r.trial_id = p_trial
$fn$;

-- The task's last call to its model brought no answer: that says nothing about
-- how good the model is.
CREATE FUNCTION allgres_private.task_model_unreachable(p_task uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT COALESCE((SELECT status <> 'harvested' OR response_status IS NULL OR response_status NOT BETWEEN 200 AND 299
    FROM outbound_calls WHERE task_id = p_task AND kind = 'llm' ORDER BY created_at DESC, updated_at DESC LIMIT 1), true)
$fn$;

-- ---------------------------------------------------------------------------
-- A trial
-- ---------------------------------------------------------------------------

-- Pressing the button is the approval: these models, this many runs, this much
-- money, and the model that passes is put to work.
CREATE FUNCTION allgres_public.fn_work_trial_start(p_kind uuid, p_models jsonb, p_cases int DEFAULT 30, p_max_cost numeric DEFAULT 1, p_user uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE
  v_agent uuid; v_own jsonb; v_tokens jsonb; v_own_cost numeric; v_trial uuid; v_issue text; r record; v_n int := 0; v_at int := 0;
  v_cases int := COALESCE(p_cases, 30); v_money numeric := COALESCE(p_max_cost, 1);
BEGIN
  PERFORM 1 FROM work_kinds WHERE kind_id = p_kind FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'kind of work not found' USING ERRCODE = 'P0001'; END IF;
  IF EXISTS (SELECT 1 FROM work_trials WHERE kind_id = p_kind AND status = 'running') THEN
    RAISE EXCEPTION 'a trial of this work is running' USING ERRCODE = 'P0001';
  END IF;
  v_issue := work_trial_issue(p_kind);
  IF v_issue IS NOT NULL THEN RAISE EXCEPTION '%', v_issue USING ERRCODE = 'P0001'; END IF;
  IF v_cases NOT BETWEEN 5 AND 200 THEN RAISE EXCEPTION 'the number of runs must be from 5 to 200' USING ERRCODE = 'P0001'; END IF;
  IF NOT (v_money > 0 AND v_money <= 1000) THEN RAISE EXCEPTION 'the budget must be above 0 and at most 1000 dollars' USING ERRCODE = 'P0001'; END IF;
  IF jsonb_typeof(p_models) IS DISTINCT FROM 'array' OR jsonb_array_length(p_models) NOT BETWEEN 1 AND 10 THEN
    RAISE EXCEPTION 'choose from 1 to 10 models to try' USING ERRCODE = 'P0001';
  END IF;
  v_agent := work_agent(p_kind); v_own := work_own_model(p_kind); v_tokens := work_usual_tokens(p_kind);
  SELECT llm_call_cost(provider_id, v_own->>'model', v_tokens) INTO v_own_cost FROM llm_providers WHERE name = v_own->>'provider';

  UPDATE work_kinds SET slipped = NULL WHERE kind_id = p_kind;
  INSERT INTO work_trials (kind_id, agent_id, cases, max_cost_usd, own, own_cost, basis, started_by, known)
  VALUES (p_kind, v_agent, v_cases, v_money, jsonb_build_object('provider', v_own->>'provider', 'model', v_own->>'model'), v_own_cost, work_basis(p_kind), p_user, model_prices())
  RETURNING trial_id INTO v_trial;
  FOR r IN SELECT e.provider, e.model, p.provider_id, llm_call_cost(p.provider_id, e.model, v_tokens) AS cost
      FROM (SELECT DISTINCT x->>'provider' AS provider, x->>'model' AS model FROM jsonb_array_elements(p_models) x) e
      LEFT JOIN llm_providers p ON p.name = e.provider AND p.purpose = 'chat' ORDER BY 4, 1, 2 LOOP
    IF NOT EXISTS (SELECT 1 FROM llm_models WHERE provider_id = r.provider_id AND model = r.model) THEN
      RAISE EXCEPTION 'unknown model: % / %', r.provider, r.model USING ERRCODE = 'P0001';
    END IF;
    v_issue := agent_model_issue(v_agent, r.provider, r.model);
    IF v_issue IS NOT NULL THEN RAISE EXCEPTION '%', v_issue USING ERRCODE = 'P0001'; END IF;
    IF r.cost IS NULL THEN RAISE EXCEPTION 'the model % has no price, so it cannot be tried', r.model USING ERRCODE = 'P0001'; END IF;
    v_at := v_at + 1;
    v_n := v_n + (r.cost < v_own_cost)::int;
    INSERT INTO work_trial_models (trial_id, position, provider, model, est_cost, status)
    VALUES (v_trial, v_at, r.provider, r.model, r.cost, CASE WHEN r.cost >= v_own_cost THEN 'not_cheaper' WHEN v_at = 1 THEN 'running' ELSE 'waiting' END);
  END LOOP;
  IF v_n = 0 THEN RAISE EXCEPTION 'none of these models is cheaper than the one in use' USING ERRCODE = 'P0001'; END IF;
  PERFORM audit('work.trial_start', jsonb_build_object('trial_id', v_trial, 'kind_id', p_kind, 'models', p_models, 'cases', v_cases, 'max_cost_usd', v_money));
  RETURN jsonb_build_object('ok', true, 'trial_id', v_trial);
END;
$fn$;

-- Called by record_work_result: the agent did another piece of work. It is a
-- case if its own model did it, and only read. No more than three wait: what an
-- older one was about may have changed.
CREATE FUNCTION allgres_private.add_work_trial_run(p_kind uuid, p_task uuid)
RETURNS void LANGUAGE sql SET search_path = allgres_private, pg_temp AS $fn$
  INSERT INTO work_trial_runs (trial_id, position, task_id)
  SELECT t.trial_id, m.position, p_task FROM work_trials t JOIN work_trial_models m USING (trial_id) JOIN work_results w ON w.kind_id = t.kind_id AND w.task_id = p_task
  CROSS JOIN LATERAL task_llm_config(p_task) c
  WHERE t.kind_id = p_kind AND t.status = 'running' AND m.status = 'running' AND w.finished_ok AND w.steps <> '[]'::jsonb AND work_only_reads(w.steps)
    AND NOT EXISTS (SELECT 1 FROM task_models x WHERE x.task_id = p_task)
    AND (c->>'provider', c->>'model') IS NOT DISTINCT FROM (t.own->>'provider', t.own->>'model')
    AND (SELECT count(*) FROM work_trial_runs r WHERE r.trial_id = t.trial_id AND r.status = 'waiting') < 3
  ON CONFLICT DO NOTHING
$fn$;

-- A candidate's task is over. It never ends as 'failed': a model that was only
-- tried is no failure of the agent.
CREATE FUNCTION allgres_private.finish_trial_task(p_task uuid, p_answer text, p_status text, p_reason text)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE r work_trial_runs%ROWTYPE; k work_kinds%ROWTYPE; v_status text := p_status; v_reason text := p_reason; v_want text; v_judged_wrong boolean; v_session uuid;
BEGIN
  IF p_answer IS NULL THEN
    UPDATE tasks SET status = 'cancelled', error = left(p_reason, 2000), updated_at = now() WHERE task_id = p_task RETURNING session_id INTO v_session;
    UPDATE outbound_calls SET status = 'lost', error = 'trial_ended', updated_at = now() WHERE task_id = p_task AND status IN ('queued', 'in_flight');
    UPDATE sql_calls SET status = 'lost', updated_at = now() WHERE task_id = p_task AND status IN ('queued', 'in_flight');
    UPDATE function_calls SET status = 'lost', updated_at = now() WHERE task_id = p_task AND status IN ('queued', 'in_flight');
    UPDATE procedure_calls SET status = 'lost', updated_at = now() WHERE task_id = p_task AND status IN ('queued', 'in_flight', 'waiting');
    PERFORM maybe_complete_session(v_session);
  END IF;
  -- Its searches say nothing about how the agent's own go.
  DELETE FROM capability_search_events WHERE task_id = p_task;
  SELECT * INTO r FROM work_trial_runs WHERE trial_task_id = p_task AND status = 'running' FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;
  SELECT w.* INTO k FROM work_kinds w JOIN work_trials USING (kind_id) WHERE trial_id = r.trial_id;
  IF p_answer IS NOT NULL THEN
    v_reason := work_format_issue(k.answer_format, jsonb_build_object('answer', p_answer));
    IF v_reason IS NOT NULL THEN v_status := 'fail';
    ELSIF k.check_function_id IS NOT NULL THEN v_status := 'checking';
    ELSE
      SELECT CASE WHEN w.person_correct IS false THEN w.expected ELSE t.output->>'answer' END, w.person_correct IS false INTO v_want, v_judged_wrong
      FROM work_results w JOIN tasks t USING (task_id) WHERE w.kind_id = k.kind_id AND w.task_id = r.task_id;
      v_status := CASE WHEN same_answer(v_want, p_answer) THEN 'pass' ELSE 'open' END;
      IF v_status = 'open' THEN v_reason := CASE WHEN v_judged_wrong THEN 'different from the right answer' ELSE 'different from the agent''s answer' END; END IF;
    END IF;
  ELSIF p_status = 'fail' AND EXISTS (
    -- The agent took the same step for real: this work cannot be done without it.
    SELECT 1 FROM (SELECT act, target FROM work_task_steps(p_task) ORDER BY n DESC LIMIT 1) l, work_results w, jsonb_array_elements(w.steps) e
    WHERE p_reason LIKE 'trial: %' AND w.kind_id = k.kind_id AND w.task_id = r.task_id AND e->>'act' = l.act AND lower(e->>'target') IS NOT DISTINCT FROM lower(l.target)) THEN
    v_status := 'skipped';
  END IF;
  UPDATE work_trial_runs SET status = v_status, answer = p_answer, reason = left(v_reason, 1000), check_at = NULL, updated_at = now(),
    cost_usd = trial_task_cost(p_task, (SELECT est_cost FROM work_trial_models m WHERE m.trial_id = r.trial_id AND m.position = r.position))
  WHERE run_id = r.run_id;
END;
$fn$;

-- Called by work_task_finished. False when the task is no trial.
CREATE FUNCTION allgres_private.trial_task_finished(t allgres_private.tasks)
RETURNS boolean LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  IF NOT is_model_trial(t.task_id) THEN RETURN false; END IF;
  IF t.status = 'completed' THEN PERFORM finish_trial_task(t.task_id, COALESCE(t.output->>'answer', ''), NULL, NULL);
  ELSE PERFORM finish_trial_task(t.task_id, NULL, CASE WHEN t.error NOT LIKE 'trial: %' AND task_model_unreachable(t.task_id) THEN 'error' ELSE 'fail' END, COALESCE(t.error, 'it failed'));
  END IF;
  RETURN true;
END;
$fn$;

-- Called by fn_submit_result with each action: true when the task is a trial
-- and may not do that, and is over.
CREATE FUNCTION allgres_private.stop_writing_trial(p_task uuid, p_parsed jsonb)
RETURNS boolean LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_reason text;
BEGIN
  IF NOT is_model_trial(p_task) THEN RETURN false; END IF;
  v_reason := trial_refuses(p_parsed->>'action', COALESCE(p_parsed->>'function', p_parsed->>'procedure'), COALESCE(p_parsed->'args', '{}'::jsonb));
  IF v_reason IS NULL THEN RETURN false; END IF;
  PERFORM finish_trial_task(p_task, NULL, 'fail', 'trial: ' || v_reason);
  RETURN true;
END;
$fn$;

-- The same, when a function or procedure was stopped by its read-only
-- transaction (src/sandbox.rs, error_text).
CREATE FUNCTION allgres_private.stop_trial_after_write(p_task uuid, p_ok boolean, p_error text)
RETURNS boolean LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  IF COALESCE(p_ok, false) OR p_error IS NULL OR p_error NOT LIKE 'tried to write: %' OR NOT is_model_trial(p_task) THEN RETURN false; END IF;
  PERFORM finish_trial_task(p_task, NULL, 'fail', 'trial: ' || p_error);
  RETURN true;
END;
$fn$;

CREATE FUNCTION allgres_private.end_work_trial(p_trial uuid, p_status text, p_note text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_task uuid;
BEGIN
  UPDATE work_trials SET status = p_status, note = left(p_note, 1000), ended_at = now() WHERE trial_id = p_trial AND status = 'running';
  IF NOT FOUND THEN RETURN; END IF;
  FOR v_task IN SELECT trial_task_id FROM work_trial_runs WHERE trial_id = p_trial AND status = 'running' AND trial_task_id IS NOT NULL LOOP
    PERFORM finish_trial_task(v_task, NULL, 'skipped', 'the trial ended');
  END LOOP;
  UPDATE work_trial_runs SET status = 'skipped', updated_at = now() WHERE trial_id = p_trial AND status IN ('waiting', 'running', 'checking', 'open');
  UPDATE work_trial_models SET status = 'not_tried' WHERE trial_id = p_trial AND status IN ('waiting', 'running');
  PERFORM audit('work.trial_end', jsonb_build_object('trial_id', p_trial, 'status', p_status, 'note', left(p_note, 300)));
END;
$fn$;

-- With the kind of work goes the mark that a task is a trial: what still runs must
-- end first, or it could go on and write.
CREATE FUNCTION allgres_private.end_trials_of_kind()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  PERFORM end_work_trial(trial_id, 'stopped', 'the kind of work was deleted') FROM work_trials WHERE kind_id = OLD.kind_id AND status = 'running';
  RETURN OLD;
END;
$fn$;
CREATE TRIGGER work_kinds_end_trials_trg BEFORE DELETE ON allgres_private.work_kinds
  FOR EACH ROW EXECUTE FUNCTION allgres_private.end_trials_of_kind();

-- Called on every pump (start_direct_procedures): what became of each trial, and
-- the next run. One at a time for each kind of work.
CREATE FUNCTION allgres_private.advance_work_trials()
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, allgres_public, pg_temp AS $fn$
DECLARE t work_trials%ROWTYPE; k work_kinds%ROWTYPE; m work_trial_models%ROWTYPE; r work_trial_runs%ROWTYPE; l tasks%ROWTYPE; n record; v_text text; v_next int; v_spent numeric; v_task uuid; v_session uuid; v_names text[];
BEGIN
  FOR t IN SELECT * FROM work_trials WHERE status = 'running' ORDER BY created_at FOR UPDATE SKIP LOCKED LOOP
    SELECT * INTO k FROM work_kinds WHERE kind_id = t.kind_id;
    v_names := work_basis_changed(t.kind_id, t.basis);
    IF cardinality(v_names) > 0 THEN PERFORM end_work_trial(t.trial_id, 'stopped', 'changed while it ran: ' || array_to_string(v_names, ', ')); CONTINUE; END IF;
    IF NOT k.is_active THEN PERFORM end_work_trial(t.trial_id, 'stopped', 'new runs of this work are not judged any more'); CONTINUE; END IF;
    IF EXISTS (SELECT 1 FROM schedules WHERE schedule_id = k.schedule_id AND procedure_id IS NOT NULL) THEN
      PERFORM end_work_trial(t.trial_id, 'stopped', 'a procedure does this work now'); CONTINUE;
    END IF;
    -- The agent's own model is judged on the same work.
    SELECT COALESCE(CASE WHEN w.person_correct IS false THEN 'a person marked its answer as wrong' END, w.check_reason, w.format_issue, 'its answer was wrong') INTO v_text
    FROM work_trial_runs x JOIN work_results w ON w.kind_id = t.kind_id AND w.task_id = x.task_id WHERE x.trial_id = t.trial_id AND work_verdict(w) = 'fail' LIMIT 1;
    IF FOUND THEN PERFORM end_work_trial(t.trial_id, 'own_failed', v_text); CONTINUE; END IF;

    SELECT * INTO m FROM work_trial_models WHERE trial_id = t.trial_id AND status = 'running';
    -- Someone cancelled it.
    UPDATE work_trial_runs x SET status = 'skipped', reason = 'the run was stopped', updated_at = now(), cost_usd = trial_task_cost(x.trial_task_id, m.est_cost)
    WHERE x.trial_id = t.trial_id AND x.status = 'running' AND NOT EXISTS (
      SELECT 1 FROM tasks y WHERE y.task_id = x.trial_task_id AND y.status NOT IN ('completed', 'failed', 'cancelled'));
    SELECT count(*) FILTER (WHERE status = 'pass') AS ok, bool_or(status = 'fail') AS failed, bool_or(status = 'error') AS error,
      count(*) FILTER (WHERE status = 'open') AS open, count(*) FILTER (WHERE status IN ('running', 'checking')) AS busy,
      (array_agg(reason ORDER BY (status = 'fail') DESC, updated_at) FILTER (WHERE status IN ('fail', 'error')))[1] AS reason
    INTO n FROM work_trial_runs WHERE trial_id = t.trial_id AND position = m.position;

    IF n.failed OR n.error THEN
      UPDATE work_trial_models SET status = CASE WHEN n.failed THEN 'failed' ELSE 'error' END, note = n.reason WHERE trial_id = t.trial_id AND position = m.position;
      FOR v_task IN SELECT trial_task_id FROM work_trial_runs WHERE trial_id = t.trial_id AND status = 'running' LOOP
        PERFORM finish_trial_task(v_task, NULL, 'skipped', 'the model was wrong before');
      END LOOP;
      UPDATE work_trial_runs SET status = 'skipped', updated_at = now() WHERE trial_id = t.trial_id AND position = m.position AND status IN ('checking', 'open');
      -- The model at work until now was tried again and is no longer good enough.
      IF n.failed THEN
        UPDATE work_kinds SET assigned = NULL, assigned_at = NULL, assigned_basis = NULL WHERE kind_id = t.kind_id AND assigned = jsonb_build_object('provider', m.provider, 'model', m.model);
      END IF;
      SELECT min(position) INTO v_next FROM work_trial_models WHERE trial_id = t.trial_id AND status = 'waiting';
      IF v_next IS NULL THEN PERFORM end_work_trial(t.trial_id, 'none'); CONTINUE; END IF;
      UPDATE work_trial_models SET status = 'running' WHERE trial_id = t.trial_id AND position = v_next;
      UPDATE work_trial_runs SET position = v_next WHERE trial_id = t.trial_id AND status = 'waiting';
      CONTINUE;
    END IF;
    IF n.ok >= t.cases THEN
      UPDATE work_trial_models SET status = 'passed' WHERE trial_id = t.trial_id AND position = m.position;
      UPDATE work_kinds SET assigned = jsonb_build_object('provider', m.provider, 'model', m.model), assigned_at = clock_timestamp(), assigned_basis = t.basis WHERE kind_id = t.kind_id;
      PERFORM end_work_trial(t.trial_id, 'assigned');
      CONTINUE;
    END IF;
    v_spent := work_trial_spent(t.trial_id);
    IF v_spent >= t.max_cost_usd THEN PERFORM end_work_trial(t.trial_id, 'budget'); CONTINUE; END IF;
    -- A person's no would make further runs a waste.
    IF n.busy > 0 OR n.open >= 5 OR n.ok + n.open >= t.cases THEN CONTINUE; END IF;
    SELECT x.* INTO r FROM work_trial_runs x JOIN work_results w ON w.kind_id = t.kind_id AND w.task_id = x.task_id
    WHERE x.trial_id = t.trial_id AND x.status = 'waiting' AND work_verdict(w) <> 'checking' ORDER BY x.created_at LIMIT 1;
    IF NOT FOUND THEN CONTINUE; END IF;
    IF v_spent + m.est_cost > t.max_cost_usd THEN PERFORM end_work_trial(t.trial_id, 'budget'); CONTINUE; END IF;

    BEGIN
      SELECT * INTO STRICT l FROM tasks WHERE task_id = r.task_id;
      IF NOT (SELECT is_active FROM agents WHERE agent_id = t.agent_id) THEN RAISE EXCEPTION 'the agent is switched off'; END IF;
      -- Word for word what the agent was given. No policy generation: it is not a
      -- run under the agent's policy, and must not count in its success rate.
      INSERT INTO sessions (agent_id, project_id, goal, status)
      SELECT t.agent_id, project_id, format('Trying %s: %s', m.model, k.name), 'open' FROM sessions WHERE session_id = l.session_id RETURNING session_id INTO v_session;
      INSERT INTO tasks (session_id, agent_id, status, input) VALUES (v_session, t.agent_id, 'queued', l.input) RETURNING task_id INTO v_task;
      INSERT INTO execution_logs (task_id, step_number, role, content)
      SELECT v_task, 0, 'user', content FROM execution_logs WHERE task_id = l.task_id AND role = 'user' ORDER BY created_at, step_number LIMIT 1;
      INSERT INTO task_models (task_id, kind_id, trial, model) VALUES (v_task, t.kind_id, true, jsonb_build_object('provider', m.provider, 'model', m.model));
      UPDATE work_trial_runs SET status = 'running', trial_task_id = v_task, updated_at = now() WHERE run_id = r.run_id;
    EXCEPTION WHEN OTHERS THEN
      -- A trial must never stop the work.
      PERFORM end_work_trial(t.trial_id, 'stopped', SQLERRM);
    END;
  END LOOP;
END;
$fn$;

-- ---------------------------------------------------------------------------
-- At work: the assigned model does it, and the agent's own model is behind it
-- ---------------------------------------------------------------------------

-- Called by fn_next_step when a task takes its first turn. A chat is no kind of
-- work, and a model picked for this task stays.
CREATE FUNCTION allgres_private.use_work_model(p_task uuid)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE t tasks%ROWTYPE; k work_kinds%ROWTYPE;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM work_kinds WHERE assigned IS NOT NULL) THEN RETURN; END IF;
  SELECT * INTO t FROM tasks WHERE task_id = p_task;
  IF t.llm_override ?| '{provider,model}' OR EXISTS (SELECT 1 FROM task_models WHERE task_id = p_task) THEN RETURN; END IF;
  SELECT * INTO k FROM work_kinds WHERE kind_id = work_kind_of(t);
  -- While a trial runs, the agent's own model does the work the candidates are compared with.
  IF k.assigned IS NULL OR EXISTS (SELECT 1 FROM work_trials WHERE kind_id = k.kind_id AND status = 'running')
     OR cardinality(work_basis_changed(k.kind_id, k.assigned_basis)) > 0
     OR agent_model_issue(t.agent_id, k.assigned->>'provider', k.assigned->>'model') IS NOT NULL THEN RETURN; END IF;
  INSERT INTO task_models (task_id, kind_id, trial, model) VALUES (p_task, k.kind_id, false, k.assigned);
END;
$fn$;

CREATE FUNCTION allgres_private.complete_task_answer(p_task uuid, p_answer text)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_session uuid;
BEGIN
  UPDATE tasks SET status = 'completed', output = jsonb_build_object('answer', p_answer), step_count = step_count + 1, updated_at = now()
  WHERE task_id = p_task RETURNING session_id INTO v_session;
  UPDATE sessions SET final_answer = p_answer WHERE session_id = v_session;
  PERFORM maybe_complete_session(v_session);
END;
$fn$;

-- The agent's own model goes on with the same task: it sees what was done, so
-- nothing is done twice. False when no assigned model is at work on it.
CREATE FUNCTION allgres_private.raise_work_task(p_task uuid, p_state text, p_reason text)
RETURNS boolean LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_model jsonb; v_step int;
BEGIN
  UPDATE task_models SET state = p_state, reason = left(p_reason, 1000), updated_at = now()
  WHERE task_id = p_task AND NOT trial AND state IN ('using', 'held', 'checking') RETURNING model INTO v_model;
  IF NOT FOUND THEN RETURN false; END IF;
  UPDATE tasks SET step_count = step_count + 1, updated_at = now() WHERE task_id = p_task RETURNING step_count INTO v_step;
  PERFORM append_log(p_task, v_step, 'error', jsonb_build_object('raised_from', v_model->>'model', 'message',
    CASE WHEN p_state = 'wrong' THEN 'the final answer was checked and not accepted: ' ELSE 'another model could not go on: ' END || p_reason
    || '. Go on from here. Do not repeat what is already done.'));
  RETURN true;
END;
$fn$;

-- Errors the task's present model had: those before it took over are not its own.
CREATE FUNCTION allgres_private.task_error_count(p_task uuid)
RETURNS int LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT count(*)::int FROM execution_logs WHERE task_id = p_task AND role = 'error'
    AND step_number > COALESCE((SELECT max(step_number) FROM execution_logs WHERE task_id = p_task AND role = 'error' AND content ? 'raised_from'), -1)
$fn$;

-- Called by fn_submit_result with a final answer. NULL: complete the task.
-- 'checking': it waits for the check function. 'continue': refused.
CREATE FUNCTION allgres_private.hold_work_answer(p_task uuid, p_answer text)
RETURNS text LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE k work_kinds%ROWTYPE; v_issue text;
BEGIN
  SELECT w.* INTO k FROM work_kinds w JOIN task_models m USING (kind_id) WHERE m.task_id = p_task AND NOT m.trial AND m.state = 'using';
  IF NOT FOUND THEN RETURN NULL; END IF;
  v_issue := work_format_issue(k.answer_format, jsonb_build_object('answer', p_answer));
  IF v_issue IS NOT NULL THEN PERFORM raise_work_task(p_task, 'wrong', v_issue); RETURN 'continue'; END IF;
  UPDATE task_models SET state = CASE WHEN k.check_function_id IS NULL THEN 'accepted' ELSE 'held' END, answer = p_answer, updated_at = now() WHERE task_id = p_task;
  IF k.check_function_id IS NULL THEN RETURN NULL; END IF;
  UPDATE tasks SET step_count = step_count + 1, updated_at = now() WHERE task_id = p_task;
  RETURN 'checking';
END;
$fn$;

-- Part of fn_claim_work_checks: answers held back, and answers of candidates.
CREATE FUNCTION allgres_private.claim_model_checks(p_limit int)
RETURNS jsonb LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE r record; v_out jsonb := '[]'::jsonb;
BEGIN
  FOR r IN
    SELECT x.*, a.pg_role, f.sql_ident, f.is_active AND f.build_status = 'built' AS usable, f.build_status IN ('pending', 'building') AS building
    FROM (
      SELECT jsonb_build_object('held_task', m.task_id) AS ref, m.answer, t.input->>'goal' AS goal, t.agent_id, k.check_function_id, m.state = 'checking' AS stuck, m.updated_at AS at
      FROM task_models m JOIN tasks t USING (task_id) JOIN work_kinds k ON k.kind_id = m.kind_id
      WHERE t.status = 'running' AND (m.state = 'held' OR m.state = 'checking' AND m.updated_at < now() - interval '90 seconds')
      UNION ALL
      SELECT jsonb_build_object('model_trial', y.run_id), y.answer, t.input->>'goal', t.agent_id, k.check_function_id, y.check_at IS NOT NULL, y.updated_at
      FROM work_trial_runs y JOIN tasks t ON t.task_id = y.task_id JOIN work_trials w ON w.trial_id = y.trial_id JOIN work_kinds k ON k.kind_id = w.kind_id
      WHERE y.status = 'checking' AND (y.check_at IS NULL OR y.check_at < now() - interval '90 seconds')) x
    JOIN agents a USING (agent_id) LEFT JOIN functions f ON f.function_id = x.check_function_id
    ORDER BY x.at LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 4), 16))
  LOOP
    IF r.building AND NOT r.stuck THEN CONTINUE; END IF;
    IF r.stuck OR NOT COALESCE(r.usable, false) THEN
      PERFORM complete_model_check(r.ref, NULL, CASE WHEN r.stuck THEN 'the check did not finish' ELSE 'the check function cannot run' END);
      CONTINUE;
    END IF;
    IF r.ref ? 'held_task' THEN UPDATE task_models SET state = 'checking', updated_at = now() WHERE task_id = (r.ref->>'held_task')::uuid;
    ELSE UPDATE work_trial_runs SET check_at = now() WHERE run_id = (r.ref->>'model_trial')::uuid; END IF;
    v_out := v_out || jsonb_build_object('ref', r.ref, 'sql_ident', r.sql_ident, 'pg_role', r.pg_role,
      'args', jsonb_build_object('goal', r.goal, 'answer', r.answer, 'result', NULL, 'finished_at', now()));
  END LOOP;
  RETURN v_out;
END;
$fn$;

-- An answer the check could not judge is let through, as it is for any run.
CREATE FUNCTION allgres_private.complete_model_check(p_ref jsonb, p_pass boolean, p_reason text)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_task uuid := (p_ref->>'held_task')::uuid; m task_models%ROWTYPE;
BEGIN
  IF v_task IS NULL THEN
    UPDATE work_trial_runs SET status = CASE WHEN p_pass THEN 'pass' WHEN p_pass IS false THEN 'fail' ELSE 'open' END, reason = p_reason, updated_at = now()
    WHERE run_id = (p_ref->>'model_trial')::uuid AND status = 'checking';
    RETURN;
  END IF;
  -- Cancelled, or out of time, while it was checked.
  PERFORM 1 FROM tasks WHERE task_id = v_task AND status = 'running' FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;
  SELECT * INTO m FROM task_models WHERE task_id = v_task AND state IN ('held', 'checking') FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;
  IF p_pass IS false THEN PERFORM raise_work_task(v_task, 'wrong', COALESCE(NULLIF(btrim(p_reason), ''), 'the check refused it')); RETURN; END IF;
  UPDATE task_models SET state = 'accepted', reason = p_reason, updated_at = now() WHERE task_id = v_task;
  PERFORM complete_task_answer(v_task, m.answer);
  -- Judged already: not a second time.
  UPDATE work_results SET check_status = 'done', check_pass = p_pass, check_reason = p_reason, check_at = now() WHERE kind_id = m.kind_id AND task_id = v_task;
END;
$fn$;

-- ---------------------------------------------------------------------------
-- Keeping it right (docs/adaptive-execution.md, 6.3)
-- ---------------------------------------------------------------------------

-- Called by record_work_result: how the assigned model did. NULL when it was not
-- at work, or could not be reached.
CREATE FUNCTION allgres_private.record_assigned_run(p_kind uuid, p_task uuid)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_ok boolean;
BEGIN
  SELECT CASE m.state WHEN 'accepted' THEN true WHEN 'wrong' THEN false WHEN 'unreachable' THEN NULL ELSE CASE WHEN NOT task_model_unreachable(p_task) THEN false END END
  INTO v_ok FROM task_models m WHERE m.task_id = p_task AND NOT m.trial;
  IF v_ok IS NULL THEN RETURN; END IF;
  -- Only a person can tell a wrong answer of work without a check function:
  -- every tenth is put to one.
  UPDATE work_results w SET assigned_ok = v_ok, ask_person = v_ok AND k.check_function_id IS NULL AND (
      SELECT count(*) = 9 AND NOT bool_or(x.ask_person) FROM (SELECT o.ask_person FROM work_results o WHERE o.kind_id = p_kind AND o.task_id <> p_task AND o.assigned_ok ORDER BY o.finished_at DESC, o.task_id LIMIT 9) x)
  FROM work_kinds k WHERE k.kind_id = p_kind AND w.kind_id = p_kind AND w.task_id = p_task;
  IF NOT v_ok THEN PERFORM review_work_model(p_kind); END IF;
END;
$fn$;

-- As review_step_model: three wrong of the last twenty, or of the last twenty a
-- person judged, take it off, and the models above it that were approved with it
-- are tried on the money left.
CREATE FUNCTION allgres_private.review_work_model(p_kind uuid)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, allgres_public, pg_temp AS $fn$
DECLARE k work_kinds%ROWTYPE; t work_trials%ROWTYPE; v_wrong int; v_of int; v_position int; v_models jsonb; v_left numeric; v_new uuid; v_note text;
BEGIN
  SELECT * INTO k FROM work_kinds WHERE kind_id = p_kind FOR UPDATE;
  IF k.assigned IS NULL THEN RETURN; END IF;
  WITH w AS (
    SELECT finished_at, task_id, NOT assigned_ok OR person_correct IS false AS wrong, person_correct IS NOT NULL AS judged
    FROM work_results JOIN task_models m USING (task_id) WHERE work_results.kind_id = p_kind AND assigned_ok IS NOT NULL AND m.model = k.assigned AND finished_at >= k.assigned_at),
  n AS (
    SELECT count(*) FILTER (WHERE wrong) AS wrong, count(*) AS runs FROM (SELECT wrong FROM w ORDER BY finished_at DESC, task_id LIMIT 20) a
    UNION ALL
    SELECT count(*) FILTER (WHERE wrong), count(*) FROM (SELECT wrong FROM w WHERE judged ORDER BY finished_at DESC, task_id LIMIT 20) b)
  SELECT wrong, runs INTO v_wrong, v_of FROM n ORDER BY wrong DESC, runs LIMIT 1;
  IF v_wrong < 3 THEN RETURN; END IF;
  UPDATE work_kinds SET assigned = NULL, assigned_at = NULL, assigned_basis = NULL WHERE kind_id = p_kind;

  SELECT x.* INTO t FROM work_trials x JOIN work_trial_models m USING (trial_id)
  WHERE x.kind_id = p_kind AND x.status = 'assigned' AND m.status = 'passed' AND m.provider = k.assigned->>'provider' AND m.model = k.assigned->>'model' ORDER BY x.created_at DESC LIMIT 1;
  SELECT position INTO v_position FROM work_trial_models WHERE trial_id = t.trial_id AND status = 'passed';
  SELECT jsonb_agg(jsonb_build_object('provider', provider, 'model', model)) INTO v_models FROM work_trial_models WHERE trial_id = t.trial_id AND position > v_position;
  v_left := t.max_cost_usd - work_trial_spent(t.trial_id);
  IF v_models IS NULL THEN v_note := 'no other approved model';
  ELSIF v_left <= 0 THEN v_note := 'the budget is used up';
  ELSE
    BEGIN
      v_new := (fn_work_trial_start(p_kind, v_models, t.cases, v_left, t.started_by)->>'trial_id')::uuid;
      UPDATE work_trials SET follows = t.trial_id, known = t.known WHERE trial_id = v_new;
    EXCEPTION WHEN raise_exception THEN v_note := SQLERRM; END;
  END IF;
  UPDATE work_kinds SET slipped = k.assigned || jsonb_build_object('wrong', v_wrong, 'of', v_of, 'at', now(), 'trying', v_new IS NOT NULL, 'note', v_note) WHERE kind_id = p_kind;
  PERFORM audit('work.slipped', jsonb_build_object('kind_id', p_kind, 'model', k.assigned, 'wrong', v_wrong, 'of', v_of, 'trial_id', v_new, 'note', v_note));
END;
$fn$;

-- ---------------------------------------------------------------------------
-- What the dashboard shows and does
-- ---------------------------------------------------------------------------

-- As step_new_models: said only, none is asked before a person starts a trial.
CREATE FUNCTION allgres_private.work_new_models(p_kind uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = allgres_private, pg_temp AS $fn$
DECLARE t work_trials%ROWTYPE; v_own jsonb; v_now jsonb; v_prices jsonb; v_tokens jsonb; v_cost numeric; v_key text;
BEGIN
  SELECT * INTO t FROM work_trials WHERE kind_id = p_kind ORDER BY created_at DESC LIMIT 1;
  IF t.trial_id IS NULL OR t.status = 'running' THEN RETURN '[]'; END IF;
  v_prices := model_prices();
  IF v_prices = t.known THEN RETURN '[]'; END IF;
  v_own := work_own_model(p_kind);
  v_now := COALESCE((SELECT assigned FROM work_kinds WHERE kind_id = p_kind), v_own);
  v_key := (v_now->>'provider') || ' / ' || (v_now->>'model');
  v_tokens := work_usual_tokens(p_kind);
  SELECT llm_call_cost(provider_id, v_now->>'model', v_tokens) INTO v_cost FROM llm_providers WHERE name = v_now->>'provider';
  RETURN COALESCE((WITH changed AS MATERIALIZED (SELECT key FROM jsonb_each(v_prices) e
      WHERE e.value IS DISTINCT FROM t.known->e.key OR v_prices->v_key IS DISTINCT FROM t.known->v_key)
    SELECT jsonb_agg(jsonb_build_object('provider', p.name, 'model', m.model, 'est_cost', x.cost) ORDER BY x.cost, p.name, m.model)
    FROM llm_models m JOIN llm_providers p USING (provider_id) JOIN changed ON changed.key = p.name || ' / ' || m.model
    CROSS JOIN LATERAL (SELECT llm_call_cost(p.provider_id, m.model, v_tokens) AS cost OFFSET 0) x
    WHERE x.cost < v_cost AND (p.name, m.model) IS DISTINCT FROM (v_own->>'provider', v_own->>'model')
      AND agent_model_issue(t.agent_id, p.name, m.model) IS NULL
      AND NOT EXISTS (SELECT 1 FROM work_trial_models o JOIN work_trials z USING (trial_id)
        WHERE z.kind_id = p_kind AND z.basis = t.basis AND o.provider = p.name AND o.model = m.model AND o.status = 'failed')), '[]'::jsonb);
END;
$fn$;

-- In the shape of step_trial_json: position 0 is the agent's own model.
CREATE FUNCTION allgres_private.work_trial_json(p_trial uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  WITH r AS (
    SELECT x.*, left(l.input->>'goal', 600) AS goal, left(CASE WHEN w.person_correct IS false THEN w.expected ELSE l.output->>'answer' END, 1500) AS original
    FROM work_trial_runs x JOIN work_trials z USING (trial_id) JOIN tasks l ON l.task_id = x.task_id JOIN work_results w ON w.kind_id = z.kind_id AND w.task_id = x.task_id WHERE x.trial_id = p_trial)
  SELECT jsonb_build_object('trial_id', t.trial_id, 'status', t.status, 'note', t.note, 'cases', t.cases, 'max_cost_usd', t.max_cost_usd,
    'created_at', t.created_at, 'ended_at', t.ended_at, 'started_by', u.username, 'spent_usd', work_trial_spent(p_trial),
    'left_out', (SELECT count(*) FROM r WHERE status = 'skipped' AND reason LIKE 'trial: %'),
    'waiting', (SELECT count(*) FROM r WHERE status IN ('waiting', 'running', 'checking')),
    'open', COALESCE((SELECT jsonb_agg(jsonb_build_object('run_id', run_id, 'goal', goal, 'answer', left(answer, 1500), 'original', original, 'reason', reason) ORDER BY created_at) FROM r WHERE status = 'open'), '[]'::jsonb),
    'models', jsonb_build_array(t.own || jsonb_build_object('position', 0, 'est_cost', t.own_cost, 'status', CASE t.status WHEN 'own_failed' THEN 'failed' ELSE 'at_work' END, 'note', NULL))
      || (SELECT jsonb_agg(jsonb_build_object('position', m.position, 'provider', m.provider, 'model', m.model, 'status', m.status, 'note', m.note, 'est_cost', m.est_cost,
          'right', x.ok, 'asked', x.asked, 'cost_usd', x.cost, 'wrong', x.wrong) ORDER BY m.position)
        FROM work_trial_models m CROSS JOIN LATERAL (
          SELECT count(*) FILTER (WHERE status = 'pass') AS ok, count(trial_task_id) AS asked,
            COALESCE(sum(CASE WHEN status = 'running' THEN trial_task_cost(trial_task_id, m.est_cost) ELSE cost_usd END), 0) AS cost,
            jsonb_agg(jsonb_build_object('input', goal, 'answer', left(answer, 600), 'expected', original, 'reason', reason)) FILTER (WHERE status IN ('fail', 'error')) AS wrong
          FROM r WHERE r.position = m.position) x WHERE m.trial_id = p_trial))
  FROM work_trials t LEFT JOIN users u ON u.user_id = t.started_by WHERE t.trial_id = p_trial
$fn$;

CREATE FUNCTION allgres_private.work_models_json(p_kind uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = allgres_private, pg_temp AS $fn$
DECLARE k work_kinds%ROWTYPE; v_agent uuid := work_agent(p_kind); v_own jsonb := work_own_model(p_kind); v_tokens jsonb := work_usual_tokens(p_kind); v_cost numeric;
BEGIN
  SELECT * INTO k FROM work_kinds WHERE kind_id = p_kind;
  SELECT llm_call_cost(provider_id, v_own->>'model', v_tokens) INTO v_cost FROM llm_providers WHERE name = v_own->>'provider';
  RETURN jsonb_build_object('own', jsonb_build_object('provider', v_own->>'provider', 'model', v_own->>'model', 'est_cost', v_cost),
    'assigned', k.assigned, 'assigned_at', k.assigned_at, 'slipped', k.slipped, 'issue', work_trial_issue(p_kind),
    'changed', CASE WHEN k.assigned IS NULL THEN '[]'::jsonb ELSE to_jsonb(work_basis_changed(p_kind, k.assigned_basis)) END,
    'new_models', work_new_models(p_kind),
    'candidates', COALESCE((SELECT jsonb_agg(jsonb_build_object('provider', p.name, 'model', m.model, 'est_cost', x.cost,
        'issue', CASE WHEN x.cost IS NULL THEN 'no_price' WHEN x.cost >= v_cost THEN 'not_cheaper'
          WHEN agent_model_issue(v_agent, p.name, m.model) IS NOT NULL THEN 'not_allowed' END) ORDER BY x.cost NULLS LAST, p.name, m.model)
      FROM llm_models m JOIN llm_providers p USING (provider_id) CROSS JOIN LATERAL (SELECT llm_call_cost(p.provider_id, m.model, v_tokens) AS cost) x
      WHERE p.purpose = 'chat' AND p.is_enabled AND m.is_enabled AND (p.name, m.model) IS DISTINCT FROM (v_own->>'provider', v_own->>'model')), '[]'::jsonb),
    'trials', COALESCE((SELECT jsonb_agg(work_trial_json(trial_id) ORDER BY created_at DESC)
      FROM (SELECT trial_id, created_at FROM work_trials WHERE kind_id = p_kind ORDER BY created_at DESC LIMIT 5) t), '[]'::jsonb));
END;
$fn$;

CREATE FUNCTION allgres_public.fn_work_trial_stop(p_trial uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  PERFORM 1 FROM work_trials WHERE trial_id = p_trial AND status = 'running' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'this trial is not running' USING ERRCODE = 'P0001'; END IF;
  PERFORM end_work_trial(p_trial, 'stopped');
  RETURN jsonb_build_object('ok', true);
END;
$fn$;

-- A person's word on a candidate's answer that says it in other words.
CREATE FUNCTION allgres_public.fn_work_trial_judge(p_run uuid, p_correct boolean, p_user uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE r work_trial_runs%ROWTYPE;
BEGIN
  IF p_correct IS NULL THEN RAISE EXCEPTION 'say whether it is right' USING ERRCODE = 'P0001'; END IF;
  UPDATE work_trial_runs SET status = CASE WHEN p_correct THEN 'pass' ELSE 'fail' END, person = p_correct, person_user_id = p_user, updated_at = now(),
    reason = CASE WHEN p_correct THEN reason ELSE 'a person marked its answer as wrong' END
  WHERE run_id = p_run AND status = 'open' RETURNING * INTO r;
  IF NOT FOUND THEN RAISE EXCEPTION 'this answer does not wait for a person' USING ERRCODE = 'P0001'; END IF;
  PERFORM record_decision('work_result', (SELECT 'Work: ' || k.name || E'\nGoal: ' || left(l.input->>'goal', 1500) FROM work_trials t JOIN work_kinds k USING (kind_id), tasks l
      WHERE t.trial_id = r.trial_id AND l.task_id = r.task_id) || E'\nAnswer: ' || left(r.answer, 2000),
    CASE WHEN p_correct THEN 'right' ELSE 'wrong' END, 'human', p_user, 'self', 'work_trial_run', p_run, '{}'::jsonb);
  RETURN jsonb_build_object('ok', true);
END;
$fn$;

-- Back to the agent's own model.
CREATE FUNCTION allgres_public.fn_work_unassign(p_kind uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  UPDATE work_kinds SET assigned = NULL, assigned_at = NULL, assigned_basis = NULL WHERE kind_id = p_kind AND assigned IS NOT NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'this work already runs on the agent''s own model' USING ERRCODE = 'P0001'; END IF;
  PERFORM audit('work.unassign', jsonb_build_object('kind_id', p_kind));
  RETURN jsonb_build_object('ok', true);
END;
$fn$;

CREATE FUNCTION allgres_public.fn_work_dismiss_models(p_kind uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  UPDATE work_trials SET known = model_prices() WHERE trial_id = (SELECT trial_id FROM work_trials WHERE kind_id = p_kind ORDER BY created_at DESC LIMIT 1);
  IF NOT FOUND THEN RAISE EXCEPTION 'no model was tried on this work yet' USING ERRCODE = 'P0001'; END IF;
  RETURN jsonb_build_object('ok', true);
END;
$fn$;

-- A person has the page open: what it says is no news on Home any more.
CREATE FUNCTION allgres_private.work_news_seen(p_kind uuid)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  UPDATE work_trials SET seen = true WHERE kind_id = p_kind AND status <> 'running' AND NOT seen;
  UPDATE work_kinds SET slipped = slipped || '{"seen":true}' WHERE kind_id = p_kind AND NOT slipped ? 'seen';
END;
$fn$;

-- What Home says about the models of kinds of work.
CREATE FUNCTION allgres_private.work_news()
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT COALESCE(jsonb_agg(jsonb_build_object('kind_id', k.kind_id, 'name', k.name, 'what', n.what, 'count', n.count, 'model', n.model) ORDER BY k.name, n.what), '[]'::jsonb)
  FROM work_kinds k CROSS JOIN LATERAL (
    SELECT 'trial_' || t.status AS what, NULL::bigint AS count, (SELECT model FROM work_trial_models m WHERE m.trial_id = t.trial_id AND m.status = 'passed') AS model
      FROM work_trials t WHERE t.kind_id = k.kind_id AND t.status <> 'running' AND NOT t.seen
    UNION ALL
    SELECT 'judge', count(*), NULL FROM work_trial_runs r JOIN work_trials t USING (trial_id) WHERE t.kind_id = k.kind_id AND t.status = 'running' AND r.status = 'open' HAVING count(*) > 0
    UNION ALL
    SELECT 'slipped', NULL, k.slipped->>'model' WHERE k.slipped IS NOT NULL AND NOT k.slipped ? 'seen'
    UNION ALL
    SELECT 'ask', count(*), NULL FROM work_results w WHERE w.kind_id = k.kind_id AND w.ask_person AND w.person_correct IS NULL HAVING count(*) > 0
    UNION ALL
    SELECT 'changed', NULL, k.assigned->>'model' WHERE k.assigned IS NOT NULL AND cardinality(work_basis_changed(k.kind_id, k.assigned_basis)) > 0
    UNION ALL
    SELECT 'new_models', jsonb_array_length(m), m->0->>'model' FROM (SELECT work_new_models(k.kind_id) AS m
      WHERE EXISTS (SELECT 1 FROM work_trials t WHERE t.kind_id = k.kind_id) OFFSET 0) y WHERE m <> '[]'::jsonb) n
$fn$;

SELECT pg_catalog.pg_extension_config_dump('allgres_private.work_trials', '');
SELECT pg_catalog.pg_extension_config_dump('allgres_private.work_trial_models', '');
SELECT pg_catalog.pg_extension_config_dump('allgres_private.work_trial_runs', '');
SELECT pg_catalog.pg_extension_config_dump('allgres_private.task_models', '');
