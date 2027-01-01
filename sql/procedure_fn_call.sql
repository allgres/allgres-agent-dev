-- Outside functions inside a procedure (docs/adaptive-execution.md, 7.1 and 7.3).
--
-- A body calls a function bound to its procedure by name:
--   v := allgres_private.fn_call('read_power', '{"line": 3}');
-- It waits the way fn_infer does (sql/procedure_infer.sql): the run stops, what
-- it wrote is undone, an HTTP thread makes the call, the answer is stored in
-- procedure_waits, and the body runs again from the top.
--
-- What happened outside cannot be undone, so a function that may write
--   * is sent once for each name it is given in a run, and never by itself again;
--   * is put to a person first when it would now send something else than it
--     sent under that name earlier in the run;
--   * whose outcome is unknown ends the run and waits for a person;
--   * needs a person's approval like any other call of it (guard_queued_call).

ALTER TABLE allgres_private.procedure_waits
  ADD COLUMN IF NOT EXISTS kind        text NOT NULL DEFAULT 'infer' CHECK (kind IN ('infer', 'call')),
  ADD COLUMN IF NOT EXISTS function_id uuid REFERENCES allgres_private.functions(function_id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS writes      boolean NOT NULL DEFAULT false,
  -- Another input went out under this name before: a person has to allow it.
  ADD COLUMN IF NOT EXISTS changed     boolean NOT NULL DEFAULT false;

-- Only a web address that is read, and an MCP tool a person said only reads.
CREATE FUNCTION allgres_private.function_writes(p_function uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT NOT EXISTS (SELECT 1 FROM functions f WHERE f.function_id = p_function AND (f.handler = 'http_get'
    OR f.handler = 'mcp_call' AND EXISTS (SELECT 1 FROM mcp_tools t WHERE t.registered_function_id = f.function_id AND t.risk = 'read' AND t.status = 'registered')))
$fn$;

-- The name one call goes by in its run.
CREATE FUNCTION allgres_private.fn_call_step(p_function text, p_name text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $fn$
  SELECT 'fn_call ' || p_function || COALESCE(' #' || NULLIF(btrim(p_name), ''), '')
$fn$;

-- The function a run means, or why it may not call it. fn_call asks, and
-- fn_suspend_fn_call asks again, because the request reaches it through an
-- exception the body could have forged.
CREATE FUNCTION allgres_private.fn_call_target(p_call uuid, p_function text, p_args jsonb, p_name text, OUT target allgres_private.functions, OUT issue text)
LANGUAGE plpgsql STABLE SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  SELECT f.* INTO target FROM functions f JOIN procedure_function_bindings b USING (function_id) JOIN procedure_calls c USING (procedure_id)
  WHERE c.call_id = p_call AND lower(f.name) = lower(p_function) LIMIT 1;
  issue := CASE
    WHEN target.function_id IS NULL THEN format('no function "%s" is bound to this procedure', p_function)
    WHEN target.handler NOT IN ('http_get', 'mcp_call') THEN format('"%s" runs in this database: call it directly, as allgres_functions.%s(...)', target.name, target.sql_ident)
    WHEN NOT target.is_active THEN format('the function "%s" is switched off', target.name)
    WHEN jsonb_typeof(p_args) IS DISTINCT FROM 'object' THEN format('the arguments of "%s" must be a JSON object', target.name)
    WHEN target.handler = 'http_get' AND p_args <> '{}' THEN format('"%s" always reads the same address, so it takes no arguments', target.name)
    WHEN length(p_args::text) > 200000 THEN format('the arguments of "%s" are too long (at most 200000 characters)', target.name)
    WHEN length(p_name) > 200 THEN 'the name of a call can be at most 200 characters' END;
END;
$fn$;

-- Called from a procedure body as the agent's own role. p_name: tells calls that
-- write apart when one run means to make several.
CREATE FUNCTION allgres_private.fn_call(p_function text, p_args jsonb DEFAULT '{}', p_environment text DEFAULT NULL, p_name text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v_call uuid; v_args jsonb := COALESCE(p_args, '{}'); x record; w procedure_waits%ROWTYPE;
BEGIN
  SELECT call_id INTO v_call FROM local_execution_context
  WHERE backend_pid = pg_backend_pid() AND transaction_id = pg_current_xact_id_if_assigned() AND queue = 'procedure_calls';
  IF v_call IS NULL THEN RAISE EXCEPTION 'fn_call works only inside a procedure an agent is running' USING ERRCODE = 'P0001'; END IF;
  IF p_environment IS NOT NULL THEN RAISE EXCEPTION 'fn_call cannot reach the environment "%" yet: leave it out', p_environment USING ERRCODE = 'P0001'; END IF;
  SELECT * INTO x FROM fn_call_target(v_call, p_function, v_args, p_name);
  IF x.issue IS NOT NULL THEN RAISE EXCEPTION '%', x.issue USING ERRCODE = 'P0001'; END IF;
  SELECT * INTO w FROM procedure_waits WHERE call_id = v_call AND step = fn_call_step((x.target).name, p_name)
    AND input_hash = infer_input_hash(v_args) AND function_id = (x.target).function_id;
  IF w.status = 'answered' THEN RETURN w.answer; END IF;
  IF w.status = 'failed' THEN RAISE EXCEPTION 'function "%" failed: %', (x.target).name, w.error USING ERRCODE = 'P0001'; END IF;
  -- src/procedure_exec.rs knows this exact message.
  RAISE EXCEPTION 'allgres: procedure is waiting for an answer' USING ERRCODE = 'assert_failure',
    DETAIL = jsonb_build_object('function', (x.target).name, 'args', v_args, 'name', p_name)::text;
END;
$fn$;

-- The part of fn_suspend_procedure_call for a run that stopped at fn_call.
CREATE FUNCTION allgres_private.suspend_fn_call(c allgres_private.procedure_calls, p_request jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path = allgres_private, allgres_public, pg_temp AS $fn$
DECLARE x record; v_args jsonb := COALESCE(p_request->'args', '{}'); v_step text; v_writes boolean; v_error text; v_wait uuid; v_known jsonb;
BEGIN
  SELECT * INTO x FROM fn_call_target(c.call_id, p_request->>'function', v_args, p_request->>'name');
  v_error := x.issue;
  IF v_error IS NULL THEN
    v_step := fn_call_step((x.target).name, p_request->>'name');
    v_writes := function_writes((x.target).function_id);
    IF v_writes AND is_model_trial(c.task_id) THEN
      -- stop_trial_after_write knows this beginning.
      v_error := format('tried to write: the function "%s" may write', (x.target).name);
    ELSIF (SELECT count(*) FROM procedure_waits WHERE call_id = c.call_id) >= 100 THEN
      v_error := 'one run may ask models and call functions at most 100 times';
    ELSE
      INSERT INTO procedure_waits (call_id, step, input, input_hash, kind, function_id, writes, changed)
      VALUES (c.call_id, v_step, v_args, infer_input_hash(v_args), 'call', (x.target).function_id, v_writes,
        v_writes AND EXISTS (SELECT 1 FROM procedure_waits WHERE call_id = c.call_id AND step = v_step))
      ON CONFLICT (call_id, step, input_hash) DO NOTHING RETURNING wait_id INTO v_wait;
      IF v_wait IS NULL THEN v_error := format('function "%s" was called again after it had answered', (x.target).name);
      ELSIF EXISTS (SELECT 1 FROM procedure_draft_tasks WHERE task_id = c.task_id) THEN
        -- A draft being tried sends no write. It gets what the agent got for the
        -- same call; only a read the agent did not make is made.
        v_known := draft_call_outcome(c.task_id, v_wait);
        IF v_known IS NULL AND (v_writes OR (x.target).requires_approval) THEN
          v_error := format('it called "%s" with %s, which the agent did not', (x.target).name, left(v_args::text, 300));
        END IF;
      END IF;
    END IF;
  END IF;
  IF v_error IS NOT NULL THEN RETURN fn_complete_procedure_call(c.call_id, false, NULL, v_error); END IF;
  UPDATE procedure_calls SET status = 'waiting', updated_at = now() WHERE call_id = c.call_id;
  IF v_known IS NULL THEN PERFORM queue_fn_call(v_wait);
  ELSE PERFORM settle_infer(v_wait, v_known->'value', v_known->>'error'); END IF;
  RETURN jsonb_build_object('action', 'waiting', 'wait_id', v_wait);
END;
$fn$;

CREATE FUNCTION allgres_private.queue_fn_call(p_wait uuid)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE
  w procedure_waits%ROWTYPE; c procedure_calls%ROWTYPE; f functions%ROWTYPE; conn api_connections%ROWTYPE;
  v_mcp boolean; v_url text; v_headers jsonb := '{"accept":"application/json, text/plain, */*"}'; v_issue text;
BEGIN
  SELECT * INTO STRICT w FROM procedure_waits WHERE wait_id = p_wait FOR UPDATE;
  SELECT * INTO STRICT c FROM procedure_calls WHERE call_id = w.call_id;
  SELECT * INTO f FROM functions WHERE function_id = w.function_id AND is_active;
  IF NOT FOUND THEN PERFORM settle_infer(p_wait, NULL, 'the function was removed or switched off'); RETURN; END IF;
  v_mcp := f.handler = 'mcp_call';
  IF v_mcp THEN
    SELECT * INTO conn FROM api_connections WHERE connection_id = f.mcp_connection_id AND is_enabled;
    IF NOT FOUND THEN PERFORM settle_infer(p_wait, NULL, 'its MCP connection is switched off'); RETURN; END IF;
    v_headers := '{"accept":"application/json, text/event-stream","content-type":"application/json"}';
  END IF;
  -- The same number each time this call is sent, for a server that can tell.
  IF w.writes THEN v_headers := v_headers || jsonb_build_object('idempotency-key', w.wait_id); END IF;
  v_url := CASE WHEN v_mcp THEN conn.base_url ELSE f.args_template->>'url' END;
  v_issue := check_outbound_url(v_url, COALESCE(conn.allow_private_network, false));
  IF v_issue IS NOT NULL THEN PERFORM settle_infer(p_wait, NULL, v_issue); RETURN; END IF;
  UPDATE procedure_waits SET attempts = attempts + 1, updated_at = now() WHERE wait_id = p_wait;
  INSERT INTO outbound_calls (task_id, kind, function, url, method, request_headers, request_body, status, allow_private,
    connection_id, auth_kind, idempotency_key, procedure_function_id, procedure_id, procedure_step, procedure_wait_id)
  VALUES (c.task_id, CASE WHEN v_mcp THEN 'mcp' ELSE 'function' END, f.handler, v_url, CASE WHEN v_mcp THEN 'POST' ELSE 'GET' END, v_headers,
    CASE WHEN v_mcp THEN mcp_call_body(f.args_template->>'tool', w.input, mcp_tool_takes_tasks(f.function_id)) ELSE '{}' END, 'queued', COALESCE(conn.allow_private_network, false),
    conn.connection_id, CASE WHEN v_mcp THEN conn_header_kind(conn.auth_kind) END, CASE WHEN w.writes THEN w.wait_id::text END,
    f.function_id, c.procedure_id, w.step, p_wait);
END;
$fn$;

-- What the body gets: the value the tool returned, or {"status","body"} of a web
-- address. Text that is JSON comes as JSON.
CREATE FUNCTION allgres_private.fn_call_value(p_text text)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $fn$
BEGIN
  RETURN p_text::jsonb;
EXCEPTION WHEN data_exception OR syntax_error THEN RETURN to_jsonb(p_text);
END;
$fn$;

-- What came of a call: {"value": ...} or {"error": ..., "unreadable": true}.
CREATE FUNCTION allgres_private.fn_call_outcome(p_mcp boolean, p_status int, p_body text)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path = allgres_private, pg_temp AS $fn$
DECLARE v jsonb; v_content jsonb;
BEGIN
  IF p_mcp THEN
    v := mcp_call_outcome(p_status, p_body);
    IF v ? 'error' THEN RETURN jsonb_build_object('error', v->'message', 'unreadable', v->>'error' = 'invalid_json'); END IF;
    v_content := v->'result'->'content';
    RETURN jsonb_build_object('value', COALESCE(v->'result'->'structuredContent',
      CASE WHEN jsonb_typeof(v_content) = 'array' AND jsonb_array_length(v_content) = 1 AND v_content->0->>'type' = 'text' THEN fn_call_value(v_content->0->>'text') END,
      v_content, v->'result'));
  ELSIF p_status BETWEEN 200 AND 299 THEN
    RETURN jsonb_build_object('value', jsonb_build_object('status', p_status, 'body', fn_call_value(COALESCE(p_body, ''))));
  END IF;
  RETURN jsonb_build_object('error', 'http ' || COALESCE(p_status, 0) || ': ' || left(COALESCE(p_body, ''), 1000));
END;
$fn$;

-- An outside read that brought nothing usable is made again, three times in all.
CREATE FUNCTION allgres_private.retry_fn_read(p_wait uuid, p_error text)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  IF EXISTS (SELECT 1 FROM procedure_waits w JOIN procedure_calls c USING (call_id) JOIN tasks t USING (task_id)
             WHERE w.wait_id = p_wait AND w.status = 'waiting' AND w.attempts < 3 AND t.status = 'running') THEN
    PERFORM queue_fn_call(p_wait);
  ELSE
    PERFORM settle_infer(p_wait, NULL, p_error);
  END IF;
END;
$fn$;

-- The part of fn_complete_outbound for a call made by fn_call; the response is
-- on the row. A write that got no answer or a server error never comes here.
CREATE FUNCTION allgres_private.complete_fn_call(p_call uuid, p_status int, p_body text)
RETURNS jsonb LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE o outbound_calls%ROWTYPE; w procedure_waits%ROWTYPE; v_name text; v jsonb; v_error text;
BEGIN
  SELECT * INTO STRICT o FROM outbound_calls WHERE call_id = p_call;
  SELECT * INTO w FROM procedure_waits WHERE wait_id = o.procedure_wait_id;
  IF NOT FOUND OR w.status <> 'waiting' THEN RETURN jsonb_build_object('action', 'stale'); END IF;
  SELECT name INTO v_name FROM functions WHERE function_id = o.procedure_function_id;
  PERFORM record_capability_remote_cost(o.task_id, (SELECT cost_per_call_usd FROM api_connections WHERE connection_id = o.connection_id));
  v := fn_call_outcome(o.kind = 'mcp', p_status, p_body);
  IF w.writes AND (v->>'unreadable')::boolean THEN
    -- It was accepted, but what came of it cannot be read.
    PERFORM pause_ambiguous_outbound(p_call, 'unreadable_answer');
    RETURN jsonb_build_object('action', 'wait');
  END IF;
  v_error := v->>'error';
  IF v_error IS NULL AND length(p_body) > 200000 AND NOT w.writes THEN v_error := 'the answer is too long (at most 200000 characters)'; END IF;
  PERFORM mark_capability_outcome(o.task_id, 'function', v_name, v_error IS NULL);
  IF v_error IS NULL THEN
    PERFORM settle_infer(w.wait_id, v->'value', NULL);
  ELSIF NOT w.writes AND (COALESCE(p_status, 0) <= 0 OR p_status IN (408, 409, 425, 429) OR p_status >= 500) THEN
    PERFORM retry_fn_read(w.wait_id, v_error);
  ELSE
    PERFORM settle_infer(w.wait_id, NULL, v_error);
  END IF;
  RETURN jsonb_build_object('action', CASE WHEN v_error IS NULL THEN 'fn_call_answered' ELSE 'fn_call_error' END);
END;
$fn$;

-- No answer will come for this call any more (fn_watchdog, sweep_infer).
CREATE FUNCTION allgres_private.lose_fn_call(p_call uuid, p_reason text)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE o outbound_calls%ROWTYPE;
BEGIN
  SELECT * INTO STRICT o FROM outbound_calls WHERE call_id = p_call;
  IF (SELECT writes FROM procedure_waits WHERE wait_id = o.procedure_wait_id) THEN
    PERFORM pause_ambiguous_outbound(p_call, p_reason);
  ELSE
    PERFORM retry_fn_read(o.procedure_wait_id, 'no answer arrived');
  END IF;
END;
$fn$;

-- What a run did outside, for whoever goes on with the work. NULL: nothing.
CREATE FUNCTION allgres_private.outside_done(p_call uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT jsonb_agg(jsonb_strip_nulls(jsonb_build_object('call', substr(step, 9),
    'arguments', CASE WHEN length(input::text) <= 1000 THEN input ELSE to_jsonb(left(input::text, 1000)) END,
    'result', CASE WHEN length(answer::text) <= 1000 THEN answer ELSE to_jsonb(left(answer::text, 1000)) END, 'error', error)) ORDER BY created_at)
  FROM procedure_waits WHERE call_id = p_call AND writes AND (status = 'answered' OR status = 'failed' AND error LIKE 'it is not known%')
$fn$;

-- The same in a sentence, for an agent that called the procedure itself.
CREATE FUNCTION allgres_private.outside_note(p_call uuid)
RETURNS text LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT COALESCE(E'\nThese calls went out before it stopped and cannot be undone. Do not make them again: ' || outside_done(p_call)::text, '')
$fn$;

-- It is not known whether the write was done. A body cannot be told "it was, I
-- looked", so the agent goes on with the work once a person has answered.
CREATE FUNCTION allgres_private.end_unknown_write(p_wait uuid)
RETURNS void LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE c procedure_calls%ROWTYPE; v_name text; v_step text; v_reason text;
BEGIN
  UPDATE procedure_waits SET status = 'failed', error = 'it is not known whether it was done', updated_at = now()
  WHERE wait_id = p_wait AND status = 'waiting' RETURNING step INTO v_step;
  IF NOT FOUND THEN RETURN; END IF;
  SELECT x.* INTO STRICT c FROM procedure_calls x JOIN procedure_waits w USING (call_id) WHERE w.wait_id = p_wait;
  SELECT name INTO v_name FROM procedures WHERE procedure_id = c.procedure_id;
  v_reason := format('it is not known whether "%s" was done: a person is asked to look', substr(v_step, 9));
  UPDATE procedure_calls SET status = 'harvested', error = v_reason, updated_at = now() WHERE call_id = c.call_id;
  PERFORM mark_capability_outcome(c.task_id, 'procedure', v_name, false);
  IF c.direct THEN
    PERFORM hand_over(c.task_id, c.call_id, v_name, v_reason);
  ELSE
    PERFORM append_log(c.task_id, (SELECT step_count + 1 FROM tasks WHERE task_id = c.task_id), 'error', jsonb_build_object(
      'message', 'procedure ' || v_name || ' stopped: ' || v_reason || outside_note(c.call_id)));
    UPDATE tasks SET step_count = step_count + 1, updated_at = now() WHERE task_id = c.task_id;
  END IF;
END;
$fn$;
