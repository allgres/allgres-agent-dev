-- The real worker removes what is past its time (docs/retention.md), also when
-- much that must stay is in the way.
\set ON_ERROR_STOP on
CREATE TEMP TABLE rt AS SELECT agent_id, now() - interval '40 days' AS old FROM allgres_private.agents WHERE name = 'general';
INSERT INTO allgres_private.sessions (agent_id, goal, status, started_at, completed_at)
SELECT agent_id, 'retention ' || CASE WHEN i % 2 = 0 THEN 'done' ELSE 'waiting' END, 'completed', old + i * interval '1 second', old + i * interval '1 second' FROM rt, generate_series(1, 1000) i;
INSERT INTO allgres_private.tasks (session_id, agent_id, status, created_at, updated_at)
SELECT session_id, agent_id, CASE goal WHEN 'retention done' THEN 'completed' ELSE 'waiting_human' END, started_at, started_at
FROM allgres_private.sessions WHERE goal LIKE 'retention %';
INSERT INTO allgres_private.execution_logs (task_id, step_number, role, content, created_at)
SELECT t.task_id, 1, 'user', '"x"', t.created_at FROM allgres_private.tasks t JOIN allgres_private.sessions s USING (session_id) WHERE s.goal LIKE 'retention %';
SELECT allgres_public.fn_set_retention(30, NULL, NULL);

DO $c$
DECLARE n_done int; n_wait int;
BEGIN
  FOR i IN 1..240 LOOP
    SELECT count(*) FILTER (WHERE goal = 'retention done'), count(*) FILTER (WHERE goal = 'retention waiting') INTO n_done, n_wait
    FROM allgres_private.sessions;
    EXIT WHEN n_done = 0;
    PERFORM pg_sleep(0.25);
    COMMIT;
  END LOOP;
  IF n_done <> 0 OR n_wait <> 500 THEN RAISE EXCEPTION 'left: % finished, % waiting', n_done, n_wait; END IF;
  IF (SELECT removed FROM allgres_private.retention) < 1500 THEN RAISE EXCEPTION 'the count is wrong'; END IF;
END
$c$;
SELECT allgres_public.fn_set_retention(NULL, NULL, NULL);
UPDATE allgres_private.tasks SET status = 'cancelled' WHERE status = 'waiting_human' AND session_id IN (SELECT session_id FROM allgres_private.sessions WHERE goal = 'retention waiting');
