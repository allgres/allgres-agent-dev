-- Tools that take long (docs/adaptive-execution.md, 7.4).
--
-- Instead of a result, an MCP server may answer tools/call with a number and go
-- on working. Its outbound_calls row stays 'in_flight', so everything that waits
-- for a call or cancels one works as it does for any other. The number is kept
-- here, and the server is asked now and then, on a request of its own, how far
-- it is; no connection and no HTTP thread is held in between. The answer then
-- goes through fn_complete_outbound as if it had come at once.
--
-- Two revisions of MCP do this. 2025-11-25: the caller asks for it (params.task,
-- for a tool that lists execution.taskSupport) and fetches the result with
-- tasks/result. 2026-07-28, extension io.modelcontextprotocol/tasks: the server
-- decides, and tasks/get brings the result. src/mcp.rs speaks both.

CREATE TABLE allgres_private.mcp_jobs (
  call_id    uuid PRIMARY KEY REFERENCES allgres_private.outbound_calls(call_id) ON DELETE CASCADE,
  remote_id  text NOT NULL,
  -- tasks/get brings the result itself (2026-07-28).
  inline     boolean NOT NULL,
  -- The protocol version and session the number was given in. Never shown.
  wire       jsonb NOT NULL DEFAULT '{}',
  -- What to ask next, and when. NULL: nothing any more.
  ask        text NOT NULL DEFAULT 'get' CHECK (ask IN ('get', 'result', 'cancel')),
  ask_at     timestamptz,
  misses     int NOT NULL DEFAULT 0,
  -- What the server said it is doing.
  note       text,
  started_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX mcp_jobs_ask_idx ON allgres_private.mcp_jobs (ask_at) WHERE ask_at IS NOT NULL;

-- How long a job may take in all.
CREATE FUNCTION allgres_private.mcp_job_limit()
RETURNS interval LANGUAGE sql IMMUTABLE AS $fn$ SELECT interval '24 hours' $fn$;

CREATE FUNCTION allgres_private.mcp_tool_takes_tasks(p_function uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT EXISTS (SELECT 1 FROM mcp_tools WHERE registered_function_id = p_function AND takes_tasks)
$fn$;

-- As often as the server says; else more rarely the longer it takes. A server
-- that does not answer is asked more and more rarely.
CREATE FUNCTION allgres_private.mcp_job_pause(p_ms text, p_started timestamptz, p_misses int)
RETURNS interval LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $fn$
  SELECT GREATEST(
    CASE WHEN p_ms ~ '^\d{1,9}(\.\d+)?$' THEN LEAST(GREATEST(p_ms::numeric, 1000), 3600000)::float8 * interval '1 millisecond'
         ELSE LEAST(GREATEST((now() - p_started) / 10, interval '2 seconds'), interval '1 minute') END,
    CASE WHEN p_misses > 0 THEN LEAST(5 * 2 ^ LEAST(p_misses - 1, 6), 300) * interval '1 second' ELSE interval '0' END)
$fn$;

-- Gives up on a job. A write may have been done, so a person has to look (status
-- 0 leads there); whoever asked for a read is told.
CREATE FUNCTION allgres_private.end_mcp_job(c allgres_private.outbound_calls, p_reason text, p_cancel boolean)
RETURNS jsonb LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  UPDATE mcp_jobs SET ask = CASE WHEN p_cancel THEN 'cancel' ELSE ask END, ask_at = CASE WHEN p_cancel THEN now() END, misses = 0 WHERE call_id = c.call_id;
  IF COALESCE((SELECT writes FROM procedure_waits WHERE wait_id = c.procedure_wait_id), function_writes(c.procedure_function_id)) THEN
    RETURN jsonb_build_object('status', 0, 'body', p_reason, 'reason', p_reason);
  END IF;
  RETURN jsonb_build_object('status', 200, 'body', jsonb_build_object('jsonrpc', '2.0', 'id', 1, 'error', jsonb_build_object('code', -32000, 'message', p_reason))::text);
END;
$fn$;

-- The part of fn_complete_outbound for an answer that is a number, or is about
-- one. NULL: an ordinary answer. {"wait": true}: nothing to hand on yet.
-- {"status", "body"}: the tool's own answer, as if it had come at once.
CREATE FUNCTION allgres_private.take_mcp_job(c allgres_private.outbound_calls, p_status int, p_body text)
RETURNS jsonb LANGUAGE plpgsql SET search_path = allgres_private, pg_temp AS $fn$
DECLARE
  j mcp_jobs%ROWTYPE; v jsonb := mcp_json_body(p_body); r jsonb; v_task jsonb; v_wait constant jsonb := '{"wait":true}';
BEGIN
  IF jsonb_typeof(v) IS DISTINCT FROM 'object' THEN v := '{}'; END IF;
  r := CASE WHEN jsonb_typeof(v->'result') = 'object' THEN v->'result' ELSE '{}' END;
  SELECT * INTO j FROM mcp_jobs WHERE call_id = c.call_id FOR UPDATE;

  IF NOT FOUND THEN
    v_task := CASE WHEN r->>'resultType' = 'task' THEN r WHEN c.request_body->'params' ? 'task' AND jsonb_typeof(r->'task') = 'object' THEN r->'task' END;
    IF v_task IS NULL OR c.status <> 'in_flight' OR p_status NOT BETWEEN 200 AND 299 THEN RETURN NULL; END IF;
    IF COALESCE(v_task->>'taskId', '') = '' THEN RETURN end_mcp_job(c, 'the server went on working but gave no number to ask about', false); END IF;
    INSERT INTO mcp_jobs (call_id, remote_id, inline, wire, ask_at, note)
    VALUES (c.call_id, v_task->>'taskId', r->>'resultType' IS NOT DISTINCT FROM 'task', COALESCE(v->'allgres_wire', '{}'),
      now() + CASE WHEN v_task->>'status' IN ('working', 'input_required') THEN mcp_job_pause(COALESCE(v_task->>'pollIntervalMs', v_task->>'pollInterval'), now(), 0) ELSE interval '0' END,
      left(v_task->>'statusMessage', 500));
    RETURN v_wait;
  END IF;

  IF j.ask_at IS NULL THEN RETURN CASE WHEN c.status = 'in_flight' THEN v_wait END; END IF;
  IF j.ask = 'cancel' THEN
    -- Told, whatever it answers. Not heard at all: twice more.
    UPDATE mcp_jobs SET misses = misses + 1, ask_at = CASE WHEN COALESCE(p_status, 0) <= 0 AND misses < 2 THEN now() + interval '10 seconds' END WHERE call_id = c.call_id;
    RETURN v_wait;
  END IF;
  IF c.status <> 'in_flight' THEN RETURN v_wait; END IF;
  IF now() > j.started_at + mcp_job_limit() THEN RETURN end_mcp_job(c, 'the tool did not finish within 24 hours', true); END IF;
  -- An answer to an earlier question (each says which it was).
  IF v ? 'id' AND jsonb_typeof(v->'id') = 'string' AND v->>'id' IS DISTINCT FROM 'allgres-' || j.ask THEN RETURN v_wait; END IF;
  IF jsonb_typeof(v->'allgres_wire') = 'object' THEN UPDATE mcp_jobs SET wire = v->'allgres_wire' WHERE call_id = c.call_id; END IF;

  IF COALESCE(p_status, 0) <= 0 AND p_body LIKE 'response body unavailable%limit%' THEN
    UPDATE mcp_jobs SET ask_at = NULL WHERE call_id = c.call_id;
    RETURN jsonb_build_object('status', 200, 'body', '{"error":{"message":"the tool finished, but its answer is too long (at most 200000 bytes)"}}');
  ELSIF j.ask = 'result' AND p_status BETWEEN 200 AND 299 AND (v ? 'result' OR v ? 'error') THEN
    UPDATE mcp_jobs SET ask_at = NULL WHERE call_id = c.call_id;
    RETURN jsonb_build_object('status', 200, 'body', (v - 'allgres_wire')::text);
  ELSIF v->'error'->>'code' IN ('-32602', '-32601') THEN
    RETURN end_mcp_job(c, 'the server no longer knows the job it was given', false);
  ELSIF j.ask = 'get' AND p_status BETWEEN 200 AND 299 AND r->>'status' IN ('completed', 'failed') THEN
    IF j.inline THEN
      UPDATE mcp_jobs SET ask_at = NULL WHERE call_id = c.call_id;
      RETURN jsonb_build_object('status', 200, 'body', (CASE WHEN r->>'status' = 'completed' THEN jsonb_build_object('result', r->'result')
        ELSE jsonb_build_object('error', CASE WHEN jsonb_typeof(r->'error') = 'object' THEN r->'error' ELSE jsonb_build_object('message', COALESCE(r->>'statusMessage', 'the job failed')) END) END)::text);
    END IF;
    UPDATE mcp_jobs SET ask = 'result', ask_at = now(), misses = 0 WHERE call_id = c.call_id;
  ELSIF j.ask = 'get' AND p_status BETWEEN 200 AND 299 AND r->>'status' = 'cancelled' THEN
    RETURN end_mcp_job(c, 'the server cancelled the job' || COALESCE(': ' || left(r->>'statusMessage', 500), ''), false);
  ELSIF j.ask = 'get' AND p_status BETWEEN 200 AND 299 AND r->>'status' = 'input_required' THEN
    -- It would take a person's answer in the middle of the tool, which is not built.
    RETURN end_mcp_job(c, 'the tool asked for more input, which Allgres cannot give', true);
  ELSIF j.ask = 'get' AND p_status BETWEEN 200 AND 299 AND r->>'status' = 'working' THEN
    UPDATE mcp_jobs SET misses = 0, note = COALESCE(left(r->>'statusMessage', 500), note),
      ask_at = now() + mcp_job_pause(COALESCE(r->>'pollIntervalMs', r->>'pollInterval'), started_at, 0) WHERE call_id = c.call_id;
  ELSE
    UPDATE mcp_jobs SET misses = misses + 1, ask_at = now() + mcp_job_pause(NULL, started_at, misses + 1) WHERE call_id = c.call_id;
  END IF;
  RETURN v_wait;
END;
$fn$;

-- The part of fn_claim_outbound for questions that are due. Each is due again
-- after a while by itself, so one the worker never came back from is repeated.
CREATE FUNCTION allgres_private.claim_mcp_jobs(p_limit int)
RETURNS jsonb LANGUAGE plpgsql SET search_path = allgres_private, allgres_public, pg_temp AS $fn$
DECLARE r record; v_out jsonb := '[]'; v_headers jsonb; v_key text;
BEGIN
  -- Whatever ended the call or its task, the server need not go on.
  UPDATE mcp_jobs j SET ask = 'cancel', ask_at = now(), misses = 0 FROM outbound_calls o JOIN tasks t USING (task_id)
  WHERE j.ask_at IS NOT NULL AND j.ask <> 'cancel' AND o.call_id = j.call_id AND (o.status <> 'in_flight' OR t.status IN ('completed', 'failed', 'cancelled'));
  -- Out of time, and its server cannot even be asked.
  FOR r IN SELECT call_id FROM mcp_jobs WHERE ask_at IS NOT NULL AND ask <> 'cancel' AND now() > started_at + mcp_job_limit() LOOP
    PERFORM fn_complete_outbound(r.call_id, 0, '');
  END LOOP;
  FOR r IN
    SELECT j.*, o.task_id, o.url, o.allow_private, o.connection_id, o.auth_kind
    FROM mcp_jobs j JOIN outbound_calls o USING (call_id) LEFT JOIN api_connections a USING (connection_id)
    WHERE j.ask_at <= now() AND a.is_enabled IS NOT FALSE
    ORDER BY j.ask_at FOR UPDATE OF j SKIP LOCKED LIMIT GREATEST(0, p_limit)
  LOOP
    UPDATE mcp_jobs SET ask_at = now() + interval '90 seconds' WHERE call_id = r.call_id;
    v_headers := '{"accept":"application/json, text/event-stream","content-type":"application/json"}';
    IF r.auth_kind IS NOT NULL AND r.connection_id IS NOT NULL THEN
      v_key := COALESCE(connection_secret(r.connection_id), '');
      v_headers := v_headers || jsonb_build_object(r.auth_kind, CASE WHEN r.auth_kind = 'x-api-key' THEN v_key ELSE 'Bearer ' || v_key END);
    END IF;
    v_out := v_out || jsonb_build_object('call_id', r.call_id, 'task_id', r.task_id, 'kind', 'mcp', 'function', 'mcp_call', 'url', r.url, 'method', 'POST',
      'headers', v_headers, 'allow_private', r.allow_private, 'wire', r.wire,
      'body', jsonb_build_object('jsonrpc', '2.0', 'id', 'allgres-' || r.ask, 'method', 'tasks/' || r.ask, 'params', jsonb_build_object('taskId', r.remote_id)));
  END LOOP;
  RETURN v_out;
END;
$fn$;
