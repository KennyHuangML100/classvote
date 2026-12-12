-- 課堂互動 v11：多位老師帳號、資料依老師分開、共用範本
-- 需先跑過 001～010。可重複執行，不會動到既有課堂的資料。
--
-- 1. 新增 cv_teachers（帳號、顯示名稱、密碼雜湊、角色 admin／teacher、啟用、首次登入要改密碼、輸錯鎖定）。
-- 2. 課堂、範本、名單加「擁有者」；通行證記錄是哪位老師。既有資料全部歸到管理者帳號。
-- 3. 從舊版升級：管理者的密碼＝原本的主密碼（第一次登入後自動改成 bcrypt 雜湊）。
--    全新安裝：不會自動建立管理者，請另外執行 cv_setup_admin（見 README／AGENTS.md）。
-- 4. 老師只看得到、改得到自己的課堂、範本、名單；管理者看得到所有老師的課堂與學生作答。
-- 5. 範本可「分享給所有老師」：其他老師看得到、可用來開課或複製，但不能修改原稿。
-- 6. 課堂鑰匙網址（#c=…&k=…）照舊可用。
--
-- ★ 從舊版升級時，可把下面的 v_admin_login 改成你要的管理者帳號（例如你的 Email）。

-- 1. 表與欄位 ----------------------------------------------------------------
create table if not exists public.cv_teachers (
  id uuid primary key default gen_random_uuid(),
  login text not null unique,
  name text not null,
  pw_hash text not null,
  role text not null default 'teacher' check (role in ('admin', 'teacher')),
  active boolean not null default true,
  must_change boolean not null default false,
  failed int not null default 0,
  locked_until timestamptz,
  created_at timestamptz not null default now(),
  last_login_at timestamptz
);
alter table public.cv_teachers enable row level security;
revoke all on public.cv_teachers from anon, authenticated;

alter table public.cv_tokens add column if not exists teacher_id uuid references public.cv_teachers(id) on delete cascade;
alter table public.cv_sessions add column if not exists owner_id uuid references public.cv_teachers(id) on delete set null;
alter table public.cv_templates add column if not exists owner_id uuid references public.cv_teachers(id) on delete cascade;
alter table public.cv_templates add column if not exists shared boolean not null default false;
alter table public.cv_rosters add column if not exists owner_id uuid references public.cv_teachers(id) on delete cascade;
create index if not exists cv_sessions_owner_idx on public.cv_sessions(owner_id);
create index if not exists cv_templates_owner_idx on public.cv_templates(owner_id);
create index if not exists cv_rosters_owner_idx on public.cv_rosters(owner_id);

-- 2. 建立管理者帳號，既有資料歸給他 --------------------------------------------
do $$
declare
  v_admin_login text := 'admin';
  v_id uuid; v_master text;
begin
  select id into v_id from public.cv_teachers where role = 'admin' order by created_at limit 1;
  if v_id is null then
    select master_hash into v_master from public.cv_config where id = 1;
    if v_master is null then return; end if;   -- 全新安裝：之後用 cv_setup_admin 建立管理者
    insert into public.cv_teachers (login, name, pw_hash, role)
    values (lower(trim(v_admin_login)), '管理者', 'sha256:' || v_master, 'admin')
    returning id into v_id;
  end if;
  update public.cv_sessions set owner_id = v_id where owner_id is null;
  update public.cv_templates set owner_id = v_id where owner_id is null;
  update public.cv_rosters set owner_id = v_id where owner_id is null;
  update public.cv_tokens set teacher_id = v_id where teacher_id is null;   -- 已登入的裝置不必重新登入
end $$;

-- 3. 內部工具 ---------------------------------------------------------------
create or replace function public.cv_pw_ok(p_hash text, p_pw text)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  if p_hash is null or p_pw is null then return false; end if;
  if p_hash like '$2%' then return extensions.crypt(p_pw, p_hash) = p_hash; end if;
  if p_hash like 'sha256:%' then return p_hash = 'sha256:' || public.cv_hash(p_pw); end if;
  return false;
