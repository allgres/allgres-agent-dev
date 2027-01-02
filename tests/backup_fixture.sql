\set ON_ERROR_STOP on
-- Rows for scripts/backup_restore_test.sh that a fresh install does not have:
-- people and their conversations, and seeded rows edited and deleted.
DO $block$
DECLARE v_user uuid; v_agent uuid; v_tok text; r jsonb;
BEGIN
  PERFORM allgres_public.fn_create_user('backup_admin', 'backup-admin-pw1', 'admin');
  v_tok := allgres_public.fn_login('backup_admin', 'backup-admin-pw1')->>'session_token';
  SELECT user_id INTO STRICT v_user FROM allgres_private.users WHERE username = 'backup_admin';
  SELECT agent_id INTO STRICT v_agent FROM allgres_private.agents WHERE name = 'general';
  r := allgres.dashboard_rpc(jsonb_build_object('action', 'conv.new', 'session_token', v_tok, 'agent_id', v_agent));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'conv.new: %', r; END IF;
  r := allgres.dashboard_rpc(jsonb_build_object('action', 'rooms.create', 'session_token', v_tok, 'name', 'backup room'));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'rooms.create: %', r; END IF;
  PERFORM allgres_public.fn_create_function('backup_fn', 'made by a person', 'plpgsql', NULL, 'BEGIN RETURN p_args; END;', '{}');
  UPDATE allgres_private.policies SET system_prompt = E'edited by a person\nwith a \\ and a tab\t', llm_config = '{"provider": "ollama", "model": "mine"}' WHERE agent_id = v_agent;
  UPDATE allgres_private.llm_providers SET base_url = 'http://ollama.example:11434/v1' WHERE name = 'ollama';
  DELETE FROM allgres_private.permissions p USING allgres_private.agents a
  WHERE a.agent_id = p.agent_id AND a.name = 'analyst' AND p.resource_ref = 'http_get';
  IF NOT FOUND THEN RAISE EXCEPTION 'the seeded grant to delete is not there'; END IF;
END
$block$;
