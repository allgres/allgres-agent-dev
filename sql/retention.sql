-- How long records are kept (docs/retention.md). Without a setting, forever.
--
-- Three kinds, each with its own number of days:
--   work   finished tasks that are not part of a chat, with their steps and calls
--   chats  conversations nobody has written in, and messages in rooms
--   audit  the audit log and the decision records
-- The worker removes what is past its time, a little at a time (fn_prune).
CREATE TABLE IF NOT EXISTS allgres_private.retention (
  only_row   boolean PRIMARY KEY DEFAULT true CHECK (only_row),
  work_days  int CHECK (work_days BETWEEN 1 AND 36500),
  chats_days int CHECK (chats_days BETWEEN 1 AND 36500),
  audit_days int CHECK (audit_days BETWEEN 1 AND 36500),
  removed    bigint NOT NULL DEFAULT 0,
  removed_at timestamptz,
  -- How far this pass over the sessions has come, and when the next one starts.
  passed_at  timestamptz,
  passed_id  uuid,
  next_pass  timestamptz NOT NULL DEFAULT '-infinity'
);

-- Rows of this kind from before this moment may go; NULL: none may.
CREATE OR REPLACE FUNCTION allgres_private.retention_cutoff(p_kind text)
RETURNS timestamptz LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT now() - make_interval(days => CASE p_kind WHEN 'work' THEN work_days WHEN 'chats' THEN chats_days WHEN 'audit' THEN audit_days END)
  FROM retention;
$fn$;

-- What is removed is found by these.
CREATE INDEX IF NOT EXISTS sessions_started_idx ON allgres_private.sessions (started_at, session_id);
CREATE INDEX IF NOT EXISTS schedules_last_session_idx ON allgres_private.schedules (last_session_id);
CREATE INDEX IF NOT EXISTS tasks_parent_idx ON allgres_private.tasks (parent_task_id) WHERE parent_task_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS change_proposals_task_idx ON allgres_private.change_proposals (task_id);
CREATE INDEX IF NOT EXISTS fix_proposals_task_idx ON allgres_private.fix_proposals (task_id);
CREATE INDEX IF NOT EXISTS human_approvals_task_idx ON allgres_private.human_approvals (task_id);
CREATE INDEX IF NOT EXISTS function_calls_task_idx ON allgres_private.function_calls (task_id);
CREATE INDEX IF NOT EXISTS procedure_calls_task_idx ON allgres_private.procedure_calls (task_id);
CREATE INDEX IF NOT EXISTS work_results_task_idx ON allgres_private.work_results (task_id);
CREATE INDEX IF NOT EXISTS capability_search_events_task_idx ON allgres_private.capability_search_events (task_id);
CREATE INDEX IF NOT EXISTS agent_memories_source_session_idx ON allgres_private.agent_memories (source_session_id) WHERE source_session_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS agent_memories_source_task_idx ON allgres_private.agent_memories (source_task_id) WHERE source_task_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS user_agent_chat_sessions_session_idx ON allgres_private.user_agent_chat_sessions (session_id);
CREATE INDEX IF NOT EXISTS user_project_chat_sessions_session_idx ON allgres_private.user_project_chat_sessions (session_id);
CREATE INDEX IF NOT EXISTS conversations_of_session_idx ON allgres_private.conversations (session_id);
CREATE INDEX IF NOT EXISTS channel_messages_session_idx ON allgres_private.channel_messages (session_id);
CREATE INDEX IF NOT EXISTS room_proposals_message_idx ON allgres_private.room_proposals (message_id);
CREATE INDEX IF NOT EXISTS decision_records_created_idx ON allgres_private.decision_records (created_at);

