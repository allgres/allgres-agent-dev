\set ON_ERROR_STOP on
-- After the upgrade: what a person did before it still holds, and works.
DO $block$
DECLARE v_mine allgres_private.agents%ROWTYPE; v_tok text; v_ident text; r jsonb; n int;
BEGIN
  SELECT * INTO STRICT v_mine FROM allgres_private.agents WHERE name = 'old agent';
  IF EXISTS (SELECT 1 FROM allgres_private.permissions p JOIN allgres_private.agents a USING (agent_id) WHERE a.name = 'analyst' AND p.resource_ref = 'http_get') THEN
    RAISE EXCEPTION 'a deleted grant came back';
  END IF;
  v_tok := allgres_public.fn_login('old_admin', 'old-admin-password')->>'session_token';
  r := allgres.dashboard_rpc(jsonb_build_object('action', 'conv.list', 'session_token', v_tok));
  IF jsonb_array_length(r->'conversations') < 2 THEN RAISE EXCEPTION 'the old chats are not in the list: %', r; END IF;
  r := allgres.dashboard_rpc(jsonb_build_object('action', 'rooms.list', 'session_token', v_tok));
  IF r::text NOT LIKE '%Moved from Team messages%' THEN RAISE EXCEPTION 'the team messages did not become a room: %', r; END IF;
  -- The creator has its new instructions; nobody had changed the old ones.
  IF (SELECT system_prompt FROM allgres_private.policies JOIN allgres_private.agents USING (agent_id) WHERE name = 'creator') NOT LIKE '%creator_guide%' THEN
    RAISE EXCEPTION 'the creator still has its old prompt';
  END IF;

  -- The roles: the agent reaches what was granted to sandbox and its function,
  -- the worker can become it, and the old roles hold nothing of Allgres.
  IF NOT pg_has_role(v_mine.pg_role, 'allgres_sandbox', 'MEMBER') OR NOT pg_has_role('allgres_worker', v_mine.pg_role, 'MEMBER') OR pg_has_role('worker', v_mine.pg_role, 'MEMBER') THEN
    RAISE EXCEPTION 'the roles of the agent were not moved';
  END IF;
  SELECT sql_ident INTO STRICT v_ident FROM allgres_private.functions WHERE name = 'old_fn';
  EXECUTE format('SET LOCAL ROLE %I', v_mine.pg_role);
  SELECT v INTO n FROM public.old_table;
  EXECUTE format('SELECT allgres_functions.%I($1)', v_ident) INTO r USING '{"a": 1}'::jsonb;
  RESET ROLE;
  IF n <> 7 OR r IS DISTINCT FROM '{"a": 1}' THEN RAISE EXCEPTION 'the agent lost what it could do: % %', n, r; END IF;
  SELECT count(*) INTO n FROM pg_proc p JOIN pg_namespace s ON s.oid = p.pronamespace, aclexplode(p.proacl) a
  WHERE s.nspname LIKE 'allgres%' AND a.grantee IN ('worker'::regrole, 'sandbox'::regrole, 'operator'::regrole);
  IF n > 0 THEN RAISE EXCEPTION 'the old roles still have rights on % functions', n; END IF;
END
$block$;
