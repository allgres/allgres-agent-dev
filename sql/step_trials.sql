-- The cheapest model that can do a procedure's model step
-- (docs/adaptive-execution.md, 5 and 6.2; docs/procedures.md, "A cheaper model
-- for a step").
--
-- Every answered step leaves a case: its input, and the answer. A person marks
-- cases right or wrong, or a check function judges answers. An administrator
-- starts a trial: which models, how many cases, how much money. Until then no
-- other model is ever asked. The step's own model goes first, then the others
-- from the cheapest up; the first to get every case right is assigned to the
-- step. One wrong answer ends that model's turn.

CREATE TABLE allgres_private.step_cases (
  case_id        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  procedure_id   uuid NOT NULL,
  step           text NOT NULL,
  -- NULL for a case a person wrote. Deleted with the run it came from.
  task_id        uuid REFERENCES allgres_private.tasks(task_id) ON DELETE CASCADE,
  agent_id       uuid REFERENCES allgres_private.agents(agent_id) ON DELETE SET NULL,
  input          jsonb NOT NULL,
  input_hash     text NOT NULL,
  answer         jsonb,
  -- The right answer, from a person.
  expected       jsonb,
  person_correct boolean,
  person_user_id uuid REFERENCES allgres_private.users(user_id) ON DELETE SET NULL,
  created_at     timestamptz NOT NULL DEFAULT now(),
  -- One answer in ten of a step without a check function is put to a person.
  ask_person     boolean NOT NULL DEFAULT false,
  updated_at     timestamptz NOT NULL DEFAULT now(),
  UNIQUE (procedure_id, step, input_hash),
  FOREIGN KEY (procedure_id, step) REFERENCES allgres_private.procedure_steps ON DELETE CASCADE
);
CREATE INDEX step_cases_recent_idx ON allgres_private.step_cases (procedure_id, step, updated_at DESC);
CREATE INDEX step_cases_ask_idx ON allgres_private.step_cases (procedure_id, step) WHERE ask_person AND person_correct IS NULL;
CREATE INDEX step_cases_task_idx ON allgres_private.step_cases (task_id);

CREATE TABLE allgres_private.step_trials (
  trial_id     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  procedure_id uuid NOT NULL,
  step         text NOT NULL,
  -- Whose allowed models hold, and as whom the check function runs.
  agent_id     uuid NOT NULL REFERENCES allgres_private.agents(agent_id) ON DELETE CASCADE,
  -- assigned: a cheaper model was found. none: no candidate got every case right.
  -- own_failed: the step's own model did not, so the cases or the step are in
  -- doubt. budget, error, stopped: ended before there was a result.
  status       text NOT NULL DEFAULT 'running'
               CHECK (status IN ('running', 'assigned', 'none', 'own_failed', 'budget', 'error', 'stopped')),
  note         text,
  cases        int NOT NULL CHECK (cases BETWEEN 5 AND 200),
  max_cost_usd numeric NOT NULL CHECK (max_cost_usd > 0),
  started_by   uuid REFERENCES allgres_private.users(user_id) ON DELETE SET NULL,
  -- The trial whose model was taken off again: this one goes on with the models
  -- above it, on what is left of the same money.
  follows      uuid REFERENCES allgres_private.step_trials(trial_id) ON DELETE SET NULL,
  -- The prices of all models when it started, or when a person last said "not
  -- now": what differs from them is news (step_new_models).
  known        jsonb NOT NULL DEFAULT '{}'::jsonb,
  -- An ended trial is news on Home until someone has opened the step.
  seen         boolean NOT NULL DEFAULT false,
  -- Not now(): the newest one must be certain, also between two of one transaction.
  created_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
  ended_at     timestamptz,
  FOREIGN KEY (procedure_id, step) REFERENCES allgres_private.procedure_steps ON DELETE CASCADE
);
CREATE UNIQUE INDEX step_trials_running_idx ON allgres_private.step_trials (procedure_id, step) WHERE status = 'running';
CREATE INDEX step_trials_step_idx ON allgres_private.step_trials (procedure_id, step, created_at DESC);

-- Position 0 is the step's own model.
CREATE TABLE allgres_private.step_trial_models (
  trial_id   uuid NOT NULL REFERENCES allgres_private.step_trials(trial_id) ON DELETE CASCADE,
  position   int NOT NULL,
  provider   text NOT NULL,
  model      text NOT NULL,
  llm_config jsonb NOT NULL,
  -- What one call is expected to cost, from the step's usual tokens.
  est_cost   numeric NOT NULL,
  status     text NOT NULL DEFAULT 'waiting'
             CHECK (status IN ('waiting', 'running', 'passed', 'failed', 'unclear', 'error', 'not_cheaper', 'not_tried')),
  note       text,
  PRIMARY KEY (trial_id, position)
);

-- One case put to one model. Also the queue of trial calls: they belong to no
-- task, so they are in no agent's numbers and no schedule's budget.
CREATE TABLE allgres_private.step_trial_answers (
  answer_id  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  trial_id   uuid NOT NULL,
  position   int NOT NULL,
  case_id    uuid NOT NULL REFERENCES allgres_private.step_cases(case_id) ON DELETE CASCADE,
  status     text NOT NULL DEFAULT 'queued'
             CHECK (status IN ('queued', 'in_flight', 'check_queued', 'checking', 'pass', 'fail', 'unclear', 'error', 'skipped')),
  attempts   int NOT NULL DEFAULT 0,
  not_before timestamptz NOT NULL DEFAULT now(),
  answer     text,
  reason     text,
  -- A call whose cost the provider did not tell, or that never came back,
  -- counts as what was expected.
  cost_usd   numeric NOT NULL DEFAULT 0,
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (trial_id, position, case_id),
  FOREIGN KEY (trial_id, position) REFERENCES allgres_private.step_trial_models ON DELETE CASCADE
);
CREATE INDEX step_trial_answers_open_idx ON allgres_private.step_trial_answers (status, updated_at)
  WHERE status IN ('queued', 'in_flight', 'check_queued', 'checking');
CREATE INDEX step_trial_answers_case_idx ON allgres_private.step_trial_answers (case_id);

-- ---------------------------------------------------------------------------
-- Cases
-- ---------------------------------------------------------------------------

-- Called when a step got its answer. The newest 200 that no person judged and
-- no trial used are kept.
CREATE FUNCTION allgres_private.record_step_case(p_wait uuid, p_answer jsonb)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE w procedure_waits%ROWTYPE; c procedure_calls%ROWTYPE; v_since int;
BEGIN
  SELECT * INTO STRICT w FROM procedure_waits WHERE wait_id = p_wait;
  SELECT * INTO STRICT c FROM procedure_calls WHERE call_id = w.call_id;
  IF is_model_trial(c.task_id) THEN RETURN; END IF;
  INSERT INTO step_cases AS s (procedure_id, step, task_id, agent_id, input, input_hash, answer)
  VALUES (c.procedure_id, w.step, c.task_id, c.agent_id, w.input, w.input_hash, p_answer)
  ON CONFLICT (procedure_id, step, input_hash) DO UPDATE SET answer = EXCLUDED.answer, task_id = EXCLUDED.task_id,
    agent_id = EXCLUDED.agent_id, updated_at = now() WHERE s.person_correct IS NULL AND s.expected IS NULL;
  DELETE FROM step_cases s WHERE s.case_id IN (
    SELECT x.case_id FROM step_cases x WHERE x.procedure_id = c.procedure_id AND x.step = w.step
      AND x.person_correct IS NULL AND x.expected IS NULL ORDER BY x.updated_at DESC OFFSET 200)
    AND NOT EXISTS (SELECT 1 FROM step_trial_answers a WHERE a.case_id = s.case_id);
  -- Nothing but a person can tell a wrong answer of such a step.
  UPDATE procedure_steps s SET since_asked = since_asked + 1 FROM procedures p
  WHERE s.procedure_id = c.procedure_id AND s.step = w.step AND s.check_function_id IS NULL AND p.procedure_id = s.procedure_id AND NOT p.is_draft
  RETURNING s.since_asked INTO v_since;
  IF v_since >= 10 THEN
    UPDATE step_cases SET ask_person = true WHERE procedure_id = c.procedure_id AND step = w.step AND input_hash = w.input_hash
      AND person_correct IS NULL AND expected IS NULL AND NOT ask_person;
    IF FOUND THEN UPDATE procedure_steps SET since_asked = 0 WHERE procedure_id = c.procedure_id AND step = w.step; END IF;
  END IF;
EXCEPTION WHEN OTHERS THEN
  -- Keeping a case must never stop the run.
  PERFORM audit('procedures.steps.case_failed', jsonb_build_object('wait_id', p_wait, 'error', left(SQLERRM, 300)));
END;
$fn$;

-- Without a check function an answer must equal the right one: the same text,
-- or the same value in every field of the format. NULL when it does, else why not.
CREATE FUNCTION allgres_private.step_answer_differs(p_format jsonb, p_expected jsonb, p_answer jsonb)
RETURNS text LANGUAGE plpgsql IMMUTABLE SET search_path = allgres_private, pg_temp AS $fn$
DECLARE k text;
BEGIN
  IF COALESCE(p_format->>'type', 'text') = 'text' THEN
    RETURN CASE WHEN p_expected IS DISTINCT FROM p_answer THEN 'not the right answer' END;
  END IF;
  FOR k IN SELECT jsonb_object_keys(p_format->'fields') ORDER BY 1 LOOP
    IF NULLIF(p_expected->k, 'null'::jsonb) IS DISTINCT FROM NULLIF(p_answer->k, 'null'::jsonb) THEN
      RETURN format('field "%s" is not right', k);
    END IF;
  END LOOP;
  RETURN NULL;
END;
$fn$;

-- p_case NULL adds a case a person wrote. p_correct true: the answer that is
-- there is the right one; false: it is not, p_expected may say what is.
CREATE FUNCTION allgres_public.fn_step_case_save(
  p_procedure_id uuid, p_step text, p_case uuid DEFAULT NULL, p_correct boolean DEFAULT NULL,
  p_expected text DEFAULT NULL, p_input jsonb DEFAULT NULL, p_user uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE s procedure_steps%ROWTYPE; c step_cases%ROWTYPE; v_read jsonb; v_expected jsonb; v_input jsonb := NULLIF(p_input, 'null'::jsonb); v_id uuid := p_case;
BEGIN
  SELECT * INTO s FROM procedure_steps WHERE procedure_id = p_procedure_id AND step = p_step;
  IF NOT FOUND THEN RAISE EXCEPTION 'step not found' USING ERRCODE = 'P0001'; END IF;
  IF NULLIF(btrim(p_expected), '') IS NOT NULL THEN
    v_read := infer_read_answer(s.answer_format, p_expected);
    IF v_read ? 'issue' THEN RAISE EXCEPTION 'the right answer does not fit the step: %', v_read->>'issue' USING ERRCODE = 'P0001'; END IF;
    v_expected := v_read->'answer';
  END IF;
  IF p_case IS NULL THEN
    IF v_input IS NULL OR v_input = '""'::jsonb THEN RAISE EXCEPTION 'a case needs an input' USING ERRCODE = 'P0001'; END IF;
    IF length(v_input::text) > 200000 THEN RAISE EXCEPTION 'the input is too long (at most 200000 characters)' USING ERRCODE = 'P0001'; END IF;
    IF v_expected IS NULL AND s.check_function_id IS NULL THEN
      RAISE EXCEPTION 'give the right answer, or set a check function on the step' USING ERRCODE = 'P0001';
    END IF;
    IF EXISTS (SELECT 1 FROM step_cases WHERE procedure_id = p_procedure_id AND step = p_step AND input_hash = infer_input_hash(v_input)) THEN
      RAISE EXCEPTION 'there is a case with this input already' USING ERRCODE = 'P0001';
    END IF;
    INSERT INTO step_cases (procedure_id, step, input, input_hash, expected, person_user_id)
    VALUES (p_procedure_id, p_step, v_input, infer_input_hash(v_input), v_expected, p_user) RETURNING case_id INTO v_id;
  ELSE
    IF p_correct IS NULL THEN RAISE EXCEPTION 'say whether it is right' USING ERRCODE = 'P0001'; END IF;
    SELECT * INTO c FROM step_cases WHERE case_id = p_case AND procedure_id = p_procedure_id AND step = p_step FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'case not found' USING ERRCODE = 'P0001'; END IF;
    IF c.answer IS NULL AND (p_correct OR v_expected IS NULL) THEN RAISE EXCEPTION 'this case has no answer to judge' USING ERRCODE = 'P0001'; END IF;
    IF NOT p_correct AND v_expected IS NOT NULL AND c.answer IS NOT NULL AND step_answer_differs(s.answer_format, v_expected, c.answer) IS NULL THEN
      RAISE EXCEPTION 'that is the answer marked wrong' USING ERRCODE = 'P0001';
    END IF;
    UPDATE step_cases SET person_correct = CASE WHEN c.answer IS NOT NULL THEN p_correct END, person_user_id = p_user,
      expected = CASE WHEN p_correct THEN c.answer ELSE v_expected END WHERE case_id = p_case;
    IF c.answer IS NOT NULL AND c.person_correct IS DISTINCT FROM p_correct THEN
      PERFORM record_decision('work_result', 'Work: ' || left(s.instructions, 1000) || E'\nInput: ' || left(c.input::text, 1500) || E'\nAnswer: ' || left(c.answer::text, 1200),
        CASE WHEN p_correct THEN 'right' ELSE 'wrong' END, 'human', p_user, 'self', 'step_case', p_case,
        CASE WHEN c.person_correct IS NULL THEN '{}'::jsonb ELSE '{"changed_mind":true}'::jsonb END);
    END IF;
  END IF;
  IF p_correct IS false THEN PERFORM review_step_model(p_procedure_id, p_step); END IF;
  RETURN jsonb_build_object('ok', true, 'case_id', v_id);
END;
$fn$;

CREATE FUNCTION allgres_public.fn_step_case_delete(p_case uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  IF EXISTS (SELECT 1 FROM step_trial_answers JOIN step_trials t USING (trial_id) WHERE case_id = p_case AND t.status = 'running') THEN
    RAISE EXCEPTION 'a running trial uses this case' USING ERRCODE = 'P0001';
  END IF;
  DELETE FROM step_cases WHERE case_id = p_case;
  IF NOT FOUND THEN RAISE EXCEPTION 'case not found' USING ERRCODE = 'P0001'; END IF;
  RETURN jsonb_build_object('ok', true);
END;
$fn$;

-- ---------------------------------------------------------------------------
-- What there is to choose from
-- ---------------------------------------------------------------------------

-- The model a step runs on without an assignment, for one agent.
CREATE FUNCTION allgres_private.step_own_model(p_procedure_id uuid, p_step text, p_agent uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT sanitize_llm_config(COALESCE((SELECT llm_config FROM policies WHERE agent_id = p_agent), '{}'::jsonb)
    || COALESCE(s.llm_config, p.llm_override, '{}'::jsonb))
  FROM procedure_steps s JOIN procedures p USING (procedure_id) WHERE s.procedure_id = p_procedure_id AND s.step = p_step
$fn$;

-- Tokens of one call: the average of the last 100 answered, else a guess from
-- the length of the text.
CREATE FUNCTION allgres_private.step_usual_tokens(p_procedure_id uuid, p_step text)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT CASE WHEN u.n > 0 THEN jsonb_build_object('prompt_tokens', u.p, 'completion_tokens', u.c)
    ELSE jsonb_build_object('prompt_tokens', (SELECT ceil((length(s.instructions) + 200 + COALESCE((
        SELECT avg(length(input::text)) FROM step_cases WHERE procedure_id = p_procedure_id AND step = p_step), 0)) / 3.0)
      FROM procedure_steps s WHERE s.procedure_id = p_procedure_id AND s.step = p_step), 'completion_tokens', 300) END
  FROM (SELECT count(*) AS n, avg(prompt_tokens) AS p, avg(completion_tokens) AS c FROM (
    SELECT prompt_tokens, completion_tokens FROM outbound_calls
    WHERE kind = 'infer' AND procedure_id = p_procedure_id AND procedure_step = p_step AND prompt_tokens IS NOT NULL
    ORDER BY created_at DESC LIMIT 100) x) u
$fn$;

CREATE FUNCTION allgres_private.step_usable_cases(p_procedure_id uuid, p_step text)
RETURNS TABLE (case_id uuid, rank bigint) LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT c.case_id, row_number() OVER (ORDER BY (c.expected IS NOT NULL) DESC, c.updated_at DESC, c.case_id)
  FROM step_cases c JOIN procedure_steps s USING (procedure_id, step)
  WHERE c.procedure_id = p_procedure_id AND c.step = p_step AND (s.check_function_id IS NOT NULL OR c.expected IS NOT NULL)
$fn$;

CREATE FUNCTION allgres_private.step_trial_json(p_trial uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT jsonb_build_object('trial_id', t.trial_id, 'status', t.status, 'note', t.note, 'cases', t.cases, 'agent', a.name,
    'max_cost_usd', t.max_cost_usd, 'created_at', t.created_at, 'ended_at', t.ended_at, 'started_by', u.username,
    'spent_usd', (SELECT COALESCE(sum(cost_usd), 0) FROM step_trial_answers WHERE trial_id = p_trial),
    'models', (SELECT jsonb_agg(jsonb_build_object('position', m.position, 'provider', m.provider, 'model', m.model, 'status', m.status,
        'note', m.note, 'est_cost', m.est_cost, 'right', x.ok, 'asked', x.asked, 'cost_usd', x.cost,
        'wrong', (SELECT jsonb_agg(jsonb_build_object('input', left(CASE WHEN jsonb_typeof(c.input) = 'string' THEN c.input #>> '{}' ELSE c.input::text END, 600),
            'answer', left(w.answer, 600), 'expected', c.expected, 'reason', w.reason))
          FROM step_trial_answers w JOIN step_cases c USING (case_id)
          WHERE w.trial_id = p_trial AND w.position = m.position AND w.status IN ('fail', 'unclear', 'error'))) ORDER BY m.position)
      FROM step_trial_models m CROSS JOIN LATERAL (
        SELECT count(*) FILTER (WHERE status = 'pass') AS ok, count(*) FILTER (WHERE attempts > 0) AS asked, COALESCE(sum(cost_usd), 0) AS cost
        FROM step_trial_answers r WHERE r.trial_id = p_trial AND r.position = m.position) x
      WHERE m.trial_id = p_trial))
  FROM step_trials t JOIN agents a USING (agent_id) LEFT JOIN users u ON u.user_id = t.started_by WHERE t.trial_id = p_trial
$fn$;

-- Everything the step's page shows. p_agent: for whom; else the agent whose run
-- asked the step last, else one that may run the procedure.
CREATE FUNCTION allgres_public.fn_step_get(p_procedure_id uuid, p_step text, p_agent uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE s procedure_steps%ROWTYPE; v_agents jsonb; v_agent uuid := p_agent; v_own jsonb; v_tokens jsonb; v_own_cost numeric;
BEGIN
  SELECT * INTO s FROM procedure_steps WHERE procedure_id = p_procedure_id AND step = p_step;
  IF NOT FOUND THEN RAISE EXCEPTION 'step not found' USING ERRCODE = 'P0001'; END IF;
  SELECT jsonb_agg(jsonb_build_object('agent_id', a.agent_id, 'name', a.name) ORDER BY x.last DESC NULLS LAST, a.name) INTO v_agents
  FROM agents a CROSS JOIN LATERAL (
    SELECT max(updated_at) AS last FROM step_cases c WHERE c.procedure_id = p_procedure_id AND c.step = p_step AND c.agent_id = a.agent_id) x
  WHERE x.last IS NOT NULL OR EXISTS (SELECT 1 FROM permissions g JOIN procedures p ON p.procedure_id = p_procedure_id
    WHERE g.agent_id = a.agent_id AND g.resource_type = 'procedure' AND g.resource_ref = p.name);
  v_agent := COALESCE(v_agent, (v_agents->0->>'agent_id')::uuid);
  v_own := step_own_model(p_procedure_id, p_step, v_agent);
  v_tokens := step_usual_tokens(p_procedure_id, p_step);
  SELECT llm_call_cost(provider_id, v_own->>'model', v_tokens) INTO v_own_cost FROM llm_providers WHERE name = v_own->>'provider';
  UPDATE step_trials SET seen = true WHERE procedure_id = p_procedure_id AND step = p_step AND status <> 'running' AND NOT seen;
  UPDATE procedure_steps SET slipped = slipped || '{"seen":true}' WHERE procedure_id = p_procedure_id AND step = p_step AND NOT slipped ? 'seen';
  RETURN jsonb_build_object('ok', true, 'procedure_id', p_procedure_id, 'procedure', (SELECT name FROM procedures WHERE procedure_id = p_procedure_id),
    'step', s.step, 'instructions', s.instructions, 'answer_format', s.answer_format,
    'check_function', (SELECT name FROM functions WHERE function_id = s.check_function_id),
    'agents', COALESCE(v_agents, '[]'::jsonb), 'agent_id', v_agent,
    'own', jsonb_build_object('provider', v_own->>'provider', 'model', v_own->>'model', 'est_cost', v_own_cost),
    'assigned', s.assigned, 'assigned_at', s.assigned_at, 'slipped', s.slipped,
    'new_models', step_new_models(p_procedure_id, p_step), 'rule', step_rule(p_procedure_id, p_step),
    'usable_cases', (SELECT count(*) FROM step_usable_cases(p_procedure_id, p_step)),
    'cases', COALESCE((SELECT jsonb_agg(jsonb_build_object('case_id', c.case_id, 'expected', c.expected,
        -- Enough to read; an input can be 200000 characters.
        'input', left(CASE WHEN jsonb_typeof(c.input) = 'string' THEN c.input #>> '{}' ELSE c.input::text END, 1500),
        'answer', left(CASE WHEN jsonb_typeof(c.answer) = 'string' THEN c.answer #>> '{}' ELSE c.answer::text END, 1500),
        'person_correct', c.person_correct, 'written', c.task_id IS NULL, 'at', c.updated_at,
        'ask', c.ask_person AND c.person_correct IS NULL) ORDER BY c.ask_person AND c.person_correct IS NULL DESC, c.updated_at DESC)
      FROM (SELECT * FROM step_cases WHERE procedure_id = p_procedure_id AND step = p_step ORDER BY ask_person AND person_correct IS NULL DESC, updated_at DESC LIMIT 100) c), '[]'::jsonb),
    -- Models that could be tried, the cheapest first; no price, no trial.
    'candidates', COALESCE((SELECT jsonb_agg(jsonb_build_object('provider', p.name, 'model', m.model, 'est_cost', x.cost,
        'issue', CASE WHEN x.cost IS NULL THEN 'no_price' WHEN x.cost >= v_own_cost THEN 'not_cheaper'
          WHEN agent_model_issue(v_agent, p.name, m.model) IS NOT NULL THEN 'not_allowed' END) ORDER BY x.cost NULLS LAST, p.name, m.model)
      FROM llm_models m JOIN llm_providers p USING (provider_id) CROSS JOIN LATERAL (SELECT llm_call_cost(p.provider_id, m.model, v_tokens) AS cost) x
      WHERE p.purpose = 'chat' AND p.is_enabled AND m.is_enabled AND (p.name, m.model) IS DISTINCT FROM (v_own->>'provider', v_own->>'model')), '[]'::jsonb),
    'trials', COALESCE((SELECT jsonb_agg(step_trial_json(t.trial_id) ORDER BY t.created_at DESC)
      FROM (SELECT * FROM step_trials WHERE procedure_id = p_procedure_id AND step = p_step ORDER BY created_at DESC LIMIT 5) t), '[]'::jsonb));
END;
$fn$;

-- ---------------------------------------------------------------------------
-- A trial
-- ---------------------------------------------------------------------------

-- Pressing the button is the approval: these models, this many cases, this much
-- money, and the model that passes is put to work.
CREATE FUNCTION allgres_public.fn_step_trial_start(
  p_procedure_id uuid, p_step text, p_agent uuid, p_models jsonb, p_cases int DEFAULT 30, p_max_cost numeric DEFAULT 1, p_user uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE
  s procedure_steps%ROWTYPE; v_own jsonb; v_tokens jsonb; v_cost numeric; v_own_cost numeric; v_trial uuid; v_have int; v_issue text; r record; v_n int := 0;
  v_cases int := COALESCE(p_cases, 30); v_money numeric := COALESCE(p_max_cost, 1);
BEGIN
  SELECT * INTO s FROM procedure_steps WHERE procedure_id = p_procedure_id AND step = p_step FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'step not found' USING ERRCODE = 'P0001'; END IF;
  IF EXISTS (SELECT 1 FROM step_trials WHERE procedure_id = p_procedure_id AND step = p_step AND status = 'running') THEN
    RAISE EXCEPTION 'a trial of this step is running' USING ERRCODE = 'P0001';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM agents WHERE agent_id = p_agent) THEN RAISE EXCEPTION 'choose the agent it is for' USING ERRCODE = 'P0001'; END IF;
  IF v_cases NOT BETWEEN 5 AND 200 THEN RAISE EXCEPTION 'the number of cases must be from 5 to 200' USING ERRCODE = 'P0001'; END IF;
  IF v_money <= 0 OR v_money > 1000 THEN RAISE EXCEPTION 'the budget must be above 0 and at most 1000 dollars' USING ERRCODE = 'P0001'; END IF;
  SELECT count(*) INTO v_have FROM step_usable_cases(p_procedure_id, p_step);
  IF v_have < v_cases THEN
    RAISE EXCEPTION 'only % of the % cases needed can be judged: mark more of them right or wrong, or set a check function', v_have, v_cases USING ERRCODE = 'P0001';
  END IF;
  IF jsonb_typeof(p_models) IS DISTINCT FROM 'array' OR jsonb_array_length(p_models) NOT BETWEEN 1 AND 10 THEN
    RAISE EXCEPTION 'choose from 1 to 10 models to try' USING ERRCODE = 'P0001';
  END IF;
  v_own := step_own_model(p_procedure_id, p_step, p_agent);
  v_tokens := step_usual_tokens(p_procedure_id, p_step);
  SELECT llm_call_cost(provider_id, v_own->>'model', v_tokens) INTO v_own_cost FROM llm_providers WHERE name = v_own->>'provider';
  IF v_own_cost IS NULL THEN RAISE EXCEPTION 'set a price for the model in use (%) first', COALESCE(v_own->>'model', 'none') USING ERRCODE = 'P0001'; END IF;

  UPDATE procedure_steps SET slipped = NULL WHERE procedure_id = p_procedure_id AND step = p_step;
  INSERT INTO step_trials (procedure_id, step, agent_id, cases, max_cost_usd, started_by, known)
  VALUES (p_procedure_id, p_step, p_agent, v_cases, v_money, p_user, model_prices()) RETURNING trial_id INTO v_trial;
  INSERT INTO step_trial_models (trial_id, position, provider, model, llm_config, est_cost, status)
  VALUES (v_trial, 0, v_own->>'provider', v_own->>'model', v_own, v_own_cost, 'running');
  FOR r IN SELECT DISTINCT e->>'provider' AS provider, e->>'model' AS model FROM jsonb_array_elements(p_models) e LOOP
    IF NOT EXISTS (SELECT 1 FROM llm_models m JOIN llm_providers p USING (provider_id) WHERE p.name = r.provider AND m.model = r.model AND p.purpose = 'chat') THEN
      RAISE EXCEPTION 'unknown model: % / %', r.provider, r.model USING ERRCODE = 'P0001';
    END IF;
    v_issue := agent_model_issue(p_agent, r.provider, r.model);
    IF v_issue IS NOT NULL THEN RAISE EXCEPTION '%', v_issue USING ERRCODE = 'P0001'; END IF;
    SELECT llm_call_cost(provider_id, r.model, v_tokens) INTO v_cost FROM llm_providers WHERE name = r.provider;
    IF v_cost IS NULL THEN RAISE EXCEPTION 'the model % has no price, so it cannot be tried', r.model USING ERRCODE = 'P0001'; END IF;
    v_n := v_n + (v_cost < v_own_cost)::int;
    INSERT INTO step_trial_models (trial_id, position, provider, model, llm_config, est_cost, status)
    VALUES (v_trial, 1000 + (SELECT count(*) FROM step_trial_models WHERE trial_id = v_trial), r.provider, r.model,
      jsonb_build_object('provider', r.provider, 'model', r.model), v_cost, CASE WHEN v_cost < v_own_cost THEN 'waiting' ELSE 'not_cheaper' END);
  END LOOP;
  IF v_n = 0 THEN RAISE EXCEPTION 'none of these models is cheaper than the one in use' USING ERRCODE = 'P0001'; END IF;
  UPDATE step_trial_models m SET position = x.n
  FROM (SELECT position, row_number() OVER (ORDER BY est_cost, provider, model) AS n FROM step_trial_models WHERE trial_id = v_trial AND position > 0) x
  WHERE m.trial_id = v_trial AND m.position = x.position;
  INSERT INTO step_trial_answers (trial_id, position, case_id)
  SELECT v_trial, 0, case_id FROM step_usable_cases(p_procedure_id, p_step) WHERE rank <= v_cases;
  PERFORM audit('procedures.steps.trial_start', jsonb_build_object('trial_id', v_trial, 'procedure_id', p_procedure_id, 'step', p_step,
    'models', p_models, 'cases', v_cases, 'max_cost_usd', v_money));
  RETURN jsonb_build_object('ok', true, 'trial_id', v_trial);
END;
$fn$;

CREATE FUNCTION allgres_private.end_step_trial(p_trial uuid, p_status text, p_note text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  UPDATE step_trials SET status = p_status, note = left(p_note, 1000), ended_at = now() WHERE trial_id = p_trial AND status = 'running';
  IF NOT FOUND THEN RETURN; END IF;
  UPDATE step_trial_answers SET status = 'skipped', updated_at = now() WHERE trial_id = p_trial AND status IN ('queued', 'check_queued');
  UPDATE step_trial_models SET status = 'not_tried' WHERE trial_id = p_trial AND status IN ('waiting', 'running');
  PERFORM audit('procedures.steps.trial_end', jsonb_build_object('trial_id', p_trial, 'status', p_status, 'note', left(p_note, 300)));
END;
$fn$;

-- After each verdict: is the model whose turn it is done, and who is next?
CREATE FUNCTION allgres_private.advance_step_trial(p_trial uuid)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE t step_trials%ROWTYPE; m step_trial_models%ROWTYPE; n record; v_status text; v_next int;
BEGIN
  SELECT * INTO t FROM step_trials WHERE trial_id = p_trial FOR UPDATE;
  IF t.status IS DISTINCT FROM 'running' THEN RETURN; END IF;
  SELECT * INTO m FROM step_trial_models WHERE trial_id = p_trial AND status = 'running';
  SELECT count(*) FILTER (WHERE status = 'pass') AS ok, bool_or(status = 'fail') AS failed, bool_or(status = 'unclear') AS unclear, bool_or(status = 'error') AS error,
    count(*) FILTER (WHERE status IN ('queued', 'in_flight', 'check_queued', 'checking')) AS open,
    (array_agg(reason ORDER BY (status = 'fail') DESC, updated_at) FILTER (WHERE status IN ('fail', 'unclear', 'error')))[1] AS reason
  INTO n FROM step_trial_answers WHERE trial_id = p_trial AND position = m.position;
  v_status := CASE WHEN n.failed THEN 'failed' WHEN n.unclear THEN 'unclear' WHEN n.error THEN 'error'
    WHEN n.ok >= t.cases THEN 'passed' WHEN n.open > 0 THEN 'running' ELSE 'gone' END;
  IF v_status = 'running' THEN RETURN; END IF;
  -- Runs were deleted, and their cases with them.
  IF v_status = 'gone' THEN PERFORM end_step_trial(p_trial, 'stopped', 'cases were deleted while it ran'); RETURN; END IF;

  UPDATE step_trial_models SET status = v_status, note = left(n.reason, 1000) WHERE trial_id = p_trial AND position = m.position;
  UPDATE step_trial_answers SET status = 'skipped', updated_at = now()
  WHERE trial_id = p_trial AND position = m.position AND status IN ('queued', 'check_queued');
  IF m.position = 0 AND v_status <> 'passed' THEN
    PERFORM end_step_trial(p_trial, CASE v_status WHEN 'error' THEN 'error' ELSE 'own_failed' END, n.reason);
    RETURN;
  END IF;
  IF m.position > 0 AND v_status = 'passed' THEN
    UPDATE procedure_steps SET assigned = jsonb_build_object('provider', m.provider, 'model', m.model), assigned_at = now()
    WHERE procedure_id = t.procedure_id AND step = t.step;
    PERFORM end_step_trial(p_trial, 'assigned');
    RETURN;
  END IF;
  -- The model at work now was tried again and is no longer good enough.
  IF v_status IN ('failed', 'unclear') THEN
    UPDATE procedure_steps SET assigned = NULL, assigned_at = NULL WHERE procedure_id = t.procedure_id AND step = t.step
      AND assigned->>'provider' = m.provider AND assigned->>'model' = m.model;
  END IF;
  SELECT min(position) INTO v_next FROM step_trial_models WHERE trial_id = p_trial AND status = 'waiting';
  IF v_next IS NULL THEN PERFORM end_step_trial(p_trial, 'none'); RETURN; END IF;
  UPDATE step_trial_models SET status = 'running' WHERE trial_id = p_trial AND position = v_next;
  INSERT INTO step_trial_answers (trial_id, position, case_id)
  SELECT p_trial, v_next, case_id FROM step_trial_answers WHERE trial_id = p_trial AND position = 0;
END;
$fn$;

CREATE FUNCTION allgres_private.settle_trial_answer(p_answer uuid, p_status text, p_reason text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_trial uuid;
BEGIN
  UPDATE step_trial_answers SET status = p_status, reason = left(p_reason, 1000), updated_at = now() WHERE answer_id = p_answer RETURNING trial_id INTO v_trial;
  PERFORM advance_step_trial(v_trial);
END;
$fn$;

-- Asked again later, three times in all.
CREATE FUNCTION allgres_private.retry_trial_answer(p_answer uuid, p_error text)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  UPDATE step_trial_answers SET status = 'queued', reason = left(p_error, 1000), not_before = now() + attempts * interval '5 seconds', updated_at = now()
  WHERE answer_id = p_answer AND attempts < 3;
  IF NOT FOUND THEN PERFORM settle_trial_answer(p_answer, 'error', p_error); END IF;
END;
$fn$;

-- The worker asks for work here. At most two trial calls are on their way at a
-- time, and none is sent that could take the trial over its budget.
CREATE FUNCTION allgres_public.fn_claim_step_trials()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE r record; http jsonb; v_key text; v_out jsonb := '[]'::jsonb; v_going int; v_spent numeric; v_open int;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM step_trials WHERE status = 'running') THEN RETURN jsonb_build_object('count', 0, 'calls', v_out); END IF;
  PERFORM set_config('statement_timeout', '2000', true);
  FOR r IN SELECT a.answer_id FROM step_trial_answers a JOIN step_trial_models m USING (trial_id, position) LEFT JOIN llm_providers p ON p.name = m.provider
    WHERE a.status = 'in_flight' AND a.updated_at < now() - make_interval(secs => 90 + GREATEST(0, COALESCE(p.timeout_seconds, 45) - 45)) FOR UPDATE OF a SKIP LOCKED LOOP
    -- The worker stopped, or the answer was lost. It may have cost money.
    UPDATE step_trial_answers a SET cost_usd = a.cost_usd + m.est_cost FROM step_trial_models m
    WHERE a.answer_id = r.answer_id AND m.trial_id = a.trial_id AND m.position = a.position;
    PERFORM retry_trial_answer(r.answer_id, 'the model did not answer in time');
  END LOOP;
  -- Cases can disappear with the runs they came from, and then no answer comes.
  FOR r IN SELECT t.trial_id FROM step_trials t WHERE t.status = 'running' AND NOT EXISTS (
    SELECT 1 FROM step_trial_answers a WHERE a.trial_id = t.trial_id AND a.status IN ('queued', 'in_flight', 'check_queued', 'checking')) LOOP
    PERFORM advance_step_trial(r.trial_id);
  END LOOP;

  SELECT count(*) INTO v_going FROM step_trial_answers WHERE status = 'in_flight';
  FOR r IN
    SELECT a.answer_id, a.trial_id, t.max_cost_usd, t.agent_id, t.procedure_id, m.position, m.est_cost, m.llm_config, c.input, s, p.kind, p.timeout_seconds
    FROM step_trial_answers a JOIN step_trials t USING (trial_id) JOIN step_trial_models m USING (trial_id, position)
    JOIN step_cases c USING (case_id) JOIN procedure_steps s ON s.procedure_id = t.procedure_id AND s.step = t.step
    LEFT JOIN llm_providers p ON p.name = m.provider
    WHERE a.status = 'queued' AND a.not_before <= now() AND t.status = 'running'
      -- As in fn_claim_outbound: wait for the token to be refreshed.
      AND (p.kind IS DISTINCT FROM 'oauth' OR EXISTS (SELECT 1 FROM llm_secrets x WHERE x.provider_id = p.provider_id
        AND x.access_token IS NOT NULL AND (x.expires_at IS NULL OR x.expires_at > now() + interval '30 seconds')))
    ORDER BY t.created_at, a.answer_id FOR UPDATE OF a SKIP LOCKED LIMIT 2
  LOOP
    EXIT WHEN v_going >= 2;
    -- An earlier one in this loop may have ended the trial.
    CONTINUE WHEN NOT EXISTS (SELECT 1 FROM step_trial_answers a JOIN step_trials t USING (trial_id)
      WHERE a.answer_id = r.answer_id AND a.status = 'queued' AND t.status = 'running');
    SELECT COALESCE(sum(a.cost_usd), 0) + COALESCE(sum(m.est_cost) FILTER (WHERE a.status = 'in_flight'), 0), count(*) FILTER (WHERE a.status = 'in_flight')
    INTO v_spent, v_open FROM step_trial_answers a JOIN step_trial_models m USING (trial_id, position) WHERE a.trial_id = r.trial_id;
    IF v_spent + r.est_cost > r.max_cost_usd THEN
      IF v_open = 0 THEN PERFORM end_step_trial(r.trial_id, 'budget'); END IF;
      CONTINUE;
    END IF;
    BEGIN
      http := build_llm_http(jsonb_build_object('agent_id', r.agent_id, 'llm_config', r.llm_config,
          'messages', infer_messages(r.s, r.input), 'answer', COALESCE((r.s).answer_format->>'type', 'text'))
        -- The step's own model may be one that only the procedure uses.
        || CASE WHEN r.position = 0 THEN jsonb_build_object('procedure_id', r.procedure_id) ELSE '{}'::jsonb END);
    EXCEPTION WHEN OTHERS THEN
      PERFORM settle_trial_answer(r.answer_id, 'error', SQLERRM);
      CONTINUE;
    END;
    UPDATE step_trial_answers SET status = 'in_flight', attempts = attempts + 1, updated_at = now() WHERE answer_id = r.answer_id;
    v_key := COALESCE(provider_secret((http->>'provider_id')::uuid), '');
    -- The credential is only in this return value, never in a table.
    v_out := v_out || jsonb_build_array(jsonb_build_object('call_id', r.answer_id, 'kind', 'llm', 'method', 'POST', 'url', http->>'url',
      'headers', (http->'headers') || jsonb_build_object(http->>'auth_kind', CASE WHEN http->>'auth_kind' = 'x-api-key' THEN v_key ELSE 'Bearer ' || v_key END),
      'body', http->'body', 'allow_private', COALESCE((http->>'allow_private')::boolean, false), 'timeout_seconds', r.timeout_seconds));
    v_going := v_going + 1;
  END LOOP;
  RETURN jsonb_build_object('count', jsonb_array_length(v_out), 'calls', v_out);
END;
$fn$;

CREATE FUNCTION allgres_public.fn_complete_step_trial(p_answer uuid, p_status int, p_body text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE a step_trial_answers%ROWTYPE; m step_trial_models%ROWTYPE; s procedure_steps%ROWTYPE; v_provider uuid; v_text text; v_read jsonb; v_error text; v_differs text; v_trial text;
BEGIN
  PERFORM set_config('statement_timeout', '2000', true);
  SELECT * INTO a FROM step_trial_answers WHERE answer_id = p_answer AND status = 'in_flight' FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;
  SELECT * INTO STRICT m FROM step_trial_models WHERE trial_id = a.trial_id AND position = a.position;
  SELECT x.* INTO STRICT s FROM procedure_steps x JOIN step_trials t USING (procedure_id, step) WHERE t.trial_id = a.trial_id;
  SELECT status INTO v_trial FROM step_trials WHERE trial_id = a.trial_id;
  SELECT provider_id INTO v_provider FROM llm_providers WHERE name = m.provider;
  IF p_status IS NULL OR p_status < 200 OR p_status >= 300 OR llm_body_is_error(p_body) THEN
    v_error := 'llm http ' || COALESCE(p_status, 0) || ': ' || left(COALESCE(p_body, ''), 500);
    IF v_trial <> 'running' OR m.status <> 'running' THEN
      UPDATE step_trial_answers SET status = 'skipped', updated_at = now() WHERE answer_id = p_answer;
    ELSIF note_response_format_rejected(v_provider, p_status, p_body)
       OR COALESCE(p_status, 0) <= 0 OR p_status IN (408, 409, 425, 429) OR p_status >= 500 THEN
      PERFORM retry_trial_answer(p_answer, v_error);
    ELSE
      PERFORM settle_trial_answer(p_answer, 'error', v_error);
    END IF;
    RETURN;
  END IF;
  v_text := llm_text_from_http(p_body);
  UPDATE step_trial_answers SET answer = left(v_text, 20000), reason = NULL, updated_at = now(),
    cost_usd = cost_usd + COALESCE(llm_call_cost(v_provider, m.model, llm_usage_from_http(p_body)), m.est_cost) WHERE answer_id = p_answer;
  -- It was paid for, but its model's turn is over.
  IF v_trial <> 'running' OR m.status <> 'running' THEN
    UPDATE step_trial_answers SET status = 'skipped' WHERE answer_id = p_answer;
    RETURN;
  END IF;
  v_read := infer_read_answer(s.answer_format, v_text);
  IF v_read ? 'issue' THEN
    PERFORM settle_trial_answer(p_answer, 'fail', v_read->>'issue');
  ELSIF s.check_function_id IS NOT NULL THEN
    UPDATE step_trial_answers SET status = 'check_queued' WHERE answer_id = p_answer;
  ELSE
    v_differs := step_answer_differs(s.answer_format, (SELECT expected FROM step_cases WHERE case_id = a.case_id), v_read->'answer');
    PERFORM settle_trial_answer(p_answer, CASE WHEN v_differs IS NULL THEN 'pass' ELSE 'fail' END, v_differs);
  END IF;
END;
$fn$;

CREATE FUNCTION allgres_private.complete_trial_check(p_answer uuid, p_pass boolean, p_reason text)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  PERFORM 1 FROM step_trial_answers WHERE answer_id = p_answer AND status IN ('check_queued', 'checking') FOR UPDATE;
  IF FOUND THEN
    PERFORM settle_trial_answer(p_answer, CASE WHEN p_pass THEN 'pass' WHEN NOT p_pass THEN 'fail' ELSE 'unclear' END, p_reason);
  END IF;
END;
$fn$;

-- The check functions of answers in running procedures and in trials, for
-- fn_claim_work_checks. Both get the step, the input and the answer; a trial
-- also the right answer, if a person gave one.
CREATE FUNCTION allgres_private.claim_step_checks(p_limit int)
RETURNS jsonb LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE r record; v_out jsonb := '[]'::jsonb; v_ref jsonb;
BEGIN
  FOR r IN
    SELECT * FROM (
      SELECT jsonb_build_object('wait_id', w.wait_id) AS ref, w.check_status = 'in_flight' AS stuck, a.pg_role, s.check_function_id AS f,
        jsonb_build_object('step', w.step, 'input', w.input, 'answer', w.answer, 'expected', NULL) AS args
      FROM procedure_waits w JOIN procedure_calls c USING (call_id) JOIN agents a ON a.agent_id = c.agent_id
      LEFT JOIN procedure_steps s ON s.procedure_id = c.procedure_id AND s.step = w.step
      WHERE w.status = 'waiting' AND c.status = 'waiting'
        AND (w.check_status = 'queued' OR w.check_status = 'in_flight' AND w.check_at < now() - interval '90 seconds')
      ORDER BY w.check_at LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 4), 16))) x
    UNION ALL
    SELECT * FROM (
      SELECT jsonb_build_object('answer_id', y.answer_id), y.status = 'checking', a.pg_role, s.check_function_id,
        jsonb_build_object('step', t.step, 'input', c.input, 'answer', infer_read_answer(s.answer_format, y.answer)->'answer', 'expected', c.expected)
      FROM step_trial_answers y JOIN step_trials t USING (trial_id) JOIN agents a USING (agent_id) JOIN step_cases c USING (case_id)
      JOIN procedure_steps s ON s.procedure_id = t.procedure_id AND s.step = t.step
      WHERE y.status = 'check_queued' OR y.status = 'checking' AND y.updated_at < now() - interval '90 seconds'
      ORDER BY y.updated_at LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 4), 16))) z
  LOOP
    IF NOT r.stuck AND EXISTS (SELECT 1 FROM functions WHERE function_id = r.f AND build_status IN ('pending', 'building')) THEN CONTINUE; END IF;
    v_ref := r.ref || jsonb_build_object('sql_ident', (SELECT sql_ident FROM functions WHERE function_id = r.f AND is_active AND build_status = 'built'));
    IF r.stuck OR v_ref->>'sql_ident' IS NULL THEN
      IF r.ref ? 'wait_id' THEN PERFORM complete_infer_check((r.ref->>'wait_id')::uuid, NULL, NULL);
      ELSE PERFORM complete_trial_check((r.ref->>'answer_id')::uuid, NULL, CASE WHEN r.stuck THEN 'the check did not finish' ELSE 'the check function cannot run' END); END IF;
      CONTINUE;
    END IF;
    IF r.ref ? 'wait_id' THEN
      UPDATE procedure_waits SET check_status = 'in_flight', check_at = now() WHERE wait_id = (r.ref->>'wait_id')::uuid;
    ELSE
      UPDATE step_trial_answers SET status = 'checking', updated_at = now() WHERE answer_id = (r.ref->>'answer_id')::uuid;
    END IF;
    v_out := v_out || jsonb_build_object('ref', r.ref, 'sql_ident', v_ref->>'sql_ident', 'pg_role', r.pg_role, 'args', r.args);
  END LOOP;
  RETURN v_out;
END;
$fn$;

CREATE FUNCTION allgres_public.fn_step_trial_stop(p_trial uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM step_trials WHERE trial_id = p_trial AND status = 'running') THEN
    RAISE EXCEPTION 'this trial is not running' USING ERRCODE = 'P0001';
  END IF;
  PERFORM end_step_trial(p_trial, 'stopped');
  RETURN jsonb_build_object('ok', true);
END;
$fn$;

CREATE FUNCTION allgres_private.reset_step_model(p_procedure_id uuid, p_step text, p_reason text)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_trial uuid;
BEGIN
  FOR v_trial IN SELECT trial_id FROM step_trials WHERE procedure_id = p_procedure_id AND step = p_step AND status = 'running' LOOP
    PERFORM end_step_trial(v_trial, 'stopped', p_reason);
  END LOOP;
  UPDATE procedure_steps SET assigned = NULL, assigned_at = NULL, slipped = NULL WHERE procedure_id = p_procedure_id AND step = p_step;
END;
$fn$;

-- Back to the step's own model.
CREATE FUNCTION allgres_public.fn_step_unassign(p_procedure_id uuid, p_step text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  UPDATE procedure_steps SET assigned = NULL, assigned_at = NULL WHERE procedure_id = p_procedure_id AND step = p_step AND assigned IS NOT NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'this step already runs on its own model' USING ERRCODE = 'P0001'; END IF;
  PERFORM audit('procedures.steps.unassign', jsonb_build_object('procedure_id', p_procedure_id, 'step', p_step));
  RETURN jsonb_build_object('ok', true);
END;
$fn$;

-- ---------------------------------------------------------------------------
-- Keeping it right (docs/adaptive-execution.md, 6.3)
-- ---------------------------------------------------------------------------

-- Three wrong answers in the assigned model's last twenty, or in the last twenty
-- a person judged, take it off the step. The original model does the step from
-- then on, while the models above it that were approved with it are tried, on
-- the money that trial left over. No more is approved than that.
CREATE FUNCTION allgres_private.review_step_model(p_procedure_id uuid, p_step text)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, allgres_public, pg_temp AS $fn$
DECLARE s procedure_steps%ROWTYPE; t step_trials%ROWTYPE; v_wrong int; v_of int; v_position int; v_models jsonb; v_left numeric; v_new uuid; v_note text;
BEGIN
  SELECT * INTO s FROM procedure_steps WHERE procedure_id = p_procedure_id AND step = p_step FOR UPDATE;
  IF s.assigned IS NULL THEN RETURN; END IF;
  WITH w AS (
    SELECT x.created_at, x.wait_id, NOT x.assigned_ok OR c.person_correct IS false AS wrong, c.person_correct IS NOT NULL AS judged
    FROM procedure_waits x JOIN procedure_calls k USING (call_id)
    LEFT JOIN step_cases c ON c.procedure_id = k.procedure_id AND c.step = x.step AND c.input_hash = x.input_hash AND c.answer = x.answer AND x.assigned_ok
    WHERE k.procedure_id = p_procedure_id AND x.step = p_step AND x.assigned_ok IS NOT NULL AND x.created_at >= s.assigned_at),
  n AS (
    SELECT count(*) FILTER (WHERE wrong) AS wrong, count(*) AS runs FROM (SELECT wrong FROM w ORDER BY created_at DESC, wait_id LIMIT 20) a
    UNION ALL
    SELECT count(*) FILTER (WHERE wrong), count(*) FROM (SELECT wrong FROM w WHERE judged ORDER BY created_at DESC, wait_id LIMIT 20) b)
  SELECT wrong, runs INTO v_wrong, v_of FROM n ORDER BY wrong DESC, runs LIMIT 1;
  IF v_wrong < 3 THEN RETURN; END IF;
  UPDATE procedure_steps SET assigned = NULL, assigned_at = NULL WHERE procedure_id = p_procedure_id AND step = p_step;

  SELECT x.* INTO t FROM step_trials x JOIN step_trial_models m USING (trial_id)
  WHERE x.procedure_id = p_procedure_id AND x.step = p_step AND x.status = 'assigned' AND m.position > 0 AND m.status = 'passed'
    AND m.provider = s.assigned->>'provider' AND m.model = s.assigned->>'model' ORDER BY x.created_at DESC LIMIT 1;
  SELECT position INTO v_position FROM step_trial_models WHERE trial_id = t.trial_id AND status = 'passed' AND position > 0;
  SELECT jsonb_agg(jsonb_build_object('provider', provider, 'model', model)) INTO v_models FROM step_trial_models WHERE trial_id = t.trial_id AND position > v_position;
  v_left := t.max_cost_usd - (SELECT COALESCE(sum(cost_usd), 0) FROM step_trial_answers WHERE trial_id = t.trial_id);
  IF v_models IS NULL THEN v_note := 'no other approved model';
  ELSIF v_left <= 0 THEN v_note := 'the budget is used up';
  ELSE
    BEGIN
      v_new := (fn_step_trial_start(p_procedure_id, p_step, t.agent_id, v_models, t.cases, v_left, t.started_by)->>'trial_id')::uuid;
      UPDATE step_trials SET follows = t.trial_id, known = t.known WHERE trial_id = v_new;
    EXCEPTION WHEN raise_exception THEN v_note := SQLERRM; END;
  END IF;
  UPDATE procedure_steps SET slipped = s.assigned || jsonb_build_object('wrong', v_wrong, 'of', v_of, 'at', now(), 'trying', v_new IS NOT NULL, 'note', v_note)
  WHERE procedure_id = p_procedure_id AND step = p_step;
  PERFORM audit('procedures.steps.slipped', jsonb_build_object('procedure_id', p_procedure_id, 'step', p_step, 'model', s.assigned,
    'wrong', v_wrong, 'of', v_of, 'trial_id', v_new, 'note', v_note));
END;
$fn$;

CREATE FUNCTION allgres_private.model_prices()
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT COALESCE(jsonb_object_agg(p.name || ' / ' || m.model, jsonb_build_array(x.input_price_per_1k, x.output_price_per_1k)), '{}'::jsonb)
  FROM llm_models m JOIN llm_providers p USING (provider_id) JOIN llm_model_prices x USING (provider_id, model)
  WHERE p.purpose = 'chat' AND p.is_enabled AND m.is_enabled
$fn$;

-- Models that became cheaper than the step's since its last trial: new ones, or
-- because a price changed. Said only: none is asked before a person starts a
-- trial. One that was wrong on this step is no news again.
CREATE FUNCTION allgres_private.step_new_models(p_procedure_id uuid, p_step text)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = allgres_private, pg_temp AS $fn$
DECLARE t step_trials%ROWTYPE; v_own jsonb; v_now jsonb; v_prices jsonb; v_tokens jsonb; v_cost numeric; v_key text;
BEGIN
  SELECT * INTO t FROM step_trials WHERE procedure_id = p_procedure_id AND step = p_step ORDER BY created_at DESC, (status = 'running') DESC LIMIT 1;
  IF t.trial_id IS NULL OR t.status = 'running' THEN RETURN '[]'; END IF;
  v_prices := model_prices();
  IF v_prices = t.known THEN RETURN '[]'; END IF;
  v_own := step_own_model(p_procedure_id, p_step, t.agent_id);
  v_now := COALESCE((SELECT assigned FROM procedure_steps WHERE procedure_id = p_procedure_id AND step = p_step), v_own);
  v_key := (v_now->>'provider') || ' / ' || (v_now->>'model');
  v_tokens := step_usual_tokens(p_procedure_id, p_step);
  SELECT llm_call_cost(provider_id, v_now->>'model', v_tokens) INTO v_cost FROM llm_providers WHERE name = v_now->>'provider';
  -- Home asks this for every step: what did not change is left out before anything is worked out.
  RETURN COALESCE((WITH changed AS MATERIALIZED (SELECT key FROM jsonb_each(v_prices) e
      WHERE e.value IS DISTINCT FROM t.known->e.key OR v_prices->v_key IS DISTINCT FROM t.known->v_key),
    c AS MATERIALIZED (SELECT m.provider_id, m.model FROM llm_models m JOIN llm_providers p USING (provider_id) JOIN changed ON changed.key = p.name || ' / ' || m.model)
    SELECT jsonb_agg(jsonb_build_object('provider', p.name, 'model', m.model, 'est_cost', x.cost) ORDER BY x.cost, p.name, m.model)
    FROM c m JOIN llm_providers p USING (provider_id) CROSS JOIN LATERAL (
      SELECT llm_call_cost(p.provider_id, m.model, v_tokens) AS cost OFFSET 0) x
    WHERE x.cost < v_cost AND (p.name, m.model) IS DISTINCT FROM (v_own->>'provider', v_own->>'model')
      AND agent_model_issue(t.agent_id, p.name, m.model) IS NULL
      AND NOT EXISTS (SELECT 1 FROM step_trial_models o JOIN step_trials z USING (trial_id) JOIN procedure_steps s USING (procedure_id, step)
        WHERE z.procedure_id = p_procedure_id AND z.step = p_step AND z.created_at >= s.updated_at
          AND o.provider = p.name AND o.model = m.model AND o.status IN ('failed', 'unclear'))), '[]'::jsonb);
END;
$fn$;

-- "Not now": what there is today is no news any more.
CREATE FUNCTION allgres_public.fn_step_dismiss_models(p_procedure_id uuid, p_step text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  UPDATE step_trials SET known = model_prices() WHERE trial_id = (
    SELECT trial_id FROM step_trials WHERE procedure_id = p_procedure_id AND step = p_step ORDER BY created_at DESC, (status = 'running') DESC LIMIT 1);
  IF NOT FOUND THEN RAISE EXCEPTION 'step not found' USING ERRCODE = 'P0001'; END IF;
  RETURN jsonb_build_object('ok', true);
END;
$fn$;

-- A simple rule that gives every one of the last answers, from at least 20
-- different inputs, or NULL. Then the step may not need a model. Looked for:
--   constant  the answer is always the same
--   copied    it is one field of the input
--   field     it follows from the value of one field, each value seen about four times or more
CREATE FUNCTION allgres_private.step_rule(p_procedure_id uuid, p_step text)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  WITH c AS (
    SELECT * FROM (SELECT case_id, input, CASE WHEN person_correct IS false THEN expected ELSE answer END AS answer
      FROM step_cases WHERE procedure_id = p_procedure_id AND step = p_step AND answer IS NOT NULL ORDER BY updated_at DESC LIMIT 200) x WHERE answer IS NOT NULL),
  n AS (SELECT count(*) AS n, count(DISTINCT answer) AS answers, min(answer::text)::jsonb AS one FROM c),
  f AS (
    SELECT e.key, bool_and(e.value = c.answer) AS copied, count(DISTINCT e.value) AS vals
    FROM c CROSS JOIN LATERAL jsonb_each(CASE WHEN jsonb_typeof(c.input) = 'object' THEN c.input ELSE '{}'::jsonb END) e
    WHERE jsonb_typeof(e.value) IN ('string', 'number', 'boolean')
    GROUP BY e.key HAVING count(*) = (SELECT n FROM n) AND (bool_and(e.value = c.answer)
      OR count(DISTINCT e.value) * 4 <= count(*) AND count(DISTINCT e.value) = count(DISTINCT jsonb_build_array(e.value, c.answer))))
  SELECT CASE WHEN n.n < 20 THEN NULL
    WHEN n.answers = 1 THEN jsonb_build_object('kind', 'constant', 'cases', n.n, 'answer', n.one)
    ELSE (SELECT jsonb_build_object('kind', CASE WHEN copied THEN 'copied' ELSE 'field' END, 'cases', n.n, 'field', key, 'values', vals)
          FROM f ORDER BY copied DESC, vals, key LIMIT 1) END FROM n
$fn$;

-- What Home says about steps: a model taken off, cheaper ones to try, and
-- answers that wait for a person.
CREATE FUNCTION allgres_private.step_news()
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT COALESCE(jsonb_agg(x.o ORDER BY x.name, x.step, x.what), '[]'::jsonb) FROM (
    SELECT p.name, s.step, n.what, jsonb_build_object('procedure_id', s.procedure_id, 'procedure', p.name, 'step', s.step, 'what', n.what, 'count', n.count, 'model', n.model) AS o
    FROM procedure_steps s JOIN procedures p USING (procedure_id) CROSS JOIN LATERAL (
      SELECT 'slipped' AS what, (s.slipped->>'wrong')::bigint AS count, s.slipped->>'model' AS model WHERE s.slipped IS NOT NULL AND NOT s.slipped ? 'seen'
      UNION ALL
      SELECT 'ask', count(*), NULL FROM step_cases c WHERE c.procedure_id = s.procedure_id AND c.step = s.step AND c.ask_person AND c.person_correct IS NULL HAVING count(*) > 0
      UNION ALL
      SELECT 'new_models', jsonb_array_length(m), m->0->>'model' FROM (SELECT step_new_models(s.procedure_id, s.step) AS m
        WHERE EXISTS (SELECT 1 FROM step_trials t WHERE t.procedure_id = s.procedure_id AND t.step = s.step) OFFSET 0) y WHERE m <> '[]'::jsonb) n
    WHERE NOT p.is_draft) x
$fn$;

SELECT pg_catalog.pg_extension_config_dump('allgres_private.step_cases', '');
SELECT pg_catalog.pg_extension_config_dump('allgres_private.step_trials', '');
SELECT pg_catalog.pg_extension_config_dump('allgres_private.step_trial_models', '');
SELECT pg_catalog.pg_extension_config_dump('allgres_private.step_trial_answers', '');
