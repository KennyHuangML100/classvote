-- 課堂互動 v4：老師登入、課堂清單、結束／封存／刪除、題組範本、投影畫面設定
-- 需先跑過 001、002、003。可重複執行，不會動到既有課堂的資料。
--
-- 新的登入方式：老師用主密碼登入，換到一把「老師通行證」（只存雜湊，90 天到期），
-- 存在老師自己的瀏覽器。所有 cv_admin_* 函式的 p_key 參數，填「這堂課的管理鑰匙」或「老師通行證」都可以，
-- 所以舊網址 #c=…&k=… 仍然能用。

-- 1. 欄位與新表 -------------------------------------------------------------
alter table public.cv_sessions add column if not exists ended_at timestamptz;
alter table public.cv_sessions add column if not exists archived boolean not null default false;
alter table public.cv_sessions add column if not exists display jsonb not null default '{}'::jsonb;

create table if not exists public.cv_tokens (
  token_hash text primary key,
  label text,
  created_at timestamptz not null default now(),
  last_used_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '90 days'
);

create table if not exists public.cv_templates (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  title text,
  questions jsonb not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.cv_tokens enable row level security;
alter table public.cv_templates enable row level security;
revoke all on public.cv_tokens, public.cv_templates from anon, authenticated;

-- 2. 內部工具 ---------------------------------------------------------------
create or replace function public.cv_token_ok(p_token text)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  if p_token is null or length(p_token) < 20 then return false; end if;
  update public.cv_tokens set last_used_at = now()
  where token_hash = public.cv_hash(p_token) and expires_at > now()
    and last_used_at < now() - interval '5 minutes';
  return exists (select 1 from public.cv_tokens where token_hash = public.cv_hash(p_token) and expires_at > now());
end $$;
revoke execute on function public.cv_token_ok(text) from public, anon, authenticated;

create or replace function public.cv_require_teacher(p_token text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not public.cv_token_ok(p_token) then raise exception 'unauthorized' using errcode = '28000'; end if;
end $$;
revoke execute on function public.cv_require_teacher(text) from public, anon, authenticated;

-- 管理鑰匙或老師通行證都可以操作課堂
create or replace function public.cv_admin_session(p_code text, p_key text)
returns public.cv_sessions language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null or not (s.admin_hash = public.cv_hash(p_key) or public.cv_token_ok(p_key)) then
    raise exception 'unauthorized' using errcode = '28000';
  end if;
  return s;
end $$;
revoke execute on function public.cv_admin_session(text, text) from public, anon, authenticated;

create or replace function public.cv_new_code()
returns text language plpgsql security definer set search_path = '' as $$
declare v_code text; i int; alphabet text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
begin
  loop
    v_code := '';
    for i in 1..6 loop
      v_code := v_code || substr(alphabet, 1 + (get_byte(extensions.gen_random_bytes(1), 0) % length(alphabet)), 1);
    end loop;
    exit when not exists (select 1 from public.cv_sessions where code = v_code);
  end loop;
  return v_code;
end $$;
revoke execute on function public.cv_new_code() from public, anon, authenticated;

-- 3. 登入、登出、改密碼 -------------------------------------------------------
create or replace function public.cv_login(p_master text, p_label text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_token text;
begin
  if not exists (select 1 from public.cv_config where id = 1 and master_hash = public.cv_hash(p_master)) then
    perform pg_sleep(1);
    raise exception 'unauthorized' using errcode = '28000';
  end if;
  delete from public.cv_tokens where expires_at < now();
  v_token := 'cvt_' || translate(encode(extensions.gen_random_bytes(24), 'base64'), '+/=', '-_');
  insert into public.cv_tokens (token_hash, label) values (public.cv_hash(v_token), left(coalesce(p_label, ''), 80));
  return jsonb_build_object('token', v_token);
end $$;

create or replace function public.cv_logout(p_token text, p_all boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if coalesce(p_all, false) then
    perform public.cv_require_teacher(p_token);
    delete from public.cv_tokens where true;
  else
    delete from public.cv_tokens where token_hash = public.cv_hash(p_token);
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- 改主密碼：要舊密碼；改完後其他裝置一律登出，只保留這一台
create or replace function public.cv_change_master(p_token text, p_old text, p_new text)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  perform public.cv_require_teacher(p_token);
  if not exists (select 1 from public.cv_config where id = 1 and master_hash = public.cv_hash(p_old)) then
    perform pg_sleep(1);
    raise exception 'wrong_password';
  end if;
  if length(coalesce(p_new, '')) < 8 then raise exception 'password_too_short'; end if;
  update public.cv_config set master_hash = public.cv_hash(p_new) where id = 1;
  delete from public.cv_tokens where token_hash <> public.cv_hash(p_token);
  return jsonb_build_object('ok', true);
end $$;

-- 4. 課堂清單與管理 -----------------------------------------------------------
create or replace function public.cv_t_sessions(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  perform public.cv_require_teacher(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object(
      'code', s.code, 'title', s.title, 'created_at', s.created_at, 'ended_at', s.ended_at, 'archived', s.archived,
      'is_open', s.is_open, 'round', s.current_round,
      'questions', (select count(*) from public.cv_questions q where q.session_id = s.id),
      'members', (select count(*) from public.cv_members m where m.session_id = s.id),
      'answers', (select count(*) from public.cv_votes v where v.session_id = s.id),
      'last_at', greatest(s.created_at, (select max(v.updated_at) from public.cv_votes v where v.session_id = s.id),
                          (select max(m.updated_at) from public.cv_members m where m.session_id = s.id))
    ) order by s.created_at desc) from public.cv_sessions s), '[]'::jsonb);
end $$;

create or replace function public.cv_t_create_session(p_token text, p_title text, p_questions jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_code text; v_id uuid; clean jsonb;
begin
  perform public.cv_require_teacher(p_token);
  clean := public.cv_clean_questions(p_questions);
  v_code := public.cv_new_code();
  insert into public.cv_sessions (code, title, admin_hash, current_round, is_open)
  values (v_code, left(coalesce(nullif(trim(p_title),''), '課堂互動'), 80),
          public.cv_hash(encode(extensions.gen_random_bytes(18), 'hex')), 1, true)
  returning id into v_id;
  perform public.cv_write_questions(v_id, clean);
  return jsonb_build_object('code', v_code);
end $$;

-- 結束課堂：學生不能再加入或作答；p_ended = false 可重新開啟
create or replace function public.cv_admin_end(p_code text, p_key text, p_ended boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  if coalesce(p_ended, true) then
    update public.cv_sessions set ended_at = coalesce(ended_at, now()), is_open = false where id = s.id;
  else
    update public.cv_sessions set ended_at = null, archived = false where id = s.id;
  end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.cv_admin_archive(p_code text, p_key text, p_archived boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  update public.cv_sessions set archived = coalesce(p_archived, true),
    ended_at = case when coalesce(p_archived, true) then coalesce(ended_at, now()) else ended_at end,
    is_open = case when coalesce(p_archived, true) then false else is_open end
  where id = s.id;
  return jsonb_build_object('ok', true);
end $$;

-- 刪除課堂（連同所有作答與抽點）：只能刪已封存的課堂，且要再輸入一次課堂代碼
create or replace function public.cv_t_delete_session(p_token text, p_code text, p_confirm text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  perform public.cv_require_teacher(p_token);
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then raise exception 'no_session'; end if;
  if not s.archived then raise exception 'not_archived'; end if;
  if upper(trim(coalesce(p_confirm,''))) <> s.code then raise exception 'confirm_mismatch'; end if;
  delete from public.cv_sessions where id = s.id;
  return jsonb_build_object('ok', true);
end $$;

-- 投影畫面設定（遮姓名、理由牆、大 QR code），存在課堂上，讓另一台裝置的投影畫面跟著變
create or replace function public.cv_admin_display(p_code text, p_key text, p_display jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; d jsonb := '{}'::jsonb;
begin
  s := public.cv_admin_session(p_code, p_key);
  if jsonb_typeof(p_display) <> 'object' then raise exception 'bad_display'; end if;
  select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) into d
  from jsonb_each(p_display) where key in ('hide_names','show_reasons','big_qr','show_results') and jsonb_typeof(value) = 'boolean';
  update public.cv_sessions set display = display || d where id = s.id;
  return jsonb_build_object('ok', true);
end $$;

-- 結束的課堂不能重新開放作答
create or replace function public.cv_admin_set(p_code text, p_key text, p_is_open boolean, p_round int)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  if p_round is not null and not exists (select 1 from public.cv_questions where session_id = s.id and seq = p_round) then
    raise exception 'no_question';
  end if;
  update public.cv_sessions set
    is_open = case when ended_at is not null then false else coalesce(p_is_open, is_open) end,
    current_round = coalesce(p_round, current_round)
  where id = s.id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.cv_admin_state(p_code text, p_key text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  return jsonb_build_object(
    'title', s.title, 'code', s.code, 'round', s.current_round, 'is_open', s.is_open,
    'created_at', s.created_at, 'ended_at', s.ended_at, 'archived', s.archived, 'display', s.display,
    'questions', coalesce((select jsonb_agg(public.cv_question_json(s.id, q.seq, true) order by q.seq) from public.cv_questions q where q.session_id = s.id), '[]'::jsonb),
    'members', coalesce((select jsonb_agg(jsonb_build_object('device', m.device_id, 'name', m.name, 'joined_at', m.joined_at) order by m.joined_at)
              from public.cv_members m where m.session_id = s.id), '[]'::jsonb),
    'votes', coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'round', v.round, 'device', v.device_id, 'name', v.name,
              'choice', v.choice, 'answers', v.answers, 'num', v.num, 'reason', v.reason, 'at', v.updated_at) order by v.created_at)
              from public.cv_votes v where v.session_id = s.id), '[]'::jsonb),
    'picks', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'round', p.round, 'vote_id', p.vote_id, 'role', p.role, 'slot', p.slot,
              'done', p.done, 'name', v.name, 'choice', v.choice, 'answers', v.answers, 'num', v.num, 'reason', v.reason, 'at', p.created_at) order by p.created_at)
              from public.cv_picks p join public.cv_votes v on v.id = p.vote_id where p.session_id = s.id), '[]'::jsonb)
  );