-- Which sessions may go (of p_of, when given). One stays whole while anything in it is
-- still going on or was touched since, waits for a person, or is being used to
-- try out a model or a draft.
CREATE OR REPLACE FUNCTION allgres_private.sessions_past_time(p_work timestamptz, p_chats timestamptz, p_of uuid[], p_limit int DEFAULT NULL)
RETURNS SETOF uuid LANGUAGE sql STABLE SET search_path = allgres_private, pg_temp AS $fn$
  SELECT s.session_id
  FROM sessions s
  CROSS JOIN LATERAL (
    SELECT CASE WHEN EXISTS (SELECT 1 FROM conversations c WHERE c.session_id = s.session_id)
                  OR EXISTS (SELECT 1 FROM user_agent_chat_sessions c WHERE c.session_id = s.session_id)
                  OR EXISTS (SELECT 1 FROM user_project_chat_sessions c WHERE c.session_id = s.session_id)
           THEN p_chats ELSE p_work END AS before OFFSET 0) b
  WHERE s.started_at < GREATEST(p_work, p_chats) AND (p_of IS NULL OR s.session_id = ANY (p_of))
    AND s.started_at < b.before AND (s.completed_at < b.before OR s.completed_at IS NULL)
    AND NOT EXISTS (SELECT 1 FROM conversations c WHERE c.session_id = s.session_id AND (c.updated_at >= b.before OR c.queued_message IS NOT NULL))
    AND NOT EXISTS (
      SELECT 1 FROM tasks t WHERE t.session_id = s.session_id AND (
        t.status NOT IN ('completed', 'failed', 'cancelled') OR t.updated_at >= b.before
        OR EXISTS (SELECT 1 FROM change_proposals p WHERE p.task_id = t.task_id AND p.status = 'pending')
        OR EXISTS (SELECT 1 FROM fix_proposals p WHERE p.task_id = t.task_id AND p.status = 'pending')
        OR EXISTS (SELECT 1 FROM human_approvals p WHERE p.task_id = t.task_id AND p.status = 'pending')
        OR EXISTS (SELECT 1 FROM tasks k WHERE k.parent_task_id = t.task_id AND k.session_id <> s.session_id)
        OR EXISTS (SELECT 1 FROM work_trial_runs r JOIN work_trials w USING (trial_id)
                   WHERE w.status = 'running' AND (r.task_id = t.task_id OR r.trial_task_id = t.task_id))
        OR EXISTS (SELECT 1 FROM procedure_draft_runs r JOIN procedure_drafts d USING (draft_id)
                   WHERE d.status IN ('writing', 'trying', 'failed') AND (r.task_id = t.task_id OR r.trial_task_id = t.task_id))
        OR EXISTS (SELECT 1 FROM procedure_draft_tasks r JOIN procedure_drafts d USING (draft_id)
                   WHERE d.status IN ('writing', 'trying', 'failed') AND r.task_id = t.task_id)
        OR EXISTS (SELECT 1 FROM step_cases c JOIN step_trial_answers a USING (case_id) JOIN step_trials x USING (trial_id)
                   WHERE c.task_id = t.task_id AND x.status = 'running')))
  LIMIT p_limit;
$fn$;

-- One round: looks at the next p_batch sessions, and removes at most p_batch * 10
-- rows of each list that stands alone. `more` says whether to come back at once;
-- when a pass is over, the next one starts ten minutes later.
CREATE OR REPLACE FUNCTION allgres_public.fn_prune(p_batch int DEFAULT 100)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
DECLARE
  v_work timestamptz := retention_cutoff('work');
  v_chats timestamptz := retention_cutoff('chats');
  v_audit timestamptz := retention_cutoff('audit');
  v_rows int := p_batch * 10;
  keep retention%ROWTYPE; v_sessions uuid[]; v_tasks uuid[]; v_ids uuid[]; v_at timestamptz; v_id uuid;
  n int; v_removed bigint := 0; v_more boolean := false;
