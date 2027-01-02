-- One line for every part of what the extension installs, for comparing two databases.
WITH ns AS (SELECT oid, nspname, nspowner, nspacl FROM pg_namespace WHERE nspname IN ('allgres', 'allgres_private', 'allgres_public', 'allgres_functions')),
rel AS (SELECT c.*, n.nspname || '.' || c.relname AS name FROM pg_class c JOIN ns n ON n.oid = c.relnamespace WHERE c.relkind IN ('r', 'v', 'S', 'm')),
member AS (SELECT classid, objid FROM pg_depend d JOIN pg_extension e ON e.oid = d.refobjid AND e.extname = 'allgres' WHERE d.deptype = 'e')
SELECT line FROM (
  SELECT 'schema ' || nspname || ' ' || nspowner::regrole || ' ' || ARRAY(SELECT unnest(nspacl)::text ORDER BY 1)::text AS line FROM ns
  UNION ALL SELECT concat_ws(' ', 'relation', name, relkind, relowner::regrole, relrowsecurity, ARRAY(SELECT unnest(relacl)::text ORDER BY 1), reloptions,
    (SELECT true FROM member WHERE classid = 'pg_class'::regclass AND objid = rel.oid),
    CASE relkind WHEN 'v' THEN md5(pg_get_viewdef(oid)) END) FROM rel
  UNION ALL SELECT concat_ws(' ', 'column', name, attname, format_type(atttypid, atttypmod), attnotnull, pg_get_expr(adbin, adrelid), attacl)
    FROM rel JOIN pg_attribute a ON attrelid = rel.oid AND attnum > 0 AND NOT attisdropped LEFT JOIN pg_attrdef ON adrelid = attrelid AND adnum = attnum
  UNION ALL SELECT concat_ws(' ', 'constraint', name, conname, pg_get_constraintdef(c.oid), convalidated) FROM rel JOIN pg_constraint c ON conrelid = rel.oid
  UNION ALL SELECT concat_ws(' ', 'index', pg_get_indexdef(indexrelid)) FROM rel JOIN pg_index ON indrelid = rel.oid
  UNION ALL SELECT concat_ws(' ', 'trigger', pg_get_triggerdef(t.oid), tgenabled) FROM rel JOIN pg_trigger t ON tgrelid = rel.oid AND NOT tgisinternal
  UNION ALL SELECT concat_ws(' ', 'function', p.oid::regprocedure, pg_get_function_arguments(p.oid), pg_get_function_result(p.oid), prokind, proowner::regrole, prosecdef,
    provolatile, proisstrict, proparallel, proconfig, ARRAY(SELECT unnest(proacl)::text ORDER BY 1), md5(prosrc))
    FROM pg_proc p JOIN member m ON m.classid = 'pg_proc'::regclass AND m.objid = p.oid
  UNION ALL SELECT concat_ws(' ', 'default rights', n.nspname, defaclrole::regrole, defaclobjtype, ARRAY(SELECT unnest(defaclacl)::text ORDER BY 1))
    FROM pg_default_acl JOIN ns n ON n.oid = defaclnamespace
  UNION ALL SELECT concat_ws(' ', 'dumped', c.oid::regclass, cond) FROM pg_extension, unnest(extconfig, extcondition) AS u(tab, cond) JOIN pg_class c ON c.oid = u.tab WHERE extname = 'allgres'
  UNION ALL SELECT 'version ' || extversion FROM pg_extension WHERE extname = 'allgres'
) x ORDER BY line COLLATE "C";
