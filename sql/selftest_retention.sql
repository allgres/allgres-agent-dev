-- fn_selftest's cases for sql/retention.sql.
CREATE OR REPLACE FUNCTION allgres_private.retention_selftest_cases()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, allgres_public, pg_temp AS $fn$
DECLARE
  v jsonb := '[]'; ok boolean; a uuid; u uuid; rm uuid; x text; n int;
  s_old uuid; s_new uuid; s_wait uuid; s_chat uuid; t uuid; rec uuid; rec2 uuid;
  old timestamptz := now() - interval '40 days';
BEGIN
  TRUNCATE retention;
  a := (fn_create_agent('zz29_agent', 'x')->>'agent_id')::uuid;
  INSERT INTO users (username, password_hash, role) VALUES ('zz29_user', 'x', 'user') RETURNING user_id INTO u;
  INSERT INTO sessions (agent_id, goal, status, started_at, completed_at) VALUES (a, 'zz29 old', 'completed', old, old) RETURNING session_id INTO s_old;
  INSERT INTO sessions (agent_id, goal, status, started_at, completed_at) VALUES (a, 'zz29 new', 'completed', now(), now()) RETURNING session_id INTO s_new;
  INSERT INTO sessions (agent_id, goal, status, started_at) VALUES (a, 'zz29 waiting', 'open', old) RETURNING session_id INTO s_wait;
  INSERT INTO sessions (agent_id, goal, status, started_at, completed_at) VALUES (a, 'zz29 chat', 'completed', old, old) RETURNING session_id INTO s_chat;
  INSERT INTO conversations (user_id, kind, agent_id, session_id, title, created_at, updated_at) VALUES (u, 'direct', a, s_chat, 'zz29', old, old);
  INSERT INTO tasks (session_id, agent_id, status, created_at, updated_at) VALUES (s_old, a, 'completed', old, old) RETURNING task_id INTO t;
  INSERT INTO tasks (session_id, agent_id, parent_task_id, status, created_at, updated_at) VALUES (s_old, a, t, 'completed', old, old);
  INSERT INTO execution_logs (task_id, step_number, role, content, created_at) VALUES (t, 1, 'user', '"x"', old);
  INSERT INTO human_approvals (task_id, status, payload, created_at) VALUES (t, 'approved', '{}', old);
  INSERT INTO schedules (name, agent_id, goal, interval_seconds, next_run_at, last_session_id, is_active) VALUES ('zz29', a, 'x', 3600, now(), s_old, false);
  INSERT INTO tasks (session_id, agent_id, status, created_at, updated_at) VALUES (s_new, a, 'completed', now(), now()), (s_chat, a, 'completed', old, old);
  -- Finished, but what it proposed still waits for a person.
  INSERT INTO tasks (session_id, agent_id, status, created_at, updated_at) VALUES (s_wait, a, 'completed', old, old) RETURNING task_id INTO t;
  INSERT INTO change_proposals (agent_id, task_id, kind, proposed_changes, reason, base_generation) VALUES (a, t, 'policy_change', '{}', 'x', 0);

  -- Without a setting nothing goes, and the logs cannot be deleted at all.
  n := 0;
  BEGIN
    DELETE FROM execution_logs WHERE created_at <= old;
  EXCEPTION WHEN raise_exception THEN n := 1;
  END;
  ok := fn_prune() = '{"more": false, "removed": 0}' AND n = 1
    AND EXISTS (SELECT 1 FROM sessions WHERE session_id = s_old);
  v := v || jsonb_build_object('name', 'records_are_kept_forever_without_a_setting', 'ok', COALESCE(ok, false));

  ok := (fn_retention(30, 30, 30)->'would_remove'->>'work')::int >= 1 AND (fn_retention(30, 30, 30)->'would_remove'->>'chats')::int >= 1
    AND fn_retention()->'would_remove' = '{"work": 0, "chats": 0, "audit": 0}';
  PERFORM fn_set_retention(30, NULL, NULL);
  WHILE (fn_prune()->>'more')::boolean LOOP END LOOP;
  ok := ok AND NOT EXISTS (SELECT 1 FROM sessions WHERE session_id = s_old) AND NOT EXISTS (SELECT 1 FROM tasks WHERE session_id = s_old)
    AND (SELECT count(*) FROM sessions WHERE session_id IN (s_new, s_wait, s_chat)) = 3
    AND EXISTS (SELECT 1 FROM schedules WHERE name = 'zz29' AND last_session_id IS NULL)
    AND (SELECT removed >= 4 AND removed_at IS NOT NULL FROM retention);
  v := v || jsonb_build_object('name', 'finished_work_goes_after_its_days_and_nothing_else', 'ok', COALESCE(ok, false));

  INSERT INTO rooms (name, created_by) VALUES ('zz29 room', u) RETURNING room_id INTO rm;
  INSERT INTO room_messages (room_id, author_user_id, kind, content, created_at) VALUES (rm, u, 'say', 'old', old), (rm, u, 'say', 'new', now());
  PERFORM fn_set_retention(NULL, 30, NULL);
  WHILE (fn_prune()->>'more')::boolean LOOP END LOOP;
  ok := NOT EXISTS (SELECT 1 FROM sessions WHERE session_id = s_chat) AND NOT EXISTS (SELECT 1 FROM conversations WHERE user_id = u)
    AND (SELECT array_agg(content) FROM room_messages WHERE room_id = rm) = ARRAY['new'];
  v := v || jsonb_build_object('name', 'a_chat_goes_after_its_days_and_a_room_stays', 'ok', COALESCE(ok, false));

  INSERT INTO audit_log (action, details, created_at, origin, db_role) VALUES ('zz29.old', '{}', old, 'sql', 'x'), ('zz29.new', '{}', now(), 'sql', 'x');
  INSERT INTO decision_records (point_key, point_version, state, questions, decided_by, decided_via, answer, source_kind, source_id, split, created_at)
  SELECT r.point_key, r.version, '{}', '[]', 'human', 'admin', '{}', 'zz29', gen_random_uuid(), 'train', old FROM decision_points r LIMIT 1 RETURNING record_id INTO rec;
  INSERT INTO decision_records (point_key, point_version, state, questions, decided_by, decided_via, answer, source_kind, source_id, split, created_at)
  SELECT r.point_key, r.version, '{}', '[]', 'human', 'admin', '{}', 'zz29', gen_random_uuid(), 'train', old FROM decision_points r LIMIT 1 RETURNING record_id INTO rec2;
  INSERT INTO decision_labels (record_id, expected, tier, source, labeled_at) VALUES (rec, '{}', 'silver', 'zz29', old), (rec2, '{}', 'silver', 'zz29', now());
  PERFORM fn_set_retention(NULL, NULL, 30);
  n := 0;
  BEGIN
    DELETE FROM audit_log WHERE action = 'zz29.new';
  EXCEPTION WHEN raise_exception THEN n := n + 1;
  END;
  BEGIN
    UPDATE audit_log SET action = 'x' WHERE action = 'zz29.old';
  EXCEPTION WHEN raise_exception THEN n := n + 1;
  END;
  WHILE (fn_prune()->>'more')::boolean LOOP END LOOP;
  ok := n = 2 AND (SELECT array_agg(action) FROM audit_log WHERE action LIKE 'zz29.%') = ARRAY['zz29.new']
    AND (SELECT array_agg(record_id) FROM decision_records WHERE source_kind = 'zz29') = ARRAY[rec2];
  v := v || jsonb_build_object('name', 'the_audit_trail_goes_only_after_its_days', 'ok', COALESCE(ok, false));

  n := 0;
  FOREACH x IN ARRAY ARRAY['0', '-1', '36501'] LOOP
    BEGIN
      PERFORM fn_set_retention(x::int, NULL, NULL);
    EXCEPTION WHEN raise_exception THEN n := n + 1;
    END;
  END LOOP;
  PERFORM fn_set_retention(NULL, NULL, NULL);
  ok := n = 3 AND fn_prune() = '{"more": false, "removed": 0}';
  v := v || jsonb_build_object('name', 'retention_refuses_days_that_make_no_sense_and_can_be_taken_back', 'ok', COALESCE(ok, false));
  RETURN v;
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS x = PG_EXCEPTION_CONTEXT;
  RETURN v || jsonb_build_object('name', 'retention_cases_ran', 'ok', false, 'error', SQLERRM, 'at', x);
END;
$fn$;
