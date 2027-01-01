\set ON_ERROR_STOP on
-- How many calls are on their way at once (docs/chat-and-models.md), through the real
-- worker, which takes the numbers over while it runs. Run with -v models=N -v tools=N
-- for other numbers (and -v http=host:port when its dashboard is elsewhere).
--   * tools fill their places and no more, and a model still answers at once;
--   * the same with models and a tool.
\if :{?models} \else \set models 6 \endif
\if :{?tools} \else \set tools 3 \endif
\if :{?http} \else \set http 127.0.0.1:8088 \endif
SELECT set_config('par.models', :'models', false) AS models, set_config('par.tools', :'tools', false) AS tools, set_config('par.http', :'http', false) AS http;

INSERT INTO allgres_private.llm_providers (name, kind, base_url, is_enabled, allow_private_network)
VALUES ('par_fast', 'openai_compat', 'http://' || :'http' || '/mock', true, true), ('par_slow', 'openai_compat', 'http://' || :'http' || '/mock/slow', true, true)
ON CONFLICT (name) DO UPDATE SET base_url = EXCLUDED.base_url, is_enabled = true, allow_private_network = true;
DELETE FROM allgres_private.outbound_calls WHERE procedure_id IN (SELECT procedure_id FROM allgres_private.procedures WHERE name LIKE 'par_e2e%');
DELETE FROM allgres_private.procedures WHERE name LIKE 'par_e2e%';
DELETE FROM allgres_private.functions WHERE name LIKE 'par_e2e%';
DELETE FROM allgres_private.api_connections WHERE name = 'par_e2e';

DO $setup$
DECLARE a uuid; c uuid; f uuid; p uuid; k text;
BEGIN
  FOREACH k IN ARRAY ARRAY['fast', 'slow'] LOOP
    SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'par_' || k;
    IF a IS NULL THEN a := (allgres_public.fn_create_agent('par_' || k)->>'agent_id')::uuid; END IF;
    PERFORM allgres_public.fn_set_policy(a, NULL, NULL, NULL, jsonb_build_object('provider', 'par_' || k, 'model', 'allgres-mock'));
    UPDATE allgres_private.policies SET max_concurrent_tasks = 200 WHERE agent_id = a;
  END LOOP;
  INSERT INTO allgres_private.api_connections (name, kind, base_url, auth_kind, allow_private_network) VALUES ('par_e2e', 'mcp', 'http://' || current_setting('par.http') || '/mock/mcp', 'none', true) RETURNING connection_id INTO c;
  f := (allgres_public.fn_create_function('par_e2e_look', 'x', 'mcp_call', '{"tool":"get_status"}', NULL, '{}', NULL, c)->>'function_id')::uuid;
  INSERT INTO allgres_private.mcp_tools (connection_id, tool_name, input_schema, fingerprint, risk, approval, status, registered_function_id)
  VALUES (c, 'get_status', '{}', 'x', 'read', 'none', 'registered', f);
  p := (allgres_public.fn_create_procedure('par_e2e', 'x', $b$BEGIN p_result := jsonb_build_object('answer', allgres_private.fn_call('par_e2e_look', p_args)); END$b$)->>'procedure_id')::uuid;
  PERFORM allgres_public.fn_bind_procedure_function(p, f);
  PERFORM allgres_public.fn_grant_permission(agent_id, 'procedure', 'par_e2e') FROM allgres_private.agents WHERE name = 'par_fast';
END;
$setup$;

CREATE TEMP TABLE par_run (what text, task_id uuid);
CREATE PROCEDURE pg_temp.until(p_what text, p_sql text, p_seconds int DEFAULT 20) LANGUAGE plpgsql AS $w$
DECLARE ok boolean;
BEGIN
  FOR i IN 1..p_seconds * 10 LOOP
    EXECUTE p_sql INTO ok;
    IF ok THEN RETURN; END IF;
    PERFORM pg_sleep(0.1);
    COMMIT;
  END LOOP;
  RAISE EXCEPTION 'waited % seconds for: %', p_seconds, p_what;
END;
$w$;
CREATE FUNCTION pg_temp.tool(p_what text, p_args jsonb) RETURNS void LANGUAGE plpgsql AS $w$
DECLARE a uuid; t uuid;
BEGIN
  SELECT agent_id INTO a FROM allgres_private.agents WHERE name = 'par_fast';
  t := (allgres_public.fn_create_session(a, p_what)->>'task_id')::uuid;
  UPDATE allgres_private.tasks SET status = 'running' WHERE task_id = t;
  INSERT INTO allgres_private.procedure_calls (task_id, procedure_id, agent_id, args, direct)
  SELECT t, procedure_id, a, p_args, true FROM allgres_private.procedures WHERE name = 'par_e2e';
  INSERT INTO par_run VALUES (p_what, t);
