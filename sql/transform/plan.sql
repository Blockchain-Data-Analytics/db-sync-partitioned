-- Generates the statements that turn public.:tbl into a range-partitioned table. Read-only (catalog + SELECT).
-- Output: one line per step, "<ord>:<label>" TAB "<single-line SQL>". Lines starting "--" are warnings.
-- usage: psql -X -At -F "$(printf '\t')" -v tbl=tx -v key=id -v width=6000000 -v premake=4 -v first_to= -v maxkey=123 -f plan.sql
-- Offline only: db-sync must be stopped (tx_out.consumed_by_tx_id is UPDATEd, so an online copy would go stale).
-- New objects get a "_p" suffix and are renamed in the swap step (index names are schema-wide).
\set QUIET on
WITH
t AS (SELECT :'tbl'::text AS tbl, :'tbl' || '_p' AS np, :'key'::text AS key, :'width'::bigint AS width,
             :'premake'::int AS premake, nullif(:'first_to','')::bigint AS first_to, :'maxkey'::bigint AS maxkey,
             ('public.' || quote_ident(:'tbl'))::regclass AS oid),
cls AS (SELECT t.*, pg_get_userbyid(c.relowner) AS owner, c.reloptions, c.relreplident,
               (SELECT spcname FROM pg_tablespace WHERE oid = c.reltablespace) AS spc
        FROM t JOIN pg_class c ON c.oid = t.oid),
-- partition bounds: optional oversize first partition, then fixed width, up to the partition holding max(key);
-- pg_partman (create_parent in the swap step) premakes the ones ahead. Names follow pg_partman: <table>_p<lower bound>.
bounds AS (
  SELECT 0::bigint AS lo, first_to AS hi, 0 AS ord FROM t WHERE first_to IS NOT NULL
  UNION ALL
  SELECT coalesce(first_to,0) + j * width, coalesce(first_to,0) + (j+1) * width, j + 1
  FROM t, generate_series(0, greatest(0, ceil((maxkey + 1 - coalesce(first_to,0))::numeric / width)::int) - 1) j),
cols AS (SELECT string_agg(quote_ident(attname), ', ' ORDER BY attnum) AS l
         FROM pg_attribute, t WHERE attrelid = t.oid AND attnum > 0 AND NOT attisdropped AND attgenerated = ''),
spcopt AS (SELECT coalesce(' TABLESPACE ' || quote_ident(spc), '') AS s,
                  coalesce(' WITH (' || array_to_string(reloptions, ', ') || ')', '') AS w FROM cls),