end $$;

-- 5. 題組範本 -----------------------------------------------------------------
create or replace function public.cv_t_templates(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  perform public.cv_require_teacher(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'name', t.name, 'title', t.title, 'questions', t.questions,
            'created_at', t.created_at, 'updated_at', t.updated_at) order by t.updated_at desc) from public.cv_templates t), '[]'::jsonb);
end $$;

create or replace function public.cv_t_template_save(p_token text, p_id uuid, p_name text, p_title text, p_questions jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare clean jsonb; v_id uuid; v_name text := left(trim(coalesce(p_name,'')), 80);
begin
  perform public.cv_require_teacher(p_token);
  if v_name = '' then raise exception 'name_required'; end if;
  clean := public.cv_clean_questions(p_questions);
  if p_id is not null and exists (select 1 from public.cv_templates where id = p_id) then
    update public.cv_templates set name = v_name, title = left(nullif(trim(coalesce(p_title,'')), ''), 80), questions = clean, updated_at = now()
    where id = p_id returning id into v_id;
  else
    if (select count(*) from public.cv_templates) >= 200 then raise exception 'too_many_templates'; end if;
    insert into public.cv_templates (name, title, questions) values (v_name, left(nullif(trim(coalesce(p_title,'')), ''), 80), clean)
    returning id into v_id;
  end if;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function public.cv_t_template_delete(p_token text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  perform public.cv_require_teacher(p_token);
  delete from public.cv_templates where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

-- 6. 學生端：結束的課堂不能再加入 ---------------------------------------------
create or replace function public.cv_join(p_code text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('title', s.title, 'round', s.current_round, 'is_open', s.is_open, 'ended', s.ended_at is not null,
    'question', public.cv_question_json(s.id, s.current_round, false))
  from public.cv_sessions s where s.code = upper(trim(p_code))
$$;

create or replace function public.cv_set_name(p_code text, p_device text, p_name text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; v_name text := left(trim(coalesce(p_name,'')), 30);
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then raise exception 'no_session'; end if;
  if s.ended_at is not null then raise exception 'ended'; end if;
  if v_name = '' then raise exception 'name_required'; end if;
  if p_device is null or length(p_device) < 8 or length(p_device) > 64 then raise exception 'bad_device'; end if;
  insert into public.cv_members (session_id, device_id, name) values (s.id, p_device, v_name)
  on conflict (session_id, device_id) do update set name = excluded.name, updated_at = now();
  update public.cv_votes set name = v_name where session_id = s.id and device_id = p_device;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.cv_me(p_code text, p_device text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s public.cv_sessions; q public.cv_questions; r jsonb;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then return null; end if;
  select * into q from public.cv_questions where session_id = s.id and seq = s.current_round;
  select jsonb_build_object(
    'title', s.title, 'round', s.current_round, 'is_open', s.is_open, 'ended', s.ended_at is not null,
    'total', (select count(*) from public.cv_questions where session_id = s.id),
    'question', public.cv_question_json(s.id, s.current_round, false),
    'name', (select m.name from public.cv_members m where m.session_id = s.id and m.device_id = p_device),
    'vote', (select jsonb_build_object('choice', v.choice, 'answers', v.answers, 'num', v.num, 'reason', v.reason)
             from public.cv_votes v where v.session_id = s.id and v.round = s.current_round and v.device_id = p_device),
    'prev', (select v.choice from public.cv_votes v
             where v.session_id = s.id and v.round = q.compare_to and v.device_id = p_device),
    'picks', coalesce((select jsonb_agg(jsonb_build_object('role', p.role, 'choice', v.choice, 'slot', p.slot, 'done', p.done) order by p.created_at)
             from public.cv_picks p join public.cv_votes v on v.id = p.vote_id
             where p.session_id = s.id and p.round = s.current_round and v.device_id = p_device), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- 7. 權限 -----------------------------------------------------------------
revoke execute on function
  public.cv_login(text,text), public.cv_logout(text,boolean), public.cv_change_master(text,text,text),
  public.cv_t_sessions(text), public.cv_t_create_session(text,text,jsonb), public.cv_t_delete_session(text,text,text),
  public.cv_admin_end(text,text,boolean), public.cv_admin_archive(text,text,boolean), public.cv_admin_display(text,text,jsonb),
  public.cv_admin_set(text,text,boolean,int), public.cv_admin_state(text,text),
  public.cv_t_templates(text), public.cv_t_template_save(text,uuid,text,text,jsonb), public.cv_t_template_delete(text,uuid),
  public.cv_join(text), public.cv_set_name(text,text,text), public.cv_me(text,text)
  from public;
grant execute on function
  public.cv_login(text,text), public.cv_logout(text,boolean), public.cv_change_master(text,text,text),
  public.cv_t_sessions(text), public.cv_t_create_session(text,text,jsonb), public.cv_t_delete_session(text,text,text),
  public.cv_admin_end(text,text,boolean), public.cv_admin_archive(text,text,boolean), public.cv_admin_display(text,text,jsonb),
  public.cv_admin_set(text,text,boolean,int), public.cv_admin_state(text,text),
  public.cv_t_templates(text), public.cv_t_template_save(text,uuid,text,text,jsonb), public.cv_t_template_delete(text,uuid),
  public.cv_join(text), public.cv_set_name(text,text,text), public.cv_me(text,text)
  to anon, authenticated;
