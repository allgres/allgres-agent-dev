\set ON_ERROR_STOP on
-- What people and agents leave behind in a database of 0.1.0-alpha.3, for
-- scripts/upgrade_test.sh: accounts, chats, finished and unfinished work, real
-- functions, and seeded rows edited and deleted.
DO $block$
DECLARE v_user uuid; v_member uuid; v_agent uuid; v_analyst uuid; v_mine uuid; v_role text; v_tok text; v_s uuid; v_t uuid; v_p uuid; r jsonb; f uuid; v_ident text;
BEGIN
  PERFORM allgres_public.fn_create_user('old_admin', 'old-admin-password', 'admin');
  PERFORM allgres_public.fn_create_user('old_member', 'old-member-password', 'user');
  v_tok := allgres_public.fn_login('old_admin', 'old-admin-password')->>'session_token';
  SELECT user_id INTO STRICT v_user FROM allgres_private.users WHERE username = 'old_admin';
  SELECT user_id INTO STRICT v_member FROM allgres_private.users WHERE username = 'old_member';
  SELECT agent_id INTO STRICT v_agent FROM allgres_private.agents WHERE name = 'general';
  SELECT agent_id INTO STRICT v_analyst FROM allgres_private.agents WHERE name = 'analyst';
  r := allgres_public.fn_create_agent('old agent', 'You were made before the upgrade.');
  v_mine := (r->>'agent_id')::uuid;
  SELECT pg_role INTO STRICT v_role FROM allgres_private.agents WHERE agent_id = v_mine;

  r := allgres.dashboard_rpc(jsonb_build_object('action', 'projects.create', 'session_token', v_tok, 'name', 'old project', 'agent_id', v_mine));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'projects.create: %', r; END IF;
  SELECT project_id INTO STRICT v_p FROM allgres_private.projects WHERE name = 'old project';
  r := allgres.dashboard_rpc(jsonb_build_object('action', 'chat.send', 'session_token', v_tok, 'agent_id', v_agent, 'message', 'hello from before'));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'chat.send: %', r; END IF;
  r := allgres.dashboard_rpc(jsonb_build_object('action', 'project_chat.send', 'session_token', v_tok, 'project_id', v_p, 'message', 'hello project'));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'project_chat.send: %', r; END IF;
  r := allgres.dashboard_rpc(jsonb_build_object('action', 'messenger.post', 'session_token', v_tok, 'text', 'hello team'));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'messenger.post: %', r; END IF;

  -- Work that is finished, work that waits for a person, and what each called.
  INSERT INTO allgres_private.sessions (agent_id, goal, status, final_answer, completed_at) VALUES (v_mine, 'old work', 'completed', 'done', now()) RETURNING session_id INTO v_s;
  INSERT INTO allgres_private.tasks (session_id, agent_id, status, step_count, output) VALUES (v_s, v_mine, 'completed', 2, '{"final_answer": "done"}') RETURNING task_id INTO v_t;
  INSERT INTO allgres_private.execution_logs (task_id, step_number, role, content) VALUES (v_t, 1, 'user', '"old work"'), (v_t, 2, 'assistant', '{"action": "final_answer"}');
  INSERT INTO allgres_private.outbound_calls (task_id, kind, status, request_body, url) VALUES (v_t, 'llm', 'harvested', '{}', 'http://192.0.2.1/v1');
  INSERT INTO allgres_private.sql_calls (task_id, agent_id, sql, status) VALUES (v_t, v_mine, 'SELECT 1', 'harvested');
  INSERT INTO allgres_private.tasks (session_id, agent_id, parent_task_id, status) VALUES (v_s, v_mine, v_t, 'failed');
  INSERT INTO allgres_private.sessions (agent_id, goal, status) VALUES (v_mine, 'waiting work', 'open') RETURNING session_id INTO v_s;
  INSERT INTO allgres_private.tasks (session_id, agent_id, status, step_count) VALUES (v_s, v_mine, 'waiting_human', 1) RETURNING task_id INTO v_t;
  INSERT INTO allgres_private.human_approvals (task_id, status, payload) VALUES (v_t, 'pending', '{"question": "go on?"}');
  INSERT INTO allgres_private.change_proposals (agent_id, task_id, status, proposed_changes, reason, base_generation) VALUES (v_mine, v_t, 'pending', '{"max_steps": 9}', 'old proposal', 1);
  INSERT INTO allgres_private.agent_memories (agent_id, memory_type, content, source_session_id, source_task_id) VALUES (v_mine, 'semantic', 'remembered', v_s, v_t);
  INSERT INTO allgres_private.schedules (name, agent_id, goal, interval_seconds, next_run_at) VALUES ('old schedule', v_mine, 'again', 3600, now() + interval '1 hour');

  -- A function and a procedure, built the way the worker builds them.
  f := (allgres_public.fn_create_function('old_fn', 'made by a person', 'plpgsql', NULL, 'BEGIN RETURN p_args; END;', '{}')->>'function_id')::uuid;
  PERFORM allgres_public.fn_claim_function_builds(1);
  SELECT sql_ident INTO STRICT v_ident FROM allgres_private.functions WHERE function_id = f;
  SET LOCAL ROLE allgres_function_admin;
  EXECUTE format('CREATE FUNCTION allgres_functions.%I(p_args jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER AS %L', v_ident, 'BEGIN RETURN p_args; END;');
  RESET ROLE;
  PERFORM allgres_public.fn_complete_function_build(f, true, NULL);
  INSERT INTO allgres_private.permissions (agent_id, resource_type, resource_ref) VALUES (v_mine, 'function', 'old_fn');
  PERFORM allgres_public.fn_create_procedure('old document', 'Read me first.');
  INSERT INTO allgres_private.api_connections (name, base_url) VALUES ('old api', 'http://192.0.2.2');

  -- Seeded rows a person edited and deleted.
  UPDATE allgres_private.policies SET system_prompt = E'edited by a person\nwith a \\ and a tab\t', llm_config = '{"provider": "ollama", "model": "mine"}' WHERE agent_id = v_agent;
  UPDATE allgres_private.llm_providers SET base_url = 'http://ollama.example:11434/v1' WHERE name = 'ollama';
  PERFORM allgres_public.fn_set_provider_secret((SELECT provider_id FROM allgres_private.llm_providers WHERE name = 'openai'), 'not-a-real-key');
  DELETE FROM allgres_private.permissions WHERE agent_id = v_analyst AND resource_ref = 'http_get';
  IF NOT FOUND THEN RAISE EXCEPTION 'the seeded grant to delete is not there'; END IF;
END
$block$;

-- What a person gave to the agents and to the operator role.
CREATE TABLE public.old_table (v int);
INSERT INTO public.old_table VALUES (7);
GRANT SELECT ON public.old_table TO sandbox;