end $$;
revoke execute on function public.cv_pw_ok(text, text) from public, anon, authenticated;

create or replace function public.cv_pw_make(p_pw text)
returns text language plpgsql security definer set search_path = '' as $$
begin
  if length(coalesce(p_pw, '')) < 8 then raise exception 'password_too_short'; end if;
  return extensions.crypt(p_pw, extensions.gen_salt('bf', 10));
end $$;
revoke execute on function public.cv_pw_make(text) from public, anon, authenticated;

-- 通行證 → 老師（停用的老師、過期的通行證都回傳 null）
create or replace function public.cv_token_teacher(p_token text)
returns public.cv_teachers language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers;
begin
  if p_token is null or length(p_token) < 20 then return null; end if;
  select te.* into t from public.cv_tokens k join public.cv_teachers te on te.id = k.teacher_id
  where k.token_hash = public.cv_hash(p_token) and k.expires_at > now() and te.active;
  if t.id is null then return null; end if;
  update public.cv_tokens set last_used_at = now()
  where token_hash = public.cv_hash(p_token) and last_used_at < now() - interval '5 minutes';
  return t;
end $$;
revoke execute on function public.cv_token_teacher(text) from public, anon, authenticated;

create or replace function public.cv_token_ok(p_token text)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  return (public.cv_token_teacher(p_token)).id is not null;
end $$;
revoke execute on function public.cv_token_ok(text) from public, anon, authenticated;

create or replace function public.cv_teacher(p_token text)
returns public.cv_teachers language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers;
begin
  t := public.cv_token_teacher(p_token);
  if t.id is null then raise exception 'unauthorized' using errcode = '28000'; end if;
  return t;
end $$;
revoke execute on function public.cv_teacher(text) from public, anon, authenticated;