BEGIN
  IF COALESCE(v_work, v_chats, v_audit) IS NULL OR NOT pg_try_advisory_xact_lock(hashtext('allgres.fn_prune')) THEN
    RETURN jsonb_build_object('removed', 0, 'more', false);
  END IF;

  SELECT * INTO keep FROM retention;
  IF keep.next_pass > now() THEN
    RETURN jsonb_build_object('removed', 0, 'more', false);
  END IF;

  SELECT array_agg(x.session_id), (array_agg(x.started_at ORDER BY x.started_at DESC, x.session_id DESC))[1],
         (array_agg(x.session_id ORDER BY x.started_at DESC, x.session_id DESC))[1]
  INTO v_sessions, v_at, v_id
  FROM (SELECT session_id, started_at FROM sessions
        WHERE started_at < GREATEST(v_work, v_chats)
          AND started_at >= COALESCE(keep.passed_at, '-infinity')
          AND (keep.passed_at IS NULL OR (started_at, session_id) > (keep.passed_at, keep.passed_id))
        ORDER BY started_at, session_id LIMIT p_batch) x;
  v_more := cardinality(v_sessions) = p_batch;
  IF v_sessions IS NOT NULL THEN
    v_sessions := ARRAY(SELECT sessions_past_time(v_work, v_chats, v_sessions));
  END IF;
  IF cardinality(v_sessions) > 0 THEN
    -- Somebody may have just written in one of them: lock, and look again.
    PERFORM 1 FROM sessions WHERE session_id = ANY (v_sessions) FOR UPDATE;
    v_sessions := ARRAY(SELECT sessions_past_time(v_work, v_chats, v_sessions));
    v_tasks := ARRAY(SELECT task_id FROM tasks WHERE session_id = ANY (v_sessions));
    UPDATE schedules SET last_session_id = NULL WHERE last_session_id = ANY (v_sessions);
    UPDATE channel_messages SET session_id = NULL WHERE session_id = ANY (v_sessions);
    DELETE FROM user_agent_chat_sessions WHERE session_id = ANY (v_sessions);
    DELETE FROM user_project_chat_sessions WHERE session_id = ANY (v_sessions);
    DELETE FROM conversations WHERE session_id = ANY (v_sessions);
    DELETE FROM execution_logs WHERE task_id = ANY (v_tasks);  GET DIAGNOSTICS n = ROW_COUNT;  v_removed := v_removed + n;
    DELETE FROM outbound_calls WHERE task_id = ANY (v_tasks);  GET DIAGNOSTICS n = ROW_COUNT;  v_removed := v_removed + n;
    DELETE FROM sql_calls WHERE task_id = ANY (v_tasks);       GET DIAGNOSTICS n = ROW_COUNT;  v_removed := v_removed + n;
    DELETE FROM capability_search_events WHERE task_id = ANY (v_tasks);
    DELETE FROM human_approvals WHERE task_id = ANY (v_tasks);
    DELETE FROM change_proposals WHERE task_id = ANY (v_tasks);
    DELETE FROM fix_proposals WHERE task_id = ANY (v_tasks);
    -- The rest of what belongs to a task goes with it (ON DELETE CASCADE).
    DELETE FROM tasks WHERE task_id = ANY (v_tasks);           GET DIAGNOSTICS n = ROW_COUNT;  v_removed := v_removed + n;
    DELETE FROM sessions WHERE session_id = ANY (v_sessions);  GET DIAGNOSTICS n = ROW_COUNT;  v_removed := v_removed + n;
  END IF;

  IF v_work IS NOT NULL THEN
    DELETE FROM inbound_events WHERE event_id IN (
      SELECT event_id FROM inbound_events WHERE received_at < v_work AND status <> 'held' LIMIT v_rows);
    GET DIAGNOSTICS n = ROW_COUNT;  v_removed := v_removed + n;  v_more := v_more OR n = v_rows;
    DELETE FROM capability_search_events WHERE event_id IN (
      SELECT event_id FROM capability_search_events WHERE created_at < v_work AND task_id IS NULL LIMIT v_rows);
    GET DIAGNOSTICS n = ROW_COUNT;  v_removed := v_removed + n;  v_more := v_more OR n = v_rows;
  END IF;

  IF v_chats IS NOT NULL THEN
    DELETE FROM conversations WHERE conversation_id IN (
      SELECT conversation_id FROM conversations WHERE session_id IS NULL AND updated_at < v_chats LIMIT v_rows);
    GET DIAGNOSTICS n = ROW_COUNT;  v_removed := v_removed + n;  v_more := v_more OR n = v_rows;
    DELETE FROM room_proposals WHERE created_at < v_chats AND status <> 'pending';
    DELETE FROM room_messages WHERE message_id IN (
      SELECT m.message_id FROM room_messages m WHERE m.created_at < v_chats
        AND NOT EXISTS (SELECT 1 FROM room_proposals p WHERE p.message_id = m.message_id) LIMIT v_rows);
    GET DIAGNOSTICS n = ROW_COUNT;  v_removed := v_removed + n;  v_more := v_more OR n = v_rows;
    DELETE FROM channel_messages WHERE message_id IN (
      SELECT message_id FROM channel_messages WHERE created_at < v_chats LIMIT v_rows);
    GET DIAGNOSTICS n = ROW_COUNT;  v_removed := v_removed + n;  v_more := v_more OR n = v_rows;
  END IF;

  IF v_audit IS NOT NULL THEN
    -- A record goes with its labels, and stays while one of them is newer.
    v_ids := ARRAY(SELECT r.record_id FROM decision_records r WHERE r.created_at < v_audit
      AND NOT EXISTS (SELECT 1 FROM decision_labels l WHERE l.record_id = r.record_id AND l.labeled_at >= v_audit)
      ORDER BY r.created_at LIMIT v_rows);
    DELETE FROM decision_labels WHERE record_id = ANY (v_ids);
    DELETE FROM decision_records WHERE record_id = ANY (v_ids);
    GET DIAGNOSTICS n = ROW_COUNT;  v_removed := v_removed + n;  v_more := v_more OR n = v_rows;
    DELETE FROM decision_asks WHERE created_at < v_audit AND status NOT IN ('queued', 'in_flight');
    DELETE FROM decision_rule_checks WHERE checked_at < v_audit;
    DELETE FROM audit_log WHERE audit_id IN (
      SELECT audit_id FROM audit_log WHERE created_at < v_audit ORDER BY created_at LIMIT v_rows);
    GET DIAGNOSTICS n = ROW_COUNT;  v_removed := v_removed + n;  v_more := v_more OR n = v_rows;
  END IF;

  v_more := COALESCE(v_more, false);
  UPDATE retention SET removed = removed + v_removed,
    removed_at = CASE WHEN v_removed > 0 THEN now() ELSE removed_at END,
    -- The pass over the sessions goes on, or starts over.
    passed_at = CASE WHEN v_more THEN COALESCE(v_at, passed_at) END,
    passed_id = CASE WHEN v_more THEN COALESCE(v_id, passed_id) END,
    next_pass = CASE WHEN v_more THEN '-infinity' ELSE now() + interval '10 minutes' END;
  RETURN jsonb_build_object('removed', v_removed, 'more', v_more);
