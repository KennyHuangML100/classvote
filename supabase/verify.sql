-- ClassVote 安裝檢查：在 SQL Editor 執行，每一列的 ok 都應該是 true
select '資料表 11 張' as 檢查項目, count(*) = 11 as ok, count(*)::text as 實際
  from pg_tables where schemaname = 'public' and tablename like 'cv\_%'
union all
select '所有 cv_ 資料表都開了 RLS', bool_and(c.relrowsecurity), count(*) filter (where not c.relrowsecurity)::text || ' 張沒開'
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and c.relkind = 'r' and c.relname like 'cv\_%'
union all
select '網頁（anon）不能直接讀資料表', not bool_or(has_table_privilege('anon', c.oid, 'select')), ''
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'public' and c.relkind = 'r' and c.relname like 'cv\_%'
union all
select '登入函式 cv_login2 可以被網頁呼叫', has_function_privilege('anon', 'public.cv_login2(text,text,text)', 'execute'), ''
union all
select '建立管理者 cv_setup_admin 網頁不能呼叫', not has_function_privilege('anon', 'public.cv_setup_admin(text,text,text)', 'execute'), ''
union all
select '已建立管理者帳號', count(*) >= 1, count(*)::text || ' 位'
  from public.cv_teachers where role = 'admin' and active
union all
select 'pgcrypto 可用（密碼加密）', count(*) = 1, ''
  from pg_extension where extname = 'pgcrypto';