pm AS (SELECT extnamespace::regnamespace::text AS nsp FROM pg_extension WHERE extname = 'pg_partman'),
steps(ord, label, stmt) AS (
  SELECT 1000, 'create-parent',
         format('CREATE TABLE public.%I (LIKE public.%I INCLUDING DEFAULTS INCLUDING GENERATED INCLUDING STORAGE INCLUDING COMMENTS) PARTITION BY RANGE (%I)', np, tbl, key)
    FROM t
  UNION ALL
  SELECT 2000 + b.ord, 'create-part-' || b.lo,
         format('CREATE TABLE public.%I PARTITION OF public.%I FOR VALUES FROM (%s) TO (%s)%s%s',
                t.tbl || '_p' || b.lo, t.np, b.lo, b.hi, s.w, s.s)
    FROM bounds b, t, spcopt s
  UNION ALL
  SELECT 3000, 'create-part-default',
         format('CREATE TABLE public.%I PARTITION OF public.%I DEFAULT%s%s', tbl || '_default', np, s.w, s.s)
    FROM t, spcopt s
  UNION ALL
  SELECT 3500, 'owner',
         (SELECT string_agg(format('ALTER TABLE public.%I OWNER TO %I', n, cls.owner), '; ')
            FROM cls, (SELECT np AS n FROM t
                       UNION ALL SELECT tbl || '_p' || lo FROM bounds, t
                       UNION ALL SELECT tbl || '_default' FROM t) names)
  UNION ALL
  -- data copy, one transaction per range, resumable
  SELECT 4000 + b.ord, 'copy-' || b.lo,
         format('INSERT INTO public.%I (%s) SELECT %s FROM public.%I WHERE %I >= %s AND %I < %s',
                t.np, cols.l, cols.l, t.tbl, t.key, b.lo, t.key, b.hi)
    FROM bounds b, t, cols WHERE b.lo <= t.maxkey
  UNION ALL
  -- constraints (partition key appended to unique/primary key when missing)
  SELECT 5000 + row_number() OVER (ORDER BY con.conname), 'constraint-' || con.conname,
         CASE WHEN con.contype = 'c' THEN format('ALTER TABLE public.%I ADD CONSTRAINT %I %s', t.np, con.conname, pg_get_constraintdef(con.oid))
              ELSE format('ALTER TABLE public.%I ADD CONSTRAINT %I %s (%s)%s', t.np, con.conname || '_p',
                          CASE con.contype WHEN 'p' THEN 'PRIMARY KEY' ELSE 'UNIQUE' END,
                          (SELECT string_agg(quote_ident(a.attname), ', ' ORDER BY k.ord) FROM unnest(con.conkey) WITH ORDINALITY k(n, ord) JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.n)
                          || CASE WHEN t.key = ANY (SELECT a.attname FROM unnest(con.conkey) k(n) JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.n) THEN '' ELSE ', ' || quote_ident(t.key) END,
                          coalesce(' USING INDEX TABLESPACE ' || quote_ident((SELECT spcname FROM pg_tablespace s JOIN pg_class ic ON ic.reltablespace = s.oid WHERE ic.oid = con.conindid)), '')) END
    FROM pg_constraint con, t WHERE con.conrelid = t.oid AND con.contype IN ('p', 'u', 'c')
  UNION ALL
  -- plain indexes: same definition on the new parent
  SELECT 6000 + row_number() OVER (ORDER BY ic.relname), 'index-' || ic.relname,
         CASE WHEN i.indisunique AND NOT (t.key = ANY (SELECT a.attname FROM pg_attribute a WHERE a.attrelid = t.oid AND a.attnum = ANY (i.indkey::int2[])))
              THEN '-- MANUAL: unique index ' || ic.relname || ' lacks the partition key, cannot be partitioned as is'
              ELSE replace(regexp_replace(pg_get_indexdef(i.indexrelid), '^(CREATE (UNIQUE )?INDEX )\S+ ON (ONLY )?\S+ ', '\1' || quote_ident(ic.relname || '_p') || ' ON public.' || quote_ident(t.np) || ' '),
                           CASE WHEN position(' WHERE ' IN pg_get_indexdef(i.indexrelid)) > 0 THEN ' WHERE ' ELSE '' END || '',
                           CASE WHEN position(' WHERE ' IN pg_get_indexdef(i.indexrelid)) > 0 AND ic.reltablespace <> 0
                                THEN ' TABLESPACE ' || quote_ident((SELECT spcname FROM pg_tablespace WHERE oid = ic.reltablespace)) || ' WHERE ' ELSE ' WHERE ' END)
                   || CASE WHEN position(' WHERE ' IN pg_get_indexdef(i.indexrelid)) = 0 AND ic.reltablespace <> 0
                           THEN ' TABLESPACE ' || quote_ident((SELECT spcname FROM pg_tablespace WHERE oid = ic.reltablespace)) ELSE '' END END
    FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid, t
   WHERE i.indrelid = t.oid AND NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conindid = i.indexrelid AND c.conrelid = t.oid)
  UNION ALL
  SELECT 7000, 'analyze', format('ANALYZE public.%I', np) FROM t
  UNION ALL
  -- swap: one transaction. Row counts are compared under the lock.
  SELECT 8000, 'swap',
    'BEGIN; ' ||
    format('LOCK TABLE public.%I IN ACCESS EXCLUSIVE MODE; ', t.tbl) ||
    format('DO $chk$ BEGIN IF (SELECT count(*) FROM public.%I) <> (SELECT count(*) FROM public.%I) THEN RAISE EXCEPTION ''row count mismatch between %s and %s''; END IF; END $chk$; ', t.tbl, t.np, t.tbl, t.np) ||
    format('ALTER TABLE public.%I RENAME TO %I; ', t.tbl, t.tbl || '_old') ||
    coalesce((SELECT string_agg(format('ALTER INDEX public.%I RENAME TO %I; ', ic.relname, ic.relname || '_old'), '' ORDER BY ic.relname)
                FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid WHERE i.indrelid = t.oid), '') ||
    format('ALTER TABLE public.%I RENAME TO %I; ', t.np, t.tbl) ||
    coalesce((SELECT string_agg(format('ALTER INDEX public.%I RENAME TO %I; ', ic.relname || '_p', ic.relname), '' ORDER BY ic.relname)
                FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid WHERE i.indrelid = t.oid
                 AND NOT (i.indisunique AND NOT (t.key = ANY (SELECT a.attname FROM pg_attribute a WHERE a.attrelid = t.oid AND a.attnum = ANY (i.indkey::int2[]))) AND NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conindid = i.indexrelid AND c.conrelid = t.oid))), '') ||
    coalesce((SELECT string_agg(format('ALTER SEQUENCE public.%I OWNED BY public.%I.%I; ', s.relname, t.tbl, a.attname), '')
                FROM pg_depend d JOIN pg_class s ON s.oid = d.objid AND s.relkind = 'S' JOIN pg_attribute a ON a.attrelid = d.refobjid AND a.attnum = d.refobjsubid
               WHERE d.refobjid = t.oid AND d.deptype = 'a'), '') ||
    coalesce((SELECT string_agg(format('GRANT %s ON TABLE public.%I TO %s; ', g.privs, t.tbl, g.grantee), '')
                FROM (SELECT CASE WHEN x.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(x.grantee)) END AS grantee,
                             string_agg(x.privilege_type, ', ' ORDER BY x.privilege_type) AS privs
                        FROM pg_class c, aclexplode(c.relacl) x WHERE c.oid = t.oid AND x.grantee <> c.relowner GROUP BY x.grantee) g), '') ||
    (SELECT CASE c.relreplident
              WHEN 'f' THEN format('ALTER TABLE public.%I REPLICA IDENTITY FULL; ', t.tbl)
              WHEN 'i' THEN format('ALTER TABLE public.%I REPLICA IDENTITY USING INDEX %I; ', t.tbl, (SELECT ic.relname FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid WHERE i.indrelid = t.oid AND i.indisreplident))
              ELSE '' END FROM pg_class c WHERE c.oid = t.oid) ||
    -- relation options of future partitions come from a template table, which must exist before create_parent
    -- (the premade partitions are created inside it); no template when the source has no options
    coalesce(format('CREATE TABLE public.%I (LIKE public.%I) WITH (%s); ', t.tbl || '_template', t.tbl, array_to_string(cls.reloptions, ', ')), '') ||
    -- hand the finished set to pg_partman: it adopts the partitions named <table>_p<lower bound>, premakes `premake` ahead
    format('SELECT %I.create_parent(p_parent_table := %L, p_control := %L, p_interval := %L, p_premake := %s, p_start_partition := %L, p_default_table := false, p_jobmon := false%s); ',
           pm.nsp, 'public.' || t.tbl, t.key, t.width, t.premake,
           CASE WHEN t.first_to IS NOT NULL AND t.maxkey >= t.first_to THEN t.first_to + ((t.maxkey - t.first_to) / t.width) * t.width
                WHEN t.first_to IS NOT NULL THEN 0 ELSE (t.maxkey / t.width) * t.width END,
           CASE WHEN cls.reloptions IS NOT NULL THEN format(', p_template_table := %L', 'public.' || t.tbl || '_template') ELSE '' END) ||
    'COMMIT'
    FROM t JOIN cls ON true JOIN pm ON true
  UNION ALL
  SELECT 9000 + row_number() OVER (), 'warn-trigger',
         format('-- WARN: trigger %s on %s is not carried over (%s)', tg.tgname, t.tbl, 'recreate after swap')
    FROM pg_trigger tg, t WHERE tg.tgrelid = t.oid AND NOT tg.tgisinternal
  UNION ALL
  SELECT 9100 + row_number() OVER (), 'warn-view',
         format('-- WARN: view/rule %s depends on %s and will keep pointing at %s_old', r.ev_class::regclass, t.tbl, t.tbl)
    FROM pg_depend d JOIN pg_rewrite r ON r.oid = d.objid AND d.classid = 'pg_rewrite'::regclass, t
   WHERE d.refobjid = t.oid AND r.ev_class <> t.oid
  UNION ALL
  SELECT 9200 + row_number() OVER (), 'warn-fk',
         format('-- WARN: foreign key %s involves %s: not copied', con.conname, t.tbl)
    FROM pg_constraint con, t WHERE (con.conrelid = t.oid OR con.confrelid = t.oid) AND con.contype IN ('f', 'x')
)
SELECT ord || ':' || label, stmt FROM steps WHERE stmt IS NOT NULL ORDER BY ord;