create or replace function public.cv_require_teacher(p_token text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.cv_teacher(p_token);
end $$;
revoke execute on function public.cv_require_teacher(text) from public, anon, authenticated;

create or replace function public.cv_require_admin(p_token text)
returns public.cv_teachers language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers;
begin
  t := public.cv_teacher(p_token);
  if t.role <> 'admin' then raise exception 'not_admin'; end if;
  return t;
end $$;
revoke execute on function public.cv_require_admin(text) from public, anon, authenticated;

-- 課堂鑰匙，或「這堂課的擁有者／管理者」的通行證，才能操作課堂
create or replace function public.cv_admin_session(p_code text, p_key text)
returns public.cv_sessions language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; t public.cv_teachers;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then raise exception 'unauthorized' using errcode = '28000'; end if;
  if s.admin_hash = public.cv_hash(p_key) then return s; end if;
  t := public.cv_token_teacher(p_key);
  if t.id is not null and (t.role = 'admin' or s.owner_id = t.id) then return s; end if;
  raise exception 'unauthorized' using errcode = '28000';
end $$;
revoke execute on function public.cv_admin_session(text, text) from public, anon, authenticated;

create or replace function public.cv_me_json(t public.cv_teachers)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('id', t.id, 'login', t.login, 'name', t.name, 'role', t.role, 'must_change', t.must_change)
$$;
revoke execute on function public.cv_me_json(public.cv_teachers) from public, anon, authenticated;

-- 4. 登入、登出、改密碼 -------------------------------------------------------
-- 登入失敗不丟例外（丟例外會連「輸錯次數」一起復原），改回傳 {error}
create or replace function public.cv_login2(p_login text, p_password text, p_label text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers; v_token text;
begin
  select * into t from public.cv_teachers where login = lower(trim(coalesce(p_login, '')));
  if t.id is null then perform pg_sleep(1); return jsonb_build_object('error', 'unauthorized'); end if;
  if t.locked_until is not null and t.locked_until > now() then return jsonb_build_object('error', 'locked'); end if;
  if not public.cv_pw_ok(t.pw_hash, p_password) then
    -- 連續輸錯 5 次鎖 15 分鐘
    update public.cv_teachers set
      locked_until = case when failed + 1 >= 5 then now() + interval '15 minutes' else null end,
      failed = case when failed + 1 >= 5 then 0 else failed + 1 end
    where id = t.id;
    perform pg_sleep(1);
    return jsonb_build_object('error', 'unauthorized');
  end if;
  if not t.active then return jsonb_build_object('error', 'disabled'); end if;
  update public.cv_teachers set failed = 0, locked_until = null, last_login_at = now(),
    pw_hash = case when pw_hash like '$2%' then pw_hash else extensions.crypt(p_password, extensions.gen_salt('bf', 10)) end
  where id = t.id;
  delete from public.cv_tokens where expires_at < now();
  v_token := 'cvt_' || translate(encode(extensions.gen_random_bytes(24), 'base64'), '+/=', '-_');
  insert into public.cv_tokens (token_hash, label, teacher_id) values (public.cv_hash(v_token), left(coalesce(p_label, ''), 80), t.id);
  return jsonb_build_object('token', v_token, 'me', public.cv_me_json(t));
end $$;

-- 舊版頁面（只有主密碼一格）：當成管理者登入
create or replace function public.cv_login(p_master text, p_label text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_login text; r jsonb;
begin
  select login into v_login from public.cv_teachers where role = 'admin' and active order by created_at limit 1;
  r := public.cv_login2(v_login, p_master, p_label);
  if r ? 'error' then raise exception 'unauthorized' using errcode = '28000'; end if;
  return r;
end $$;

create or replace function public.cv_t_me(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  return public.cv_me_json(public.cv_teacher(p_token));
end $$;

create or replace function public.cv_logout(p_token text, p_all boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers;
begin
  if coalesce(p_all, false) then
    t := public.cv_teacher(p_token);
    delete from public.cv_tokens where teacher_id = t.id;
  else
    delete from public.cv_tokens where token_hash = public.cv_hash(p_token);
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- 改自己的密碼：要舊密碼；改完後自己其他裝置一律登出，只保留這一台
create or replace function public.cv_change_password(p_token text, p_old text, p_new text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers;
begin
  t := public.cv_teacher(p_token);
  if not public.cv_pw_ok(t.pw_hash, p_old) then perform pg_sleep(1); raise exception 'wrong_password'; end if;
  if p_new = p_old then raise exception 'same_password'; end if;
  update public.cv_teachers set pw_hash = public.cv_pw_make(p_new), must_change = false where id = t.id;
  delete from public.cv_tokens where teacher_id = t.id and token_hash <> public.cv_hash(p_token);
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.cv_change_master(p_token text, p_old text, p_new text)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  return public.cv_change_password(p_token, p_old, p_new);
end $$;

-- 舊的「用主密碼直接開課」函式已不使用，關掉
do $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname = 'cv_create_session' loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
  end loop;
end $$;

-- 5. 帳號管理（只有管理者） ------------------------------------------------------
create or replace function public.cv_t_teachers(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  perform public.cv_require_admin(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', t.id, 'login', t.login, 'name', t.name, 'role', t.role, 'active', t.active, 'must_change', t.must_change,
      'locked', t.locked_until is not null and t.locked_until > now(),
      'created_at', t.created_at, 'last_login_at', t.last_login_at,
      'sessions', (select count(*) from public.cv_sessions s where s.owner_id = t.id),
      'templates', (select count(*) from public.cv_templates x where x.owner_id = t.id)
    ) order by t.role, t.created_at) from public.cv_teachers t), '[]'::jsonb);
end $$;

-- p_id = null：新增老師（要填帳號、名稱、初始密碼）。
-- 有 p_id：改名稱；p_password 有填＝重設密碼（對方下次登入要改密碼、已登入的裝置全部登出）；p_active 改啟用狀態
create or replace function public.cv_t_teacher_save(p_token text, p_id uuid, p_login text, p_name text, p_password text, p_active boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare me public.cv_teachers; t public.cv_teachers; v_login text := lower(trim(coalesce(p_login, '')));
  v_name text := left(trim(coalesce(p_name, '')), 40); v_id uuid;
begin
  me := public.cv_require_admin(p_token);
  if p_id is null then
    if length(v_login) < 3 or length(v_login) > 80 or v_login ~ '\s' then raise exception 'bad_login'; end if;
    if exists (select 1 from public.cv_teachers where login = v_login) then raise exception 'login_taken'; end if;
    if v_name = '' then raise exception 'name_required'; end if;
    if (select count(*) from public.cv_teachers) >= 200 then raise exception 'too_many_teachers'; end if;
    insert into public.cv_teachers (login, name, pw_hash, role, must_change)
    values (v_login, v_name, public.cv_pw_make(p_password), 'teacher', true) returning id into v_id;
    return jsonb_build_object('id', v_id);
  end if;
  select * into t from public.cv_teachers where id = p_id;
  if t.id is null then raise exception 'no_teacher'; end if;
  if v_name <> '' then update public.cv_teachers set name = v_name where id = t.id; end if;
  if v_login <> '' and v_login <> t.login then
    if length(v_login) < 3 or length(v_login) > 80 or v_login ~ '\s' then raise exception 'bad_login'; end if;
    if exists (select 1 from public.cv_teachers where login = v_login) then raise exception 'login_taken'; end if;
    update public.cv_teachers set login = v_login where id = t.id;
  end if;
  if coalesce(p_password, '') <> '' then
    update public.cv_teachers set pw_hash = public.cv_pw_make(p_password), must_change = (t.id <> me.id),
      failed = 0, locked_until = null where id = t.id;
    delete from public.cv_tokens where teacher_id = t.id and (t.id <> me.id or token_hash <> public.cv_hash(p_token));
  end if;
  if p_active is not null and p_active <> t.active then
    if t.id = me.id then raise exception 'cannot_disable_self'; end if;
    update public.cv_teachers set active = p_active, failed = 0, locked_until = null where id = t.id;
    if not p_active then delete from public.cv_tokens where teacher_id = t.id; end if;
  end if;
  return jsonb_build_object('id', t.id);
end $$;

-- 6. 課堂清單與管理：老師只看自己的；管理者看全部 ---------------------------------
create or replace function public.cv_t_sessions(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers;
begin
  t := public.cv_teacher(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object(
      'code', s.code, 'title', s.title, 'created_at', s.created_at, 'ended_at', s.ended_at, 'archived', s.archived,
      'is_open', s.is_open, 'round', s.current_round,
      'mine', s.owner_id is not distinct from t.id, 'owner', o.name,
      'questions', (select count(*) from public.cv_questions q where q.session_id = s.id),
      'members', (select count(*) from public.cv_members m where m.session_id = s.id),
      'answers', (select count(*) from public.cv_votes v where v.session_id = s.id),
      'last_at', greatest(s.created_at, (select max(v.updated_at) from public.cv_votes v where v.session_id = s.id),
                          (select max(m.updated_at) from public.cv_members m where m.session_id = s.id))
    ) order by s.created_at desc)
    from public.cv_sessions s left join public.cv_teachers o on o.id = s.owner_id
    where t.role = 'admin' or s.owner_id = t.id), '[]'::jsonb);
end $$;

create or replace function public.cv_t_create_session(p_token text, p_title text, p_questions jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers; v_code text; v_id uuid; clean jsonb;
begin
  t := public.cv_teacher(p_token);
  clean := public.cv_clean_questions(p_questions);
  v_code := public.cv_new_code();
  insert into public.cv_sessions (code, title, admin_hash, current_round, is_open, owner_id)
  values (v_code, left(coalesce(nullif(trim(p_title),''), '課堂互動'), 80),
          public.cv_hash(encode(extensions.gen_random_bytes(18), 'hex')), 1, true, t.id)
  returning id into v_id;
  perform public.cv_write_questions(v_id, clean);
  return jsonb_build_object('code', v_code);
end $$;

create or replace function public.cv_t_delete_session(p_token text, p_code text, p_confirm text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers; s public.cv_sessions;
begin
  t := public.cv_teacher(p_token);
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null or not (t.role = 'admin' or s.owner_id = t.id) then raise exception 'no_session'; end if;
  if not s.archived then raise exception 'not_archived'; end if;
  if upper(trim(coalesce(p_confirm,''))) <> s.code then raise exception 'confirm_mismatch'; end if;
  delete from public.cv_sessions where id = s.id;
  return jsonb_build_object('ok', true);
end $$;

-- 7. 題組範本：自己的＋別人分享的 --------------------------------------------------
create or replace function public.cv_t_templates(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers;
begin
  t := public.cv_teacher(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object('id', x.id, 'name', x.name, 'title', x.title, 'questions', x.questions,
            'created_at', x.created_at, 'updated_at', x.updated_at,
            'mine', x.owner_id = t.id, 'shared', x.shared, 'owner', o.name)
            order by (x.owner_id = t.id) desc, x.updated_at desc)
          from public.cv_templates x left join public.cv_teachers o on o.id = x.owner_id
          where x.owner_id = t.id or (x.shared and o.active)), '[]'::jsonb);
end $$;

create or replace function public.cv_t_template_save(p_token text, p_id uuid, p_name text, p_title text, p_questions jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers; clean jsonb; v_id uuid; v_name text := left(trim(coalesce(p_name,'')), 80);
begin
  t := public.cv_teacher(p_token);
  if v_name = '' then raise exception 'name_required'; end if;
  clean := public.cv_clean_questions(p_questions);
  if p_id is not null then
    update public.cv_templates set name = v_name, title = left(nullif(trim(coalesce(p_title,'')), ''), 80), questions = clean, updated_at = now()
    where id = p_id and owner_id = t.id returning id into v_id;
    if v_id is null then raise exception 'not_owner'; end if;
  else
    if (select count(*) from public.cv_templates where owner_id = t.id) >= 200 then raise exception 'too_many_templates'; end if;
    insert into public.cv_templates (name, title, questions, owner_id) values (v_name, left(nullif(trim(coalesce(p_title,'')), ''), 80), clean, t.id)
    returning id into v_id;
  end if;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function public.cv_t_template_delete(p_token text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers;
begin
  t := public.cv_teacher(p_token);
  delete from public.cv_templates where id = p_id and owner_id = t.id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.cv_t_template_share(p_token text, p_id uuid, p_shared boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers; v_id uuid;
begin
  t := public.cv_teacher(p_token);
  update public.cv_templates set shared = coalesce(p_shared, false) where id = p_id and owner_id = t.id returning id into v_id;
  if v_id is null then raise exception 'not_owner'; end if;
  return jsonb_build_object('ok', true);
end $$;

-- 8. 學生名單：只看得到自己的 ------------------------------------------------------
create or replace function public.cv_t_rosters(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers;
begin
  t := public.cv_teacher(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'data', r.data,
            'created_at', r.created_at, 'updated_at', r.updated_at) order by r.updated_at desc)
          from public.cv_rosters r where r.owner_id = t.id), '[]'::jsonb);
end $$;

create or replace function public.cv_t_roster_save(p_token text, p_id uuid, p_name text, p_data jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers; clean jsonb; v_id uuid; v_name text := left(trim(coalesce(p_name,'')), 80);
begin
  t := public.cv_teacher(p_token);
  if v_name = '' then raise exception 'name_required'; end if;
  clean := public.cv_clean_roster(p_data);
  if p_id is not null then
    update public.cv_rosters set name = v_name, data = clean, updated_at = now() where id = p_id and owner_id = t.id returning id into v_id;
    if v_id is null then raise exception 'not_owner'; end if;
  else
    if (select count(*) from public.cv_rosters where owner_id = t.id) >= 200 then raise exception 'too_many_rosters'; end if;
    insert into public.cv_rosters (name, data, owner_id) values (v_name, clean, t.id) returning id into v_id;
  end if;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function public.cv_t_roster_delete(p_token text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare t public.cv_teachers;
begin
  t := public.cv_teacher(p_token);
  delete from public.cv_rosters where id = p_id and owner_id = t.id;
  return jsonb_build_object('ok', true);
end $$;

-- 9. 權限 -----------------------------------------------------------------
revoke execute on function
  public.cv_login2(text,text,text), public.cv_login(text,text), public.cv_t_me(text), public.cv_logout(text,boolean),
  public.cv_change_password(text,text,text), public.cv_change_master(text,text,text),
  public.cv_t_teachers(text), public.cv_t_teacher_save(text,uuid,text,text,text,boolean),
  public.cv_t_sessions(text), public.cv_t_create_session(text,text,jsonb), public.cv_t_delete_session(text,text,text),
  public.cv_t_templates(text), public.cv_t_template_save(text,uuid,text,text,jsonb), public.cv_t_template_delete(text,uuid),
  public.cv_t_template_share(text,uuid,boolean),
  public.cv_t_rosters(text), public.cv_t_roster_save(text,uuid,text,jsonb), public.cv_t_roster_delete(text,uuid)
  from public;
grant execute on function
  public.cv_login2(text,text,text), public.cv_login(text,text), public.cv_t_me(text), public.cv_logout(text,boolean),
  public.cv_change_password(text,text,text), public.cv_change_master(text,text,text),
  public.cv_t_teachers(text), public.cv_t_teacher_save(text,uuid,text,text,text,boolean),
  public.cv_t_sessions(text), public.cv_t_create_session(text,text,jsonb), public.cv_t_delete_session(text,text,text),
  public.cv_t_templates(text), public.cv_t_template_save(text,uuid,text,text,jsonb), public.cv_t_template_delete(text,uuid),
  public.cv_t_template_share(text,uuid,boolean),
  public.cv_t_rosters(text), public.cv_t_roster_save(text,uuid,text,jsonb), public.cv_t_roster_delete(text,uuid)
  to anon, authenticated;


-- 第一位管理者（全新安裝用）：只能在 Supabase 的 SQL 編輯器執行，已經有管理者時會拒絕。
--   select public.cv_setup_admin('你的帳號或Email', '你的名字', '至少8個字的密碼');
create or replace function public.cv_setup_admin(p_login text, p_name text, p_password text)
returns text language plpgsql security definer set search_path = '' as $$
declare v_id uuid;
begin
  if exists (select 1 from public.cv_teachers where role = 'admin') then
    raise exception '已經有管理者帳號了。要新增老師請登入老師頁的「帳號管理」。';
  end if;
  if length(trim(coalesce(p_login, ''))) < 3 then raise exception '帳號至少 3 個字'; end if;
  if length(coalesce(p_password, '')) < 8 then raise exception '密碼至少 8 個字'; end if;
  insert into public.cv_teachers (login, name, pw_hash, role)
  values (lower(trim(p_login)), coalesce(nullif(trim(p_name), ''), '管理者'), public.cv_pw_make(p_password), 'admin')
  returning id into v_id;
  update public.cv_sessions set owner_id = v_id where owner_id is null;
  update public.cv_templates set owner_id = v_id where owner_id is null;
  update public.cv_rosters set owner_id = v_id where owner_id is null;
  return '完成：管理者帳號「' || lower(trim(p_login)) || '」已建立，可以到老師頁登入了。';
end $$;
revoke execute on function public.cv_setup_admin(text, text, text) from public, anon, authenticated;