EXCEPTION WHEN OTHERS THEN
  -- The worker goes on with its other work; the next round tries again.
  RAISE WARNING 'removing old records: %', SQLERRM;
  RETURN jsonb_build_object('removed', 0, 'more', false, 'error', SQLERRM);
END;
$fn$;

CREATE OR REPLACE FUNCTION allgres_private.check_retention_days(VARIADIC p_days int[])
RETURNS void LANGUAGE plpgsql IMMUTABLE AS $fn$
BEGIN
  IF EXISTS (SELECT 1 FROM unnest(p_days) d WHERE d NOT BETWEEN 1 AND 36500) THEN
    RAISE EXCEPTION 'days must be from 1 to 36500, or empty to keep forever' USING ERRCODE = 'P0001';
  END IF;
END;
$fn$;

-- The setting, and what these numbers of days would remove now (counted up to
-- 10,000 of each).
CREATE OR REPLACE FUNCTION allgres_public.fn_retention(p_work int DEFAULT NULL, p_chats int DEFAULT NULL, p_audit int DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  PERFORM check_retention_days(p_work, p_chats, p_audit);
  RETURN (SELECT jsonb_build_object('ok', true,
    'work_days', r.work_days, 'chats_days', r.chats_days, 'audit_days', r.audit_days,
    'removed', COALESCE(r.removed, 0), 'removed_at', r.removed_at,
    'database_bytes', pg_database_size(current_database()),
    'would_remove', jsonb_build_object(
      'work', (SELECT count(*) FROM sessions_past_time(now() - make_interval(days => p_work), NULL, NULL, 10000)),
      'chats', (SELECT count(*) FROM sessions_past_time(NULL, now() - make_interval(days => p_chats), NULL, 10000)),
      'audit', (SELECT count(*) FROM (SELECT FROM audit_log WHERE created_at < now() - make_interval(days => p_audit) LIMIT 10000) x)))
  FROM (SELECT 1) one LEFT JOIN retention r ON true);
END;
$fn$;

-- NULL keeps that kind forever.
CREATE OR REPLACE FUNCTION allgres_public.fn_set_retention(p_work int, p_chats int, p_audit int)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = allgres_private, pg_temp AS $fn$
BEGIN
  PERFORM check_retention_days(p_work, p_chats, p_audit);
  INSERT INTO retention (work_days, chats_days, audit_days) VALUES (p_work, p_chats, p_audit)
  ON CONFLICT (only_row) DO UPDATE SET work_days = p_work, chats_days = p_chats, audit_days = p_audit,
    passed_at = NULL, passed_id = NULL, next_pass = '-infinity';
  PERFORM audit('settings.set_retention', jsonb_build_object('work_days', p_work, 'chats_days', p_chats, 'audit_days', p_audit));
  RETURN jsonb_build_object('ok', true);
END;
$fn$;