END;
$w$;
CREATE FUNCTION pg_temp.model(p_what text, p_agent text) RETURNS void LANGUAGE sql AS $w$
  INSERT INTO par_run SELECT p_what, (allgres_public.fn_create_session(agent_id, p_what)->>'task_id')::uuid FROM allgres_private.agents WHERE name = p_agent
$w$;
CREATE FUNCTION pg_temp.calls(p_what text, p_status text) RETURNS bigint LANGUAGE sql AS $w$
  SELECT count(*) FROM allgres_private.outbound_calls o JOIN par_run USING (task_id) WHERE what = p_what AND o.status = p_status
$w$;
CREATE FUNCTION pg_temp.done(p_what text) RETURNS boolean LANGUAGE sql AS $w$
  SELECT bool_and(t.status = 'completed') FROM allgres_private.tasks t JOIN par_run USING (task_id) WHERE what = p_what
$w$;
CALL pg_temp.until('the procedure to be built', $$SELECT build_status = 'built' FROM allgres_private.procedures WHERE name = 'par_e2e'$$);

SELECT allgres_public.fn_set_calls_at_once(:models, :tools);
-- Two more tools than there are places, each 6 seconds long.
SELECT count(pg_temp.tool('slow tools', jsonb_build_object('mock', 'slow', 'id', 'par' || i))) FROM generate_series(1, :tools + 2) i;
CALL pg_temp.until('every place for a tool taken and two waiting', $$SELECT pg_temp.calls('slow tools', 'in_flight') = current_setting('par.tools')::int AND pg_temp.calls('slow tools', 'queued') = 2$$);
SELECT pg_temp.model('a model beside them', 'par_fast');
CALL pg_temp.until('the model beside the tools', $$SELECT pg_temp.done('a model beside them')$$);
DO $c$ BEGIN
  IF pg_temp.calls('slow tools', 'queued') <> 2 THEN RAISE EXCEPTION 'the model waited for the tools'; END IF;
END $c$;

CALL pg_temp.until('the slow tools', $$SELECT pg_temp.done('slow tools')$$);

-- The same the other way round: 15 seconds each.
SELECT count(pg_temp.model('slow models', 'par_slow')) FROM generate_series(1, :models + 2);
CALL pg_temp.until('every place for a model taken and two waiting', $$SELECT pg_temp.calls('slow models', 'in_flight') = current_setting('par.models')::int AND pg_temp.calls('slow models', 'queued') = 2$$);
SELECT pg_temp.tool('a tool beside them', '{}');
CALL pg_temp.until('the tool beside the models', $$SELECT pg_temp.done('a tool beside them')$$);
DO $c$ BEGIN
  IF pg_temp.calls('slow models', 'queued') <> 2 THEN RAISE EXCEPTION 'the tool waited for the models'; END IF;
END $c$;
CALL pg_temp.until('the slow models', $$SELECT pg_temp.done('slow models')$$, 45);

-- A smaller number: what is on its way is finished, and only then does the next go.
SELECT allgres_public.fn_set_calls_at_once(4, 3);
SELECT count(pg_temp.tool('lowered', jsonb_build_object('mock', 'slow', 'id', 'low' || i))) FROM generate_series(1, 3) i;
CALL pg_temp.until('three tools on their way', $$SELECT pg_temp.calls('lowered', 'in_flight') = 3$$);
SELECT allgres_public.fn_set_calls_at_once(4, 1);
SELECT count(pg_temp.tool('after', jsonb_build_object('mock', 'slow', 'id', 'aft' || i))) FROM generate_series(1, 2) i;
CALL pg_temp.until('the three to be finished', $$SELECT pg_temp.done('lowered')$$);
CALL pg_temp.until('one of the next to go', $$SELECT pg_temp.calls('after', 'in_flight') = 1$$);
CALL pg_temp.until('the next', $$SELECT pg_temp.done('after')$$);
DO $c$ BEGIN
  IF (SELECT max(o.updated_at) - min(o.updated_at) FROM allgres_private.outbound_calls o JOIN par_run USING (task_id) WHERE what = 'after') < interval '5 seconds' THEN
    RAISE EXCEPTION 'two tools at once with one place';
  END IF;
  IF (SELECT bool_or(o.response_status <> 200) FROM allgres_private.outbound_calls o JOIN par_run USING (task_id)) THEN RAISE EXCEPTION 'a call was cut off'; END IF;
END $c$;
SELECT allgres_public.fn_set_calls_at_once(4, 4);
SELECT 'parallel calls e2e ok' AS result;
