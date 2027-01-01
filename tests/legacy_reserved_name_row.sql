\set ON_ERROR_STOP on
-- A Function named http_get from before that name was reserved must not run in
-- place of the built-in. The trigger refuses such a row now, so it is written
-- with triggers off (superuser only). All of it is rolled back.
BEGIN;
SET LOCAL session_replication_role = replica;
INSERT INTO allgres_private.functions (name, description, handler, body, build_status)
VALUES ('http_get', 'from before', 'plpgsql', 'BEGIN RETURN p_args; END;', 'built');
SET LOCAL session_replication_role = origin;
DO $block$
DECLARE
  v_ag uuid := (allgres_public.fn_create_agent('legacy_reserved_runner', 'x')->>'agent_id')::uuid;
  v_tid uuid; v_call uuid; r jsonb; v_claimed jsonb := '[]'; v_tok text;
BEGIN
  UPDATE allgres_private.functions SET description = 'other columns still change' WHERE name = 'http_get';
  PERFORM allgres_public.fn_grant_permission(v_ag, 'function', 'http_get');
  PERFORM allgres_public.fn_grant_permission(v_ag, 'http_host', 'allowed.legacy-reserved.invalid');
  v_tid := (allgres_public.fn_create_session(v_ag, 'legacy row')->>'task_id')::uuid;
  PERFORM allgres_public.fn_next_step(v_tid);
  r := allgres_public.fn_submit_result(v_tid, jsonb_build_object('type', 'llm_response', 'content', '{}', 'parsed',
    jsonb_build_object('action', 'call_function', 'function', 'http_get',
      'args', jsonb_build_object('url', 'https://allowed.legacy-reserved.invalid/x'))));
  v_call := (r->>'call_id')::uuid;
  FOR i IN 1..20 LOOP
    r := allgres_public.fn_claim_outbound(16);
    v_claimed := v_claimed || COALESCE(r->'calls', '[]');
    EXIT WHEN (r->>'count')::int = 0;
  END LOOP;
  IF v_call IS NULL OR EXISTS (SELECT 1 FROM allgres_private.function_calls WHERE task_id = v_tid)
     OR NOT v_claimed @> jsonb_build_array(jsonb_build_object('call_id', v_call, 'function', 'http_get',
       'url', 'https://allowed.legacy-reserved.invalid/x')) THEN
    RAISE EXCEPTION 'the old row ran in place of the built-in http_get: %', v_claimed;
  END IF;
  IF EXISTS (SELECT 1 FROM allgres_private.users) THEN
    PERFORM allgres_public.fn_create_user('legacy_reserved_admin', 'legacy-reserved-pw1', 'admin');
    v_tok := allgres_public.fn_login('legacy_reserved_admin', 'legacy-reserved-pw1')->>'session_token';
  END IF;
  r := allgres.dashboard_rpc(jsonb_build_object('action', 'permissions.options', 'session_token', v_tok));
  IF (SELECT count(*) FROM jsonb_path_query(r, '$.functions[*] ? (@ == "http_get")')) <> 1 THEN
    RAISE EXCEPTION 'permissions.options: %', r->'functions';
  END IF;
END
$block$;
ROLLBACK;
