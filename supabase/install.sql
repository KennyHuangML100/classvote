-- ClassVote 課堂互動｜一次安裝檔（v11.1）— 由 scripts/build_install.sh 產生，請不要手改
-- 用法：在 Supabase 後台 SQL Editor 新增查詢，整份貼上按 Run。只在「全新的」專案執行一次。
-- 已經裝過舊版的人不要跑這份，請只跑 supabase/migrations/ 裡比你現有版本新的檔案。
-- 跑完後再執行（換成你自己的帳號、名字、密碼）：
--   select public.cv_setup_admin('teacher@example.com', '王老師', '至少8個字的密碼');

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;


-- ===== 001_classvote_init.sql =====
-- 課堂即時投票與抽點（classvote）
-- 資料表一律以 cv_ 開頭，可以和其他應用共用同一個 Supabase 專案
-- 安全模型：四張表全部開 RLS、撤掉 anon/authenticated 權限，所有讀寫只能透過下列 security definer 函式。
--   學生：cv_join / cv_vote / cv_me（只看得到自己的票與是否被抽中）
--   老師：cv_create_session 需要主密碼；其餘 cv_admin_* 需要該場次的管理金鑰（資料庫只存 SHA-256 雜湊）

create table public.cv_config (
  id int primary key default 1 check (id = 1),
  master_hash text not null
);

create table public.cv_sessions (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  title text not null,
  options jsonb not null,
  roles jsonb not null,
  current_round int not null default 1 check (current_round between 1 and 5),
  is_open boolean not null default true,
  admin_hash text not null,
  created_at timestamptz not null default now()
);

create table public.cv_votes (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.cv_sessions(id) on delete cascade,
  round int not null,
  device_id text not null,
  name text not null,
  choice text not null,
  reason text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (session_id, round, device_id)
);
create index cv_votes_session_round_idx on public.cv_votes (session_id, round);

create table public.cv_picks (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.cv_sessions(id) on delete cascade,
  round int not null,
  vote_id uuid not null references public.cv_votes(id) on delete cascade,
  role text not null,
  done boolean not null default false,
  created_at timestamptz not null default now()
);
create index cv_picks_session_idx on public.cv_picks (session_id);
create index cv_picks_vote_idx on public.cv_picks (vote_id);

alter table public.cv_config enable row level security;
alter table public.cv_sessions enable row level security;
alter table public.cv_votes enable row level security;
alter table public.cv_picks enable row level security;
revoke all on public.cv_config, public.cv_sessions, public.cv_votes, public.cv_picks from anon, authenticated;

-- 內部工具 ---------------------------------------------------------------
create or replace function public.cv_hash(p text) returns text
language sql immutable set search_path = '' as
$$ select encode(extensions.digest(coalesce(p,''), 'sha256'), 'hex') $$;
revoke execute on function public.cv_hash(text) from public, anon, authenticated;

create or replace function public.cv_admin_session(p_code text, p_key text)
returns public.cv_sessions language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null or s.admin_hash <> public.cv_hash(p_key) then
    raise exception 'unauthorized' using errcode = '28000';
  end if;
  return s;
end $$;
revoke execute on function public.cv_admin_session(text, text) from public, anon, authenticated;

-- 學生端 -----------------------------------------------------------------
create or replace function public.cv_join(p_code text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('title', title, 'options', options, 'round', current_round, 'is_open', is_open)
  from public.cv_sessions where code = upper(trim(p_code))
$$;

-- 投票或改票（同一裝置同一輪只算一票，投票開放期間可改）
create or replace function public.cv_vote(p_code text, p_device text, p_name text, p_choice text, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.cv_sessions;
  v_name text := left(trim(coalesce(p_name,'')), 30);
  v_reason text := nullif(left(trim(coalesce(p_reason,'')), 200), '');
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then raise exception 'no_session'; end if;
  if not s.is_open then raise exception 'closed'; end if;
  if v_name = '' then raise exception 'name_required'; end if;
  if p_device is null or length(p_device) < 8 or length(p_device) > 64 then raise exception 'bad_device'; end if;
  if not exists (select 1 from jsonb_array_elements(s.options) o where o->>'key' = p_choice) then
    raise exception 'bad_choice';
  end if;
  insert into public.cv_votes (session_id, round, device_id, name, choice, reason)
  values (s.id, s.current_round, p_device, v_name, p_choice, v_reason)
  on conflict (session_id, round, device_id)
  do update set name = excluded.name, choice = excluded.choice, reason = excluded.reason, updated_at = now();
  return jsonb_build_object('ok', true, 'round', s.current_round);
end $$;

-- 學生看自己的狀態：本輪的票、上一輪選了什麼、是否被抽中
create or replace function public.cv_me(p_code text, p_device text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s public.cv_sessions; r jsonb;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then return null; end if;
  select jsonb_build_object(
    'title', s.title, 'options', s.options, 'round', s.current_round, 'is_open', s.is_open,
    'vote', (select jsonb_build_object('name', v.name, 'choice', v.choice, 'reason', v.reason)
             from public.cv_votes v
             where v.session_id = s.id and v.round = s.current_round and v.device_id = p_device),
    'prev', (select v.choice from public.cv_votes v
             where v.session_id = s.id and v.round < s.current_round and v.device_id = p_device
             order by v.round desc limit 1),
    'last_name', (select v.name from public.cv_votes v
             where v.session_id = s.id and v.device_id = p_device order by v.updated_at desc limit 1),
    'picks', coalesce((select jsonb_agg(jsonb_build_object('role', p.role, 'choice', v.choice, 'done', p.done) order by p.created_at)
             from public.cv_picks p join public.cv_votes v on v.id = p.vote_id
             where p.session_id = s.id and p.round = s.current_round and v.device_id = p_device), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- 老師端 -----------------------------------------------------------------
-- 開新場次（需主密碼），回傳場次代碼與該場次管理金鑰
create or replace function public.cv_create_session(p_master text, p_title text, p_options jsonb, p_roles jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_code text; v_key text; i int; alphabet text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
begin
  if not exists (select 1 from public.cv_config where id = 1 and master_hash = public.cv_hash(p_master)) then
    perform pg_sleep(1);
    raise exception 'unauthorized' using errcode = '28000';
  end if;
  if jsonb_typeof(p_options) <> 'array' or jsonb_array_length(p_options) not between 2 and 8 then raise exception 'bad_options'; end if;
  if jsonb_typeof(p_roles) <> 'array' or jsonb_array_length(p_roles) not between 1 and 6 then raise exception 'bad_roles'; end if;
  loop
    v_code := '';
    for i in 1..6 loop
      v_code := v_code || substr(alphabet, 1 + (get_byte(extensions.gen_random_bytes(1), 0) % length(alphabet)), 1);
    end loop;
    exit when not exists (select 1 from public.cv_sessions where code = v_code);
  end loop;
  v_key := translate(encode(extensions.gen_random_bytes(18), 'base64'), '+/', '-_');
  insert into public.cv_sessions (code, title, options, roles, admin_hash)
  values (v_code, left(coalesce(nullif(trim(p_title),''), '課堂投票'), 80), p_options, p_roles, public.cv_hash(v_key));
  return jsonb_build_object('code', v_code, 'key', v_key);
end $$;

create or replace function public.cv_admin_state(p_code text, p_key text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  return jsonb_build_object(
    'title', s.title, 'code', s.code, 'options', s.options, 'roles', s.roles,
    'round', s.current_round, 'is_open', s.is_open,
    'votes', coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'round', v.round, 'device', v.device_id, 'name', v.name,
              'choice', v.choice, 'reason', v.reason, 'at', v.updated_at) order by v.created_at)
              from public.cv_votes v where v.session_id = s.id), '[]'::jsonb),
    'picks', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'round', p.round, 'vote_id', p.vote_id, 'role', p.role,
              'done', p.done, 'name', v.name, 'choice', v.choice, 'reason', v.reason) order by p.created_at)
              from public.cv_picks p join public.cv_votes v on v.id = p.vote_id where p.session_id = s.id), '[]'::jsonb)
  );
end $$;

-- 開放／截止投票、切換輪次
create or replace function public.cv_admin_set(p_code text, p_key text, p_is_open boolean, p_round int)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  update public.cv_sessions set
    is_open = coalesce(p_is_open, is_open),
    current_round = coalesce(p_round, current_round)
  where id = s.id;
  return jsonb_build_object('ok', true);
end $$;

-- 隨機抽點：指定角色，可限定某個選項；同一輪已被抽過的人不會再被抽中
create or replace function public.cv_admin_pick(p_code text, p_key text, p_role text, p_choice text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; v public.cv_votes; pid uuid;
begin
  s := public.cv_admin_session(p_code, p_key);
  select * into v from public.cv_votes x
  where x.session_id = s.id and x.round = s.current_round
    and (p_choice is null or x.choice = p_choice)
    and not exists (select 1 from public.cv_picks p join public.cv_votes y on y.id = p.vote_id
                    where p.session_id = s.id and p.round = s.current_round and y.device_id = x.device_id)
  order by random() limit 1;
  if v.id is null then return jsonb_build_object('ok', false, 'reason', 'nobody_left'); end if;
  insert into public.cv_picks (session_id, round, vote_id, role)
  values (s.id, s.current_round, v.id, left(p_role, 60)) returning id into pid;
  return jsonb_build_object('ok', true, 'id', pid);
end $$;

create or replace function public.cv_admin_pick_update(p_code text, p_key text, p_pick uuid, p_action text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  if p_action = 'delete' then delete from public.cv_picks where id = p_pick and session_id = s.id;
  elsif p_action = 'done' then update public.cv_picks set done = true where id = p_pick and session_id = s.id;
  elsif p_action = 'undone' then update public.cv_picks set done = false where id = p_pick and session_id = s.id;
  else raise exception 'bad_action'; end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.cv_admin_delete_vote(p_code text, p_key text, p_vote uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  delete from public.cv_votes where id = p_vote and session_id = s.id;
  return jsonb_build_object('ok', true);
end $$;

revoke execute on function
  public.cv_join(text), public.cv_vote(text,text,text,text,text), public.cv_me(text,text),
  public.cv_create_session(text,text,jsonb,jsonb), public.cv_admin_state(text,text),
  public.cv_admin_set(text,text,boolean,int), public.cv_admin_pick(text,text,text,text),
  public.cv_admin_pick_update(text,text,uuid,text), public.cv_admin_delete_vote(text,text,uuid)
  from public;
grant execute on function
  public.cv_join(text), public.cv_vote(text,text,text,text,text), public.cv_me(text,text),
  public.cv_create_session(text,text,jsonb,jsonb), public.cv_admin_state(text,text),
  public.cv_admin_set(text,text,boolean,int), public.cv_admin_pick(text,text,text,text),
  public.cv_admin_pick_update(text,text,uuid,text), public.cv_admin_delete_vote(text,text,uuid)
  to anon, authenticated;


-- ===== 002_question_deck.sql =====
-- 課堂互動 v2：一堂課＝一個場次，場次內有多個題目（題組），單一 QR code 用到底
-- 題目種類：vote（學生投票，選項＝抽點池）、camps（老師把全班隨機平均分到各陣營，陣營＝抽點池）
-- 沿用 cv_votes / cv_picks 的 round 欄位當作「題號 seq」。

-- 1. 新表 ---------------------------------------------------------------
create table if not exists public.cv_questions (
  session_id uuid not null references public.cv_sessions(id) on delete cascade,
  seq int not null check (seq between 1 and 60),
  kind text not null default 'vote' check (kind in ('vote','camps')),
  title text not null,
  prompt text,
  options jsonb not null,
  roles jsonb not null,
  compare_to int,
  primary key (session_id, seq)
);

create table if not exists public.cv_members (
  session_id uuid not null references public.cv_sessions(id) on delete cascade,
  device_id text not null,
  name text not null,
  joined_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (session_id, device_id)
);

alter table public.cv_questions enable row level security;
alter table public.cv_members enable row level security;
revoke all on public.cv_questions, public.cv_members from anon, authenticated;

alter table public.cv_sessions alter column options drop not null;
alter table public.cv_sessions alter column roles drop not null;
alter table public.cv_sessions drop constraint if exists cv_sessions_current_round_check;
alter table public.cv_sessions add constraint cv_sessions_current_round_check check (current_round between 1 and 60);

-- 2. 舊場次轉成題組（每一輪變成一題，第 2 輪以後與第 1 題對照）--------------------------
insert into public.cv_questions (session_id, seq, kind, title, options, roles, compare_to)
select s.id, g.r, 'vote', case when g.r = 1 then s.title else s.title || '（第 ' || g.r || ' 輪）' end,
       s.options, s.roles, case when g.r = 1 then null else 1 end
from public.cv_sessions s
cross join lateral generate_series(1, greatest(s.current_round, coalesce((select max(round) from public.cv_votes v where v.session_id = s.id), 1))) g(r)
where s.options is not null
on conflict do nothing;

insert into public.cv_members (session_id, device_id, name)
select distinct on (session_id, device_id) session_id, device_id, name
from public.cv_votes order by session_id, device_id, updated_at desc
on conflict do nothing;

-- 3. 內部工具 -------------------------------------------------------------
create or replace function public.cv_clean_questions(p jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare q jsonb; o jsonb; out jsonb := '[]'::jsonb; i int := 0; keys text[]; k text;
begin
  if jsonb_typeof(p) <> 'array' or jsonb_array_length(p) not between 1 and 60 then raise exception 'bad_questions'; end if;
  for q in select * from jsonb_array_elements(p) loop
    i := i + 1;
    if coalesce(q->>'kind','vote') not in ('vote','camps') then raise exception 'bad_kind_%', i; end if;
    if coalesce(trim(q->>'title'),'') = '' then raise exception 'title_required_%', i; end if;
    if jsonb_typeof(q->'options') <> 'array' or jsonb_array_length(q->'options') not between 2 and 8 then raise exception 'bad_options_%', i; end if;
    if jsonb_typeof(q->'roles') <> 'array' or jsonb_array_length(q->'roles') not between 1 and 6 then raise exception 'bad_roles_%', i; end if;
    keys := '{}';
    for o in select * from jsonb_array_elements(q->'options') loop
      k := upper(trim(coalesce(o->>'key','')));
      if k = '' or length(k) > 3 or k = any(keys) then raise exception 'bad_option_key_%', i; end if;
      keys := keys || k;
    end loop;
    out := out || jsonb_build_object(
      'seq', i,
      'kind', coalesce(q->>'kind','vote'),
      'title', left(trim(q->>'title'), 120),
      'prompt', nullif(left(trim(coalesce(q->>'prompt','')), 300), ''),
      'options', (select jsonb_agg(jsonb_build_object('key', upper(trim(x->>'key')), 'label', left(coalesce(nullif(trim(x->>'label'),''), upper(trim(x->>'key'))), 60), 'desc', left(coalesce(x->>'desc',''), 160))) from jsonb_array_elements(q->'options') x),
      'roles', coalesce((select jsonb_agg(left(trim(r #>> '{}'), 60)) from jsonb_array_elements(q->'roles') r where trim(r #>> '{}') <> ''), '["發言人"]'::jsonb),
      'compare_to', case when (q->>'compare_to') ~ '^\d+$' and (q->>'compare_to')::int between 1 and i - 1 then (q->>'compare_to')::int end
    );
  end loop;
  return out;
end $$;
revoke execute on function public.cv_clean_questions(jsonb) from public, anon, authenticated;

create or replace function public.cv_write_questions(p_session uuid, p_clean jsonb)
returns void language plpgsql security definer set search_path = '' as $$
begin
  delete from public.cv_questions where session_id = p_session and seq > jsonb_array_length(p_clean);
  insert into public.cv_questions (session_id, seq, kind, title, prompt, options, roles, compare_to)
  select p_session, (q->>'seq')::int, q->>'kind', q->>'title', q->>'prompt', q->'options', q->'roles', (q->>'compare_to')::int
  from jsonb_array_elements(p_clean) q
  on conflict (session_id, seq) do update set kind = excluded.kind, title = excluded.title, prompt = excluded.prompt,
    options = excluded.options, roles = excluded.roles, compare_to = excluded.compare_to;
end $$;
revoke execute on function public.cv_write_questions(uuid, jsonb) from public, anon, authenticated;

create or replace function public.cv_question_json(p_session uuid, p_seq int)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('seq', seq, 'kind', kind, 'title', title, 'prompt', prompt, 'options', options, 'roles', roles, 'compare_to', compare_to)
  from public.cv_questions where session_id = p_session and seq = p_seq
$$;
revoke execute on function public.cv_question_json(uuid, int) from public, anon, authenticated;

-- 4. 學生端 ---------------------------------------------------------------
drop function if exists public.cv_join(text);
create or replace function public.cv_join(p_code text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('title', s.title, 'round', s.current_round, 'is_open', s.is_open,
    'question', public.cv_question_json(s.id, s.current_round))
  from public.cv_sessions s where s.code = upper(trim(p_code))
$$;

create or replace function public.cv_set_name(p_code text, p_device text, p_name text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; v_name text := left(trim(coalesce(p_name,'')), 30);
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then raise exception 'no_session'; end if;
  if v_name = '' then raise exception 'name_required'; end if;
  if p_device is null or length(p_device) < 8 or length(p_device) > 64 then raise exception 'bad_device'; end if;
  insert into public.cv_members (session_id, device_id, name) values (s.id, p_device, v_name)
  on conflict (session_id, device_id) do update set name = excluded.name, updated_at = now();
  update public.cv_votes set name = v_name where session_id = s.id and device_id = p_device;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.cv_vote(p_code text, p_device text, p_name text, p_choice text, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.cv_sessions; q public.cv_questions; v_name text;
  v_reason text := nullif(left(trim(coalesce(p_reason,'')), 200), '');
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then raise exception 'no_session'; end if;
  select * into q from public.cv_questions where session_id = s.id and seq = s.current_round;
  if q.seq is null or q.kind <> 'vote' then raise exception 'not_a_vote'; end if;
  if not s.is_open then raise exception 'closed'; end if;
  if p_device is null or length(p_device) < 8 or length(p_device) > 64 then raise exception 'bad_device'; end if;
  v_name := nullif(left(trim(coalesce(p_name,'')), 30), '');
  if v_name is not null then
    insert into public.cv_members (session_id, device_id, name) values (s.id, p_device, v_name)
    on conflict (session_id, device_id) do update set name = excluded.name, updated_at = now();
  else
    select name into v_name from public.cv_members where session_id = s.id and device_id = p_device;
  end if;
  if v_name is null then raise exception 'name_required'; end if;
  if not exists (select 1 from jsonb_array_elements(q.options) o where o->>'key' = p_choice) then raise exception 'bad_choice'; end if;
  insert into public.cv_votes (session_id, round, device_id, name, choice, reason)
  values (s.id, s.current_round, p_device, v_name, p_choice, v_reason)
  on conflict (session_id, round, device_id)
  do update set name = excluded.name, choice = excluded.choice, reason = excluded.reason, updated_at = now();
  return jsonb_build_object('ok', true, 'round', s.current_round);
end $$;

create or replace function public.cv_me(p_code text, p_device text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s public.cv_sessions; q public.cv_questions; r jsonb;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then return null; end if;
  select * into q from public.cv_questions where session_id = s.id and seq = s.current_round;
  select jsonb_build_object(
    'title', s.title, 'round', s.current_round, 'is_open', s.is_open,
    'total', (select count(*) from public.cv_questions where session_id = s.id),
    'question', public.cv_question_json(s.id, s.current_round),
    'name', (select m.name from public.cv_members m where m.session_id = s.id and m.device_id = p_device),
    'vote', (select jsonb_build_object('choice', v.choice, 'reason', v.reason)
             from public.cv_votes v where v.session_id = s.id and v.round = s.current_round and v.device_id = p_device),
    'prev', (select v.choice from public.cv_votes v
             where v.session_id = s.id and v.round = q.compare_to and v.device_id = p_device),
    'picks', coalesce((select jsonb_agg(jsonb_build_object('role', p.role, 'choice', v.choice, 'done', p.done) order by p.created_at)
             from public.cv_picks p join public.cv_votes v on v.id = p.vote_id
             where p.session_id = s.id and p.round = s.current_round and v.device_id = p_device), '[]'::jsonb)
  ) into r;
  return r;
end $$;

-- 5. 老師端 ---------------------------------------------------------------
drop function if exists public.cv_create_session(text, text, jsonb, jsonb);
create or replace function public.cv_create_session(p_master text, p_title text, p_questions jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_code text; v_key text; v_id uuid; i int; clean jsonb; alphabet text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
begin
  if not exists (select 1 from public.cv_config where id = 1 and master_hash = public.cv_hash(p_master)) then
    perform pg_sleep(1);
    raise exception 'unauthorized' using errcode = '28000';
  end if;
  clean := public.cv_clean_questions(p_questions);
  loop
    v_code := '';
    for i in 1..6 loop
      v_code := v_code || substr(alphabet, 1 + (get_byte(extensions.gen_random_bytes(1), 0) % length(alphabet)), 1);
    end loop;
    exit when not exists (select 1 from public.cv_sessions where code = v_code);
  end loop;
  v_key := translate(encode(extensions.gen_random_bytes(18), 'base64'), '+/', '-_');
  insert into public.cv_sessions (code, title, admin_hash, current_round, is_open)
  values (v_code, left(coalesce(nullif(trim(p_title),''), '課堂互動'), 80), public.cv_hash(v_key), 1, true)
  returning id into v_id;
  perform public.cv_write_questions(v_id, clean);
  return jsonb_build_object('code', v_code, 'key', v_key);
end $$;

create or replace function public.cv_admin_save_questions(p_code text, p_key text, p_title text, p_questions jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; clean jsonb;
begin
  s := public.cv_admin_session(p_code, p_key);
  clean := public.cv_clean_questions(p_questions);
  perform public.cv_write_questions(s.id, clean);
  update public.cv_sessions set
    title = left(coalesce(nullif(trim(p_title),''), title), 80),
    current_round = least(current_round, jsonb_array_length(clean))
  where id = s.id;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.cv_admin_state(p_code text, p_key text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  return jsonb_build_object(
    'title', s.title, 'code', s.code, 'round', s.current_round, 'is_open', s.is_open,
    'questions', coalesce((select jsonb_agg(public.cv_question_json(s.id, q.seq) order by q.seq) from public.cv_questions q where q.session_id = s.id), '[]'::jsonb),
    'members', coalesce((select jsonb_agg(jsonb_build_object('device', m.device_id, 'name', m.name) order by m.joined_at)
              from public.cv_members m where m.session_id = s.id), '[]'::jsonb),
    'votes', coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'round', v.round, 'device', v.device_id, 'name', v.name,
              'choice', v.choice, 'reason', v.reason, 'at', v.updated_at) order by v.created_at)
              from public.cv_votes v where v.session_id = s.id), '[]'::jsonb),
    'picks', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'round', p.round, 'vote_id', p.vote_id, 'role', p.role,
              'done', p.done, 'name', v.name, 'choice', v.choice, 'reason', v.reason) order by p.created_at)
              from public.cv_picks p join public.cv_votes v on v.id = p.vote_id where p.session_id = s.id), '[]'::jsonb)
  );
end $$;

create or replace function public.cv_admin_set(p_code text, p_key text, p_is_open boolean, p_round int)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  if p_round is not null and not exists (select 1 from public.cv_questions where session_id = s.id and seq = p_round) then
    raise exception 'no_question';
  end if;
  update public.cv_sessions set
    is_open = coalesce(p_is_open, is_open),
    current_round = coalesce(p_round, current_round)
  where id = s.id;
  return jsonb_build_object('ok', true);
end $$;

-- 陣營分派：把已進場、這一題還沒有陣營的同學，依序補到人數最少的陣營；p_reset 為 true 時全部重分
create or replace function public.cv_admin_assign_camps(p_code text, p_key text, p_reset boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; q public.cv_questions; m record; k text; n int := 0;
begin
  s := public.cv_admin_session(p_code, p_key);
  select * into q from public.cv_questions where session_id = s.id and seq = s.current_round;
  if q.seq is null or q.kind <> 'camps' then raise exception 'not_camps'; end if;
  if coalesce(p_reset, false) then
    delete from public.cv_votes where session_id = s.id and round = q.seq;
  end if;
  for m in
    select mb.device_id, mb.name from public.cv_members mb
    where mb.session_id = s.id
      and not exists (select 1 from public.cv_votes v where v.session_id = s.id and v.round = q.seq and v.device_id = mb.device_id)
    order by random()
  loop
    select o->>'key' into k
    from jsonb_array_elements(q.options) with ordinality as t(o, ord)
    order by (select count(*) from public.cv_votes v where v.session_id = s.id and v.round = q.seq and v.choice = o->>'key'), random()
    limit 1;
    insert into public.cv_votes (session_id, round, device_id, name, choice) values (s.id, q.seq, m.device_id, m.name, k);
    n := n + 1;
  end loop;
  return jsonb_build_object('ok', true, 'assigned', n);
end $$;

-- 老師手動把某位同學換到另一個陣營（或改掉一張票的選項）
create or replace function public.cv_admin_move_vote(p_code text, p_key text, p_vote uuid, p_choice text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  update public.cv_votes v set choice = p_choice, updated_at = now()
  where v.id = p_vote and v.session_id = s.id
    and exists (select 1 from public.cv_questions q, jsonb_array_elements(q.options) o
                where q.session_id = s.id and q.seq = v.round and o->>'key' = p_choice);
  return jsonb_build_object('ok', true);
end $$;

-- 6. 權限 -----------------------------------------------------------------
revoke execute on function
  public.cv_join(text), public.cv_set_name(text,text,text), public.cv_vote(text,text,text,text,text), public.cv_me(text,text),
  public.cv_create_session(text,text,jsonb), public.cv_admin_save_questions(text,text,text,jsonb),
  public.cv_admin_state(text,text), public.cv_admin_set(text,text,boolean,int),
  public.cv_admin_assign_camps(text,text,boolean), public.cv_admin_move_vote(text,text,uuid,text)
  from public;
grant execute on function
  public.cv_join(text), public.cv_set_name(text,text,text), public.cv_vote(text,text,text,text,text), public.cv_me(text,text),
  public.cv_create_session(text,text,jsonb), public.cv_admin_save_questions(text,text,text,jsonb),
  public.cv_admin_state(text,text), public.cv_admin_set(text,text,boolean,int),
  public.cv_admin_assign_camps(text,text,boolean), public.cv_admin_move_vote(text,text,uuid,text)
  to anon, authenticated;


-- ===== 003_matrix_number.sql =====
-- 課堂互動 v3：通用題型
--   vote   投票（選項＝抽點池）
--   camps  陣營分派（全班隨機平均分組）
--   matrix 矩陣題（每一列各選一個欄位，例如五層組織邊界 × 共用／切割／授權），可從任一格抽人
--   number 數字估算題（費米估算），顯示分布與中位數，老師可公布答案，可抽最接近／最高／最低
-- 需先跑過 001、002。可重複執行。

-- 1. 欄位 -----------------------------------------------------------------
alter table public.cv_questions drop constraint if exists cv_questions_kind_check;
alter table public.cv_questions add constraint cv_questions_kind_check check (kind in ('vote','camps','matrix','number'));
alter table public.cv_questions add column if not exists rows jsonb;
alter table public.cv_questions add column if not exists unit text;
alter table public.cv_questions add column if not exists answer numeric;
alter table public.cv_questions add column if not exists answer_text text;
alter table public.cv_questions add column if not exists revealed boolean not null default false;

alter table public.cv_votes alter column choice drop not null;
alter table public.cv_votes add column if not exists answers jsonb;
alter table public.cv_votes add column if not exists num numeric;

alter table public.cv_picks add column if not exists slot text;

-- 2. 題組清理與寫入 ---------------------------------------------------------
create or replace function public.cv_clean_items(p jsonb, p_min int, p_max int, p_err text)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare o jsonb; keys text[] := '{}'; k text;
begin
  if jsonb_typeof(p) <> 'array' or jsonb_array_length(p) not between p_min and p_max then raise exception '%', p_err; end if;
  for o in select * from jsonb_array_elements(p) loop
    k := upper(trim(coalesce(o->>'key','')));
    if k = '' or length(k) > 3 or k = any(keys) or position(':' in k) > 0 then raise exception '%', replace(p_err, 'bad_', 'bad_key_'); end if;
    keys := keys || k;
  end loop;
  return (select jsonb_agg(jsonb_build_object('key', upper(trim(x->>'key')),
            'label', left(coalesce(nullif(trim(x->>'label'),''), upper(trim(x->>'key'))), 60),
            'desc', left(coalesce(x->>'desc',''), 160))) from jsonb_array_elements(p) x);
end $$;
revoke execute on function public.cv_clean_items(jsonb, int, int, text) from public, anon, authenticated;

create or replace function public.cv_clean_questions(p jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare q jsonb; out jsonb := '[]'::jsonb; i int := 0; kind text; opts jsonb; rws jsonb; ans numeric;
begin
  if jsonb_typeof(p) <> 'array' or jsonb_array_length(p) not between 1 and 60 then raise exception 'bad_questions'; end if;
  for q in select * from jsonb_array_elements(p) loop
    i := i + 1;
    kind := coalesce(q->>'kind','vote');
    if kind not in ('vote','camps','matrix','number') then raise exception 'bad_kind_%', i; end if;
    if coalesce(trim(q->>'title'),'') = '' then raise exception 'title_required_%', i; end if;
    if jsonb_typeof(q->'roles') <> 'array' or jsonb_array_length(q->'roles') not between 1 and 6 then raise exception 'bad_roles_%', i; end if;
    opts := '[]'::jsonb; rws := null; ans := null;
    if kind in ('vote','camps') then
      opts := public.cv_clean_items(q->'options', 2, 8, 'bad_options_' || i);
    elsif kind = 'matrix' then
      opts := public.cv_clean_items(q->'options', 2, 6, 'bad_options_' || i);
      rws := public.cv_clean_items(q->'rows', 2, 10, 'bad_rows_' || i);
    else
      if coalesce(q->>'answer','') ~ '^-?\d+(\.\d+)?$' then ans := (q->>'answer')::numeric; end if;
    end if;
    out := out || jsonb_build_object(
      'seq', i, 'kind', kind,
      'title', left(trim(q->>'title'), 120),
      'prompt', nullif(left(trim(coalesce(q->>'prompt','')), 300), ''),
      'options', opts, 'rows', rws,
      'unit', case when kind = 'number' then nullif(left(trim(coalesce(q->>'unit','')), 20), '') end,
      'answer', ans,
      'answer_text', case when kind = 'number' then nullif(left(trim(coalesce(q->>'answer_text','')), 80), '') end,
      'roles', coalesce((select jsonb_agg(left(trim(r #>> '{}'), 60)) from jsonb_array_elements(q->'roles') r where trim(r #>> '{}') <> ''), '["發言人"]'::jsonb),
      'compare_to', case when kind = 'vote' and (q->>'compare_to') ~ '^\d+$' and (q->>'compare_to')::int between 1 and i - 1 then (q->>'compare_to')::int end
    );
  end loop;
  return out;
end $$;
revoke execute on function public.cv_clean_questions(jsonb) from public, anon, authenticated;

create or replace function public.cv_write_questions(p_session uuid, p_clean jsonb)
returns void language plpgsql security definer set search_path = '' as $$
begin
  delete from public.cv_questions where session_id = p_session and seq > jsonb_array_length(p_clean);
  insert into public.cv_questions (session_id, seq, kind, title, prompt, options, roles, compare_to, rows, unit, answer, answer_text)
  select p_session, (q->>'seq')::int, q->>'kind', q->>'title', q->>'prompt', q->'options', q->'roles', (q->>'compare_to')::int,
         case when jsonb_typeof(q->'rows') = 'array' then q->'rows' end, q->>'unit', (q->>'answer')::numeric, q->>'answer_text'
  from jsonb_array_elements(p_clean) q
  on conflict (session_id, seq) do update set kind = excluded.kind, title = excluded.title, prompt = excluded.prompt,
    options = excluded.options, roles = excluded.roles, compare_to = excluded.compare_to, rows = excluded.rows,
    unit = excluded.unit, answer = excluded.answer, answer_text = excluded.answer_text;
end $$;
revoke execute on function public.cv_write_questions(uuid, jsonb) from public, anon, authenticated;

-- 學生只在老師公布後才拿得到答案
drop function if exists public.cv_question_json(uuid, int);
create or replace function public.cv_question_json(p_session uuid, p_seq int, p_admin boolean default false)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('seq', seq, 'kind', kind, 'title', title, 'prompt', prompt, 'options', options, 'roles', roles,
    'compare_to', compare_to, 'rows', rows, 'unit', unit, 'revealed', revealed,
    'answer', case when p_admin or revealed then answer end,
    'answer_text', case when p_admin or revealed then answer_text end)
  from public.cv_questions where session_id = p_session and seq = p_seq
$$;
revoke execute on function public.cv_question_json(uuid, int, boolean) from public, anon, authenticated;

-- 3. 學生端 ---------------------------------------------------------------
create or replace function public.cv_join(p_code text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('title', s.title, 'round', s.current_round, 'is_open', s.is_open,
    'question', public.cv_question_json(s.id, s.current_round, false))
  from public.cv_sessions s where s.code = upper(trim(p_code))
$$;

-- 通用作答：vote 用 p_choice；matrix 用 p_answers {列代號: 欄代號}；number 用 p_num
create or replace function public.cv_answer(p_code text, p_device text, p_choice text, p_answers jsonb, p_num numeric, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.cv_sessions; q public.cv_questions; v_name text; v_choice text; v_answers jsonb; v_num numeric;
  v_reason text := nullif(left(trim(coalesce(p_reason,'')), 200), '');
  r jsonb;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then raise exception 'no_session'; end if;
  select * into q from public.cv_questions where session_id = s.id and seq = s.current_round;
  if q.seq is null or q.kind = 'camps' then raise exception 'not_a_vote'; end if;
  if not s.is_open then raise exception 'closed'; end if;
  if p_device is null or length(p_device) < 8 or length(p_device) > 64 then raise exception 'bad_device'; end if;
  select name into v_name from public.cv_members where session_id = s.id and device_id = p_device;
  if v_name is null then raise exception 'name_required'; end if;

  if q.kind = 'vote' then
    if not exists (select 1 from jsonb_array_elements(q.options) o where o->>'key' = p_choice) then raise exception 'bad_choice'; end if;
    v_choice := p_choice;
  elsif q.kind = 'matrix' then
    if jsonb_typeof(p_answers) <> 'object' then raise exception 'bad_answers'; end if;
    v_answers := '{}'::jsonb;
    for r in select * from jsonb_array_elements(q.rows) loop
      if not exists (select 1 from jsonb_array_elements(q.options) o where o->>'key' = p_answers->>(r->>'key')) then
        raise exception 'incomplete';
      end if;
      v_answers := v_answers || jsonb_build_object(r->>'key', p_answers->>(r->>'key'));
    end loop;
  else
    if p_num is null or abs(p_num) > 1e12 then raise exception 'bad_number'; end if;
    v_num := p_num;
  end if;

  insert into public.cv_votes (session_id, round, device_id, name, choice, answers, num, reason)
  values (s.id, s.current_round, p_device, v_name, v_choice, v_answers, v_num, v_reason)
  on conflict (session_id, round, device_id)
  do update set name = excluded.name, choice = excluded.choice, answers = excluded.answers, num = excluded.num,
    reason = excluded.reason, updated_at = now();
  return jsonb_build_object('ok', true, 'round', s.current_round);
end $$;

-- 舊介面相容：cv_vote 轉呼叫 cv_answer
create or replace function public.cv_vote(p_code text, p_device text, p_name text, p_choice text, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  if nullif(trim(coalesce(p_name,'')), '') is not null then
    perform public.cv_set_name(p_code, p_device, p_name);
  end if;
  return public.cv_answer(p_code, p_device, p_choice, null, null, p_reason);
end $$;

create or replace function public.cv_me(p_code text, p_device text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s public.cv_sessions; q public.cv_questions; r jsonb;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then return null; end if;
  select * into q from public.cv_questions where session_id = s.id and seq = s.current_round;
  select jsonb_build_object(
    'title', s.title, 'round', s.current_round, 'is_open', s.is_open,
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

-- 4. 老師端 ---------------------------------------------------------------
create or replace function public.cv_admin_state(p_code text, p_key text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  return jsonb_build_object(
    'title', s.title, 'code', s.code, 'round', s.current_round, 'is_open', s.is_open,
    'questions', coalesce((select jsonb_agg(public.cv_question_json(s.id, q.seq, true) order by q.seq) from public.cv_questions q where q.session_id = s.id), '[]'::jsonb),
    'members', coalesce((select jsonb_agg(jsonb_build_object('device', m.device_id, 'name', m.name) order by m.joined_at)
              from public.cv_members m where m.session_id = s.id), '[]'::jsonb),
    'votes', coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'round', v.round, 'device', v.device_id, 'name', v.name,
              'choice', v.choice, 'answers', v.answers, 'num', v.num, 'reason', v.reason, 'at', v.updated_at) order by v.created_at)
              from public.cv_votes v where v.session_id = s.id), '[]'::jsonb),
    'picks', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'round', p.round, 'vote_id', p.vote_id, 'role', p.role, 'slot', p.slot,
              'done', p.done, 'name', v.name, 'choice', v.choice, 'answers', v.answers, 'num', v.num, 'reason', v.reason) order by p.created_at)
              from public.cv_picks p join public.cv_votes v on v.id = p.vote_id where p.session_id = s.id), '[]'::jsonb)
  );
end $$;

-- 抽點：p_choice 依題型解讀
--   vote／camps：選項或陣營代號（null＝不限）
--   matrix：「列代號:欄代號」（null＝不限）
--   number：closest（最接近答案）／high（估最高）／low（估最低）／null（隨機）
create or replace function public.cv_admin_pick(p_code text, p_key text, p_role text, p_choice text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; q public.cv_questions; v public.cv_votes; pid uuid; r_key text; c_key text;
begin
  s := public.cv_admin_session(p_code, p_key);
  select * into q from public.cv_questions where session_id = s.id and seq = s.current_round;
  if q.kind = 'matrix' and p_choice is not null then
    r_key := split_part(p_choice, ':', 1); c_key := split_part(p_choice, ':', 2);
  end if;
  if q.kind = 'number' and p_choice = 'closest' and q.answer is null then raise exception 'no_answer'; end if;

  select * into v from public.cv_votes x
  where x.session_id = s.id and x.round = s.current_round
    and not exists (select 1 from public.cv_picks p join public.cv_votes y on y.id = p.vote_id
                    where p.session_id = s.id and p.round = s.current_round and y.device_id = x.device_id)
    and case
      when q.kind in ('vote','camps') then (p_choice is null or x.choice = p_choice)
      when q.kind = 'matrix' then (p_choice is null or x.answers->>r_key = c_key)
      else x.num is not null
    end
  order by
    case when q.kind = 'number' and p_choice = 'closest' then abs(x.num - q.answer) end asc nulls last,
    case when q.kind = 'number' and p_choice = 'high' then x.num end desc nulls last,
    case when q.kind = 'number' and p_choice = 'low' then x.num end asc nulls last,
    random()
  limit 1;
  if v.id is null then return jsonb_build_object('ok', false, 'reason', 'nobody_left'); end if;
  insert into public.cv_picks (session_id, round, vote_id, role, slot)
  values (s.id, s.current_round, v.id, left(p_role, 60), left(p_choice, 20)) returning id into pid;
  return jsonb_build_object('ok', true, 'id', pid);
end $$;

create or replace function public.cv_admin_reveal(p_code text, p_key text, p_revealed boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  update public.cv_questions set revealed = coalesce(p_revealed, false) where session_id = s.id and seq = s.current_round;
  return jsonb_build_object('ok', true);
end $$;

-- 陣營分派、換陣營只適用 camps；其餘題型的換選項只適用 vote
create or replace function public.cv_admin_move_vote(p_code text, p_key text, p_vote uuid, p_choice text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  update public.cv_votes v set choice = p_choice, updated_at = now()
  where v.id = p_vote and v.session_id = s.id
    and exists (select 1 from public.cv_questions q, jsonb_array_elements(q.options) o
                where q.session_id = s.id and q.seq = v.round and q.kind in ('vote','camps') and o->>'key' = p_choice);
  return jsonb_build_object('ok', true);
end $$;

-- 5. 權限 -----------------------------------------------------------------
revoke execute on function
  public.cv_join(text), public.cv_answer(text,text,text,jsonb,numeric,text), public.cv_vote(text,text,text,text,text),
  public.cv_me(text,text), public.cv_admin_state(text,text), public.cv_admin_pick(text,text,text,text),
  public.cv_admin_reveal(text,text,boolean), public.cv_admin_move_vote(text,text,uuid,text)
  from public;
grant execute on function
  public.cv_join(text), public.cv_answer(text,text,text,jsonb,numeric,text), public.cv_vote(text,text,text,text,text),
  public.cv_me(text,text), public.cv_admin_state(text,text), public.cv_admin_pick(text,text,text,text),
  public.cv_admin_reveal(text,text,boolean), public.cv_admin_move_vote(text,text,uuid,text)
  to anon, authenticated;


-- ===== 004_teacher_console.sql =====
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


-- ===== 005_same_name_merge.sql =====
-- 課堂互動 v5：同名學員接續與合併
-- 學生換了瀏覽器或手機（例如先從 LINE 打開、後來改用 Safari），系統會把他當成新同學。
-- 這一版：
--   1. 學生輸入的名字如果這堂課已經有人用了，先問他是不是本人；按「是我」就把舊的身分和作答接過來。
--   2. 老師可以在主控台一鍵合併同名學員（整理已經重覆的課堂）。
-- 需先跑過 001～004。可重複執行。

-- 名字比對：去掉所有空白、英文字母不分大小寫
create or replace function public.cv_name_key(p text)
returns text language sql immutable set search_path = '' as
$$ select lower(regexp_replace(coalesce(p,''), '\s', '', 'g')) $$;
revoke execute on function public.cv_name_key(text) from public, anon, authenticated;

-- 把 from 裝置的學員併到 to 裝置：同一題兩邊都有作答時保留較新的一筆，抽點紀錄跟著移過去
create or replace function public.cv_merge_member(p_session uuid, p_from text, p_to text, p_name text)
returns void language plpgsql security definer set search_path = '' as $$
declare v record; t public.cv_votes;
begin
  if p_from = p_to then return; end if;
  for v in select * from public.cv_votes where session_id = p_session and device_id = p_from loop
    select * into t from public.cv_votes where session_id = p_session and device_id = p_to and round = v.round;
    if t.id is null then
      update public.cv_votes set device_id = p_to where id = v.id;
    elsif v.updated_at > t.updated_at then
      update public.cv_picks set vote_id = v.id where vote_id = t.id;
      delete from public.cv_votes where id = t.id;
      update public.cv_votes set device_id = p_to where id = v.id;
    else
      update public.cv_picks set vote_id = t.id where vote_id = v.id;
      delete from public.cv_votes where id = v.id;
    end if;
  end loop;
  insert into public.cv_members (session_id, device_id, name, joined_at)
  select p_session, p_to, p_name, min(joined_at) from public.cv_members where session_id = p_session and device_id in (p_from, p_to)
  on conflict (session_id, device_id) do update set name = excluded.name, joined_at = least(public.cv_members.joined_at, excluded.joined_at), updated_at = now();
  delete from public.cv_members where session_id = p_session and device_id = p_from;
  update public.cv_votes set name = p_name where session_id = p_session and device_id = p_to;
end $$;
revoke execute on function public.cv_merge_member(uuid, text, text, text) from public, anon, authenticated;

-- 學生進場或改名。名字已被別的裝置用過：p_reclaim = false 時回傳 name_taken 讓學生確認；true 時接續那個身分
create or replace function public.cv_enter(p_code text, p_device text, p_name text, p_reclaim boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; v_name text := left(trim(coalesce(p_name,'')), 30); m record; n int := 0;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then raise exception 'no_session'; end if;
  if s.ended_at is not null then raise exception 'ended'; end if;
  if v_name = '' then raise exception 'name_required'; end if;
  if p_device is null or length(p_device) < 8 or length(p_device) > 64 then raise exception 'bad_device'; end if;
  if exists (select 1 from public.cv_members where session_id = s.id and device_id <> p_device and public.cv_name_key(name) = public.cv_name_key(v_name)) then
    if not coalesce(p_reclaim, false) then
      return jsonb_build_object('ok', false, 'reason', 'name_taken');
    end if;
    for m in select device_id from public.cv_members where session_id = s.id and device_id <> p_device and public.cv_name_key(name) = public.cv_name_key(v_name) loop
      perform public.cv_merge_member(s.id, m.device_id, p_device, v_name);
      n := n + 1;
    end loop;
  end if;
  insert into public.cv_members (session_id, device_id, name) values (s.id, p_device, v_name)
  on conflict (session_id, device_id) do update set name = excluded.name, updated_at = now();
  update public.cv_votes set name = v_name where session_id = s.id and device_id = p_device;
  return jsonb_build_object('ok', true, 'merged', n);
end $$;

-- 老師一鍵合併同名學員：每組保留最近活動的那個裝置
create or replace function public.cv_admin_merge_names(p_code text, p_key text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; g record; d record; keep text; keep_name text; groups int := 0; merged int := 0;
begin
  s := public.cv_admin_session(p_code, p_key);
  for g in select public.cv_name_key(name) k from public.cv_members where session_id = s.id group by 1 having count(*) > 1 loop
    select m.device_id, m.name into keep, keep_name from public.cv_members m
    where m.session_id = s.id and public.cv_name_key(m.name) = g.k
    order by greatest(m.updated_at, coalesce((select max(v.updated_at) from public.cv_votes v where v.session_id = s.id and v.device_id = m.device_id), m.updated_at)) desc
    limit 1;
    for d in select device_id from public.cv_members where session_id = s.id and public.cv_name_key(name) = g.k and device_id <> keep loop
      perform public.cv_merge_member(s.id, d.device_id, keep, keep_name);
      merged := merged + 1;
    end loop;
    groups := groups + 1;
  end loop;
  return jsonb_build_object('ok', true, 'groups', groups, 'merged', merged);
end $$;

revoke execute on function public.cv_enter(text,text,text,boolean), public.cv_admin_merge_names(text,text) from public;
grant execute on function public.cv_enter(text,text,text,boolean), public.cv_admin_merge_names(text,text) to anon, authenticated;


-- ===== 006_roster.sql =====
-- 課堂互動 v6：學生名單匯入、點名字進場、教師預覽
-- 1. 老師可以匯入並保存多份學生名單（姓名、組別，其他欄位如公司、職稱只給老師看）。
-- 2. 開課時套用名單；學生掃碼後點自己的名字進場，也可以自行輸入名字（會標成「名單外」，老師再對應）。
-- 3. 學生端只拿得到姓名與組別，拿不到公司、職稱等欄位。
-- 需先跑過 001～005。可重複執行，不會動到既有課堂的資料。

-- 1. 欄位與新表 -------------------------------------------------------------
create table if not exists public.cv_rosters (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  data jsonb not null,               -- { group_label, columns:[...], people:[{id,name,group,info:{欄名:值}}] }
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.cv_rosters enable row level security;
revoke all on public.cv_rosters from anon, authenticated;

alter table public.cv_sessions add column if not exists roster jsonb;          -- 這堂課套用的名單（複本）
alter table public.cv_members add column if not exists roster_pid text;        -- 對應到名單上的哪一位；null = 名單外

-- 2. 名單清理：去空白、限制長度與數量、補上 id ------------------------------------
create or replace function public.cv_clean_roster(p jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare r jsonb := '[]'::jsonb; e jsonb; cols jsonb := '[]'::jsonb; c text; v_name text; v_id text; ids text[] := '{}'; n int := 0; info jsonb; k text;
begin
  if p is null or jsonb_typeof(p) <> 'object' then raise exception 'bad_roster'; end if;
  for c in select left(trim(x), 30) from jsonb_array_elements_text(coalesce(p->'columns','[]'::jsonb)) x loop
    if c <> '' and not cols ? c and jsonb_array_length(cols) < 8 then cols := cols || to_jsonb(c); end if;
  end loop;
  for e in select x from jsonb_array_elements(coalesce(p->'people','[]'::jsonb)) x loop
    v_name := left(trim(coalesce(e->>'name','')), 30);
    continue when v_name = '';
    n := n + 1;
    if n > 500 then raise exception 'too_many_people'; end if;
    v_id := left(trim(coalesce(e->>'id','')), 20);
    if v_id = '' or v_id = any(ids) then
      v_id := 'p' || n;
      while v_id = any(ids) loop v_id := v_id || 'x'; end loop;
    end if;
    ids := ids || v_id;
    info := '{}'::jsonb;
    for k in select jsonb_array_elements_text(cols) loop
      if nullif(trim(coalesce(e->'info'->>k, '')), '') is not null then
        info := info || jsonb_build_object(k, left(trim(e->'info'->>k), 120));
      end if;
    end loop;
    r := r || jsonb_build_object('id', v_id, 'name', v_name, 'group', left(trim(coalesce(e->>'group','')), 30), 'info', info);
  end loop;
  if jsonb_array_length(r) = 0 then raise exception 'empty_roster'; end if;
  return jsonb_build_object('group_label', left(coalesce(nullif(trim(coalesce(p->>'group_label','')), ''), '組別'), 20),
                            'columns', cols, 'people', r);
end $$;
revoke execute on function public.cv_clean_roster(jsonb) from public, anon, authenticated;

-- 依名字把還沒對應的學員接上名單（名單上只有一位同名者時才接）；名單換掉後，不在新名單上的對應會清掉
create or replace function public.cv_relink_roster(p_session uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  select * into s from public.cv_sessions where id = p_session;
  if s.roster is null then
    update public.cv_members set roster_pid = null where session_id = p_session and roster_pid is not null;
    return;
  end if;
  update public.cv_members m set roster_pid = null
  where m.session_id = p_session and m.roster_pid is not null
    and not exists (select 1 from jsonb_array_elements(s.roster->'people') x where x->>'id' = m.roster_pid);
  update public.cv_members m set roster_pid = t.pid
  from (
    select mm.device_id, min(x->>'id') pid
    from public.cv_members mm
    join jsonb_array_elements(s.roster->'people') x on public.cv_name_key(x->>'name') = public.cv_name_key(mm.name)
    where mm.session_id = p_session and mm.roster_pid is null
    group by mm.device_id having count(*) = 1
  ) t
  where m.session_id = p_session and m.device_id = t.device_id
    and not exists (select 1 from public.cv_members o where o.session_id = p_session and o.roster_pid = t.pid);
end $$;
revoke execute on function public.cv_relink_roster(uuid) from public, anon, authenticated;

-- 3. 合併學員時，名單對應跟著帶過去（取代 005 的版本）---------------------------
create or replace function public.cv_merge_member(p_session uuid, p_from text, p_to text, p_name text)
returns void language plpgsql security definer set search_path = '' as $$
declare v record; t public.cv_votes; v_pid text;
begin
  if p_from = p_to then return; end if;
  select coalesce((select roster_pid from public.cv_members where session_id = p_session and device_id = p_to),
                  (select roster_pid from public.cv_members where session_id = p_session and device_id = p_from)) into v_pid;
  for v in select * from public.cv_votes where session_id = p_session and device_id = p_from loop
    select * into t from public.cv_votes where session_id = p_session and device_id = p_to and round = v.round;
    if t.id is null then
      update public.cv_votes set device_id = p_to where id = v.id;
    elsif v.updated_at > t.updated_at then
      update public.cv_picks set vote_id = v.id where vote_id = t.id;
      delete from public.cv_votes where id = t.id;
      update public.cv_votes set device_id = p_to where id = v.id;
    else
      update public.cv_picks set vote_id = t.id where vote_id = v.id;
      delete from public.cv_votes where id = v.id;
    end if;
  end loop;
  insert into public.cv_members (session_id, device_id, name, joined_at)
  select p_session, p_to, p_name, min(joined_at) from public.cv_members where session_id = p_session and device_id in (p_from, p_to)
  on conflict (session_id, device_id) do update set name = excluded.name, joined_at = least(public.cv_members.joined_at, excluded.joined_at), updated_at = now();
  delete from public.cv_members where session_id = p_session and device_id = p_from;
  update public.cv_members set roster_pid = v_pid where session_id = p_session and device_id = p_to;
  update public.cv_votes set name = p_name where session_id = p_session and device_id = p_to;
end $$;
revoke execute on function public.cv_merge_member(uuid, text, text, text) from public, anon, authenticated;

-- 4. 老師：名單管理 -----------------------------------------------------------
create or replace function public.cv_t_rosters(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  perform public.cv_require_teacher(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'data', r.data,
            'created_at', r.created_at, 'updated_at', r.updated_at) order by r.updated_at desc) from public.cv_rosters r), '[]'::jsonb);
end $$;

create or replace function public.cv_t_roster_save(p_token text, p_id uuid, p_name text, p_data jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare clean jsonb; v_id uuid; v_name text := left(trim(coalesce(p_name,'')), 80);
begin
  perform public.cv_require_teacher(p_token);
  if v_name = '' then raise exception 'name_required'; end if;
  clean := public.cv_clean_roster(p_data);
  if p_id is not null and exists (select 1 from public.cv_rosters where id = p_id) then
    update public.cv_rosters set name = v_name, data = clean, updated_at = now() where id = p_id returning id into v_id;
  else
    if (select count(*) from public.cv_rosters) >= 200 then raise exception 'too_many_rosters'; end if;
    insert into public.cv_rosters (name, data) values (v_name, clean) returning id into v_id;
  end if;
  return jsonb_build_object('id', v_id);
end $$;

create or replace function public.cv_t_roster_delete(p_token text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  perform public.cv_require_teacher(p_token);
  delete from public.cv_rosters where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

-- 套用、更換或移除這堂課的名單（p_roster = null 表示移除）。會存一份複本在課堂上，之後改原名單不影響已開的課
create or replace function public.cv_admin_roster_set(p_code text, p_key text, p_name text, p_roster jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; clean jsonb;
begin
  s := public.cv_admin_session(p_code, p_key);
  if p_roster is null or p_roster = 'null'::jsonb then
    update public.cv_sessions set roster = null where id = s.id;
  else
    clean := public.cv_clean_roster(p_roster) || jsonb_build_object('name', left(coalesce(nullif(trim(coalesce(p_name,'')), ''), '學生名單'), 80));
    update public.cv_sessions set roster = clean where id = s.id;
  end if;
  perform public.cv_relink_roster(s.id);
  return jsonb_build_object('ok', true);
end $$;

-- 把某位學員對應到名單上的某個人（p_pid = null 表示取消對應）。名單上的那個人如果已經有別的裝置，兩邊合併成一人
create or replace function public.cv_admin_link(p_code text, p_key text, p_device text, p_pid text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; person jsonb; o record;
begin
  s := public.cv_admin_session(p_code, p_key);
  if not exists (select 1 from public.cv_members where session_id = s.id and device_id = p_device) then raise exception 'no_member'; end if;
  if p_pid is null or p_pid = '' then
    update public.cv_members set roster_pid = null where session_id = s.id and device_id = p_device;
    return jsonb_build_object('ok', true);
  end if;
  select x into person from jsonb_array_elements(coalesce(s.roster->'people','[]'::jsonb)) x where x->>'id' = p_pid;
  if person is null then raise exception 'no_person'; end if;
  for o in select device_id from public.cv_members where session_id = s.id and device_id <> p_device and roster_pid = p_pid loop
    perform public.cv_merge_member(s.id, o.device_id, p_device, person->>'name');
  end loop;
  update public.cv_members set roster_pid = p_pid, name = person->>'name', updated_at = now() where session_id = s.id and device_id = p_device;
  update public.cv_votes set name = person->>'name' where session_id = s.id and device_id = p_device;
  return jsonb_build_object('ok', true);
end $$;

-- 主控台資料：加上名單與每位學員的對應（取代 004 的版本）
create or replace function public.cv_admin_state(p_code text, p_key text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  return jsonb_build_object(
    'title', s.title, 'code', s.code, 'round', s.current_round, 'is_open', s.is_open,
    'created_at', s.created_at, 'ended_at', s.ended_at, 'archived', s.archived, 'display', s.display, 'roster', s.roster,
    'questions', coalesce((select jsonb_agg(public.cv_question_json(s.id, q.seq, true) order by q.seq) from public.cv_questions q where q.session_id = s.id), '[]'::jsonb),
    'members', coalesce((select jsonb_agg(jsonb_build_object('device', m.device_id, 'name', m.name, 'joined_at', m.joined_at, 'pid', m.roster_pid) order by m.joined_at)
              from public.cv_members m where m.session_id = s.id), '[]'::jsonb),
    'votes', coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'round', v.round, 'device', v.device_id, 'name', v.name,
              'choice', v.choice, 'answers', v.answers, 'num', v.num, 'reason', v.reason, 'at', v.updated_at) order by v.created_at)
              from public.cv_votes v where v.session_id = s.id), '[]'::jsonb),
    'picks', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'round', p.round, 'vote_id', p.vote_id, 'role', p.role, 'slot', p.slot,
              'done', p.done, 'name', v.name, 'choice', v.choice, 'answers', v.answers, 'num', v.num, 'reason', v.reason, 'at', p.created_at) order by p.created_at)
              from public.cv_picks p join public.cv_votes v on v.id = p.vote_id where p.session_id = s.id), '[]'::jsonb)
  );
end $$;

-- 5. 學生端 -----------------------------------------------------------------
-- 名單（只有姓名與組別）：taken = 已經有別的裝置用這個名字進場
create or replace function public.cv_roster_public(p_code text, p_device text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null or s.roster is null then return null; end if;
  return jsonb_build_object(
    'group_label', s.roster->>'group_label',
    'mine', (select roster_pid from public.cv_members where session_id = s.id and device_id = p_device),
    'people', coalesce((select jsonb_agg(jsonb_build_object('id', x->>'id', 'name', x->>'name', 'group', x->>'group',
                'taken', exists (select 1 from public.cv_members m where m.session_id = s.id and m.device_id <> coalesce(p_device,'')
                                 and (m.roster_pid = x->>'id' or (m.roster_pid is null and public.cv_name_key(m.name) = public.cv_name_key(x->>'name')))))
                order by ord)
              from jsonb_array_elements(s.roster->'people') with ordinality t(x, ord)), '[]'::jsonb));
end $$;

-- 點名單上的名字進場。已有別的裝置用這個名字：p_reclaim = false 時回傳 name_taken；true 時接續那個身分
create or replace function public.cv_enter_roster(p_code text, p_device text, p_pid text, p_reclaim boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; person jsonb; v_name text; m record; n int := 0;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then raise exception 'no_session'; end if;
  if s.ended_at is not null then raise exception 'ended'; end if;
  if p_device is null or length(p_device) < 8 or length(p_device) > 64 then raise exception 'bad_device'; end if;
  select x into person from jsonb_array_elements(coalesce(s.roster->'people','[]'::jsonb)) x where x->>'id' = p_pid;
  if person is null then raise exception 'no_person'; end if;
  v_name := person->>'name';
  if exists (select 1 from public.cv_members where session_id = s.id and device_id <> p_device
             and (roster_pid = p_pid or (roster_pid is null and public.cv_name_key(name) = public.cv_name_key(v_name)))) then
    if not coalesce(p_reclaim, false) then
      return jsonb_build_object('ok', false, 'reason', 'name_taken', 'name', v_name);
    end if;
    for m in select device_id from public.cv_members where session_id = s.id and device_id <> p_device
             and (roster_pid = p_pid or (roster_pid is null and public.cv_name_key(name) = public.cv_name_key(v_name))) loop
      perform public.cv_merge_member(s.id, m.device_id, p_device, v_name);
      n := n + 1;
    end loop;
  end if;
  insert into public.cv_members (session_id, device_id, name, roster_pid) values (s.id, p_device, v_name, p_pid)
  on conflict (session_id, device_id) do update set name = excluded.name, roster_pid = excluded.roster_pid, updated_at = now();
  update public.cv_votes set name = v_name where session_id = s.id and device_id = p_device;
  return jsonb_build_object('ok', true, 'merged', n, 'name', v_name);
end $$;

-- 自行輸入名字進場（取代 005 的版本）：名字跟名單上唯一一位相同時，自動對應；否則標成名單外
create or replace function public.cv_enter(p_code text, p_device text, p_name text, p_reclaim boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; v_name text := left(trim(coalesce(p_name,'')), 30); m record; n int := 0; v_pid text;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then raise exception 'no_session'; end if;
  if s.ended_at is not null then raise exception 'ended'; end if;
  if v_name = '' then raise exception 'name_required'; end if;
  if p_device is null or length(p_device) < 8 or length(p_device) > 64 then raise exception 'bad_device'; end if;
  if exists (select 1 from public.cv_members where session_id = s.id and device_id <> p_device and public.cv_name_key(name) = public.cv_name_key(v_name)) then
    if not coalesce(p_reclaim, false) then
      return jsonb_build_object('ok', false, 'reason', 'name_taken');
    end if;
    for m in select device_id from public.cv_members where session_id = s.id and device_id <> p_device and public.cv_name_key(name) = public.cv_name_key(v_name) loop
      perform public.cv_merge_member(s.id, m.device_id, p_device, v_name);
      n := n + 1;
    end loop;
  end if;
  if s.roster is not null then
    select min(x->>'id') into v_pid from jsonb_array_elements(s.roster->'people') x
    where public.cv_name_key(x->>'name') = public.cv_name_key(v_name)
    having count(*) = 1;
    if v_pid is not null and exists (select 1 from public.cv_members where session_id = s.id and device_id <> p_device and roster_pid = v_pid) then
      v_pid := null;
    end if;
  end if;
  insert into public.cv_members (session_id, device_id, name, roster_pid) values (s.id, p_device, v_name, v_pid)
  on conflict (session_id, device_id) do update set name = excluded.name, roster_pid = excluded.roster_pid, updated_at = now();
  update public.cv_votes set name = v_name where session_id = s.id and device_id = p_device;
  return jsonb_build_object('ok', true, 'merged', n);
end $$;

-- 6. 權限 -----------------------------------------------------------------
revoke execute on function
  public.cv_t_rosters(text), public.cv_t_roster_save(text,uuid,text,jsonb), public.cv_t_roster_delete(text,uuid),
  public.cv_admin_roster_set(text,text,text,jsonb), public.cv_admin_link(text,text,text,text), public.cv_admin_state(text,text),
  public.cv_roster_public(text,text), public.cv_enter_roster(text,text,text,boolean), public.cv_enter(text,text,text,boolean)
from public;
grant execute on function
  public.cv_t_rosters(text), public.cv_t_roster_save(text,uuid,text,jsonb), public.cv_t_roster_delete(text,uuid),
  public.cv_admin_roster_set(text,text,text,jsonb), public.cv_admin_link(text,text,text,text), public.cv_admin_state(text,text),
  public.cv_roster_public(text,text), public.cv_enter_roster(text,text,text,boolean), public.cv_enter(text,text,text,boolean)
to anon, authenticated;


-- ===== 007_swap_deck.sql =====
-- 課堂互動 v7：換題組（QR code 與網址不變）
-- 上課中把整套題組換成新的：舊題組連同作答、抽點紀錄先封存（回顧頁看得到、可匯出），
-- 再換上新題組、從第 1 題開始。課堂代碼、已進場的學生與名單都不變。
-- 需先跑過 001～006。可重複執行，不會動到既有資料。

create table if not exists public.cv_archives (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.cv_sessions(id) on delete cascade,
  label text,
  data jsonb not null,            -- { title, questions, votes, picks, members }
  created_at timestamptz not null default now()
);
create index if not exists cv_archives_session_idx on public.cv_archives (session_id);
alter table public.cv_archives enable row level security;
revoke all on public.cv_archives from anon, authenticated;

-- 換題組。有作答或抽點時先封存；p_label 是這段紀錄的名稱（空白時用舊的課堂名稱＋時間）
create or replace function public.cv_admin_replace_deck(p_code text, p_key text, p_title text, p_questions jsonb, p_label text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; clean jsonb; snap jsonb; v_arch uuid; n_votes int; n_picks int;
begin
  s := public.cv_admin_session(p_code, p_key);
  if s.ended_at is not null then raise exception 'ended'; end if;
  clean := public.cv_clean_questions(p_questions);
  select count(*) into n_votes from public.cv_votes where session_id = s.id;
  select count(*) into n_picks from public.cv_picks where session_id = s.id;
  if n_votes > 0 or n_picks > 0 then
    snap := public.cv_admin_state(p_code, p_key);
    insert into public.cv_archives (session_id, label, data)
    values (s.id,
            left(coalesce(nullif(trim(coalesce(p_label,'')), ''), s.title || '｜' || to_char(now() at time zone 'Asia/Taipei', 'MM/DD HH24:MI') || ' 前'), 120),
            jsonb_build_object('title', snap->'title', 'questions', snap->'questions', 'votes', snap->'votes',
                               'picks', snap->'picks', 'members', snap->'members'))
    returning id into v_arch;
  end if;
  delete from public.cv_picks where session_id = s.id;
  delete from public.cv_votes where session_id = s.id;
  delete from public.cv_questions where session_id = s.id;
  perform public.cv_write_questions(s.id, clean);
  update public.cv_sessions set
    title = left(coalesce(nullif(trim(coalesce(p_title,'')),''), title), 80),
    current_round = 1, is_open = true
  where id = s.id;
  return jsonb_build_object('ok', true, 'archived', v_arch is not null, 'archive_id', v_arch, 'votes', n_votes, 'picks', n_picks);
end $$;

-- 這堂課封存過的題組（新的在前）
create or replace function public.cv_admin_archives(p_code text, p_key text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  return coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'label', a.label, 'created_at', a.created_at, 'data', a.data)
           order by a.created_at desc) from public.cv_archives a where a.session_id = s.id), '[]'::jsonb);
end $$;

revoke execute on function public.cv_admin_replace_deck(text,text,text,jsonb,text), public.cv_admin_archives(text,text) from public;
grant execute on function public.cv_admin_replace_deck(text,text,text,jsonb,text), public.cv_admin_archives(text,text) to anon, authenticated;


-- ===== 008_pick_silent.sql =====
-- 課堂互動 v8：也能抽「有進場、但這一題沒作答」的同學（沉默也是一種表達）
-- 抽點紀錄改成直接記住是哪一位同學（device_id），不一定要有作答。
-- 主控台每個角色多一顆「從未作答的人抽」（p_choice = 'none'）。
-- 需先跑過 001～007。可重複執行，不會動到既有資料。

alter table public.cv_picks add column if not exists device_id text;
alter table public.cv_picks alter column vote_id drop not null;
update public.cv_picks p set device_id = v.device_id from public.cv_votes v where v.id = p.vote_id and p.device_id is null;
create index if not exists cv_picks_device_idx on public.cv_picks (session_id, round, device_id);

-- 抽點：p_choice = 'none' 時，從這一題還沒作答、也還沒被抽過的已進場同學中抽
create or replace function public.cv_admin_pick(p_code text, p_key text, p_role text, p_choice text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; q public.cv_questions; v public.cv_votes; m record; pid uuid; r_key text; c_key text;
begin
  s := public.cv_admin_session(p_code, p_key);
  select * into q from public.cv_questions where session_id = s.id and seq = s.current_round;
  if p_choice = 'none' then
    select mb.device_id into m from public.cv_members mb
    where mb.session_id = s.id
      and not exists (select 1 from public.cv_votes x where x.session_id = s.id and x.round = s.current_round and x.device_id = mb.device_id)
      and not exists (select 1 from public.cv_picks p where p.session_id = s.id and p.round = s.current_round and p.device_id = mb.device_id)
    order by random() limit 1;
    if m.device_id is null then return jsonb_build_object('ok', false, 'reason', 'nobody_left'); end if;
    insert into public.cv_picks (session_id, round, vote_id, device_id, role, slot)
    values (s.id, s.current_round, null, m.device_id, left(p_role, 60), 'none') returning id into pid;
    return jsonb_build_object('ok', true, 'id', pid);
  end if;
  if q.kind = 'matrix' and p_choice is not null then
    r_key := split_part(p_choice, ':', 1); c_key := split_part(p_choice, ':', 2);
  end if;
  if q.kind = 'number' and p_choice = 'closest' and q.answer is null then raise exception 'no_answer'; end if;
  select * into v from public.cv_votes x
  where x.session_id = s.id and x.round = s.current_round
    and not exists (select 1 from public.cv_picks p where p.session_id = s.id and p.round = s.current_round and p.device_id = x.device_id)
    and case
      when q.kind in ('vote','camps') then (p_choice is null or x.choice = p_choice)
      when q.kind = 'matrix' then (p_choice is null or x.answers->>r_key = c_key)
      else x.num is not null
    end
  order by
    case when q.kind = 'number' and p_choice = 'closest' then abs(x.num - q.answer) end asc nulls last,
    case when q.kind = 'number' and p_choice = 'high' then x.num end desc nulls last,
    case when q.kind = 'number' and p_choice = 'low' then x.num end asc nulls last,
    random()
  limit 1;
  if v.id is null then return jsonb_build_object('ok', false, 'reason', 'nobody_left'); end if;
  insert into public.cv_picks (session_id, round, vote_id, device_id, role, slot)
  values (s.id, s.current_round, v.id, v.device_id, left(p_role, 60), left(p_choice, 20)) returning id into pid;
  return jsonb_build_object('ok', true, 'id', pid);
end $$;

-- 被抽中後才作答：把抽點接到他剛送出的那筆作答
create or replace function public.cv_link_pick_vote() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  update public.cv_picks set vote_id = new.id
  where session_id = new.session_id and round = new.round and device_id = new.device_id and vote_id is null;
  return new;
end $$;
drop trigger if exists cv_votes_link_pick on public.cv_votes;
create trigger cv_votes_link_pick after insert on public.cv_votes for each row execute function public.cv_link_pick_vote();

-- 合併學員時，抽點紀錄跟著移過去（取代 006 的版本）
create or replace function public.cv_merge_member(p_session uuid, p_from text, p_to text, p_name text)
returns void language plpgsql security definer set search_path = '' as $$
declare v record; t public.cv_votes; v_pid text;
begin
  if p_from = p_to then return; end if;
  select coalesce((select roster_pid from public.cv_members where session_id = p_session and device_id = p_to),
                  (select roster_pid from public.cv_members where session_id = p_session and device_id = p_from)) into v_pid;
  for v in select * from public.cv_votes where session_id = p_session and device_id = p_from loop
    select * into t from public.cv_votes where session_id = p_session and device_id = p_to and round = v.round;
    if t.id is null then
      update public.cv_votes set device_id = p_to where id = v.id;
    elsif v.updated_at > t.updated_at then
      update public.cv_picks set vote_id = v.id where vote_id = t.id;
      delete from public.cv_votes where id = t.id;
      update public.cv_votes set device_id = p_to where id = v.id;
    else
      update public.cv_picks set vote_id = t.id where vote_id = v.id;
      delete from public.cv_votes where id = v.id;
    end if;
  end loop;
  update public.cv_picks set device_id = p_to where session_id = p_session and device_id = p_from;
  insert into public.cv_members (session_id, device_id, name, joined_at)
  select p_session, p_to, p_name, min(joined_at) from public.cv_members where session_id = p_session and device_id in (p_from, p_to)
  on conflict (session_id, device_id) do update set name = excluded.name, joined_at = least(public.cv_members.joined_at, excluded.joined_at), updated_at = now();
  delete from public.cv_members where session_id = p_session and device_id = p_from;
  update public.cv_members set roster_pid = v_pid where session_id = p_session and device_id = p_to;
  update public.cv_votes set name = p_name where session_id = p_session and device_id = p_to;
end $$;
revoke execute on function public.cv_merge_member(uuid, text, text, text) from public, anon, authenticated;

-- 主控台資料：抽點不一定有作答（取代 006 的版本）
create or replace function public.cv_admin_state(p_code text, p_key text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions;
begin
  s := public.cv_admin_session(p_code, p_key);
  return jsonb_build_object(
    'title', s.title, 'code', s.code, 'round', s.current_round, 'is_open', s.is_open,
    'created_at', s.created_at, 'ended_at', s.ended_at, 'archived', s.archived, 'display', s.display, 'roster', s.roster,
    'questions', coalesce((select jsonb_agg(public.cv_question_json(s.id, q.seq, true) order by q.seq) from public.cv_questions q where q.session_id = s.id), '[]'::jsonb),
    'members', coalesce((select jsonb_agg(jsonb_build_object('device', m.device_id, 'name', m.name, 'joined_at', m.joined_at, 'pid', m.roster_pid) order by m.joined_at)
              from public.cv_members m where m.session_id = s.id), '[]'::jsonb),
    'votes', coalesce((select jsonb_agg(jsonb_build_object('id', v.id, 'round', v.round, 'device', v.device_id, 'name', v.name,
              'choice', v.choice, 'answers', v.answers, 'num', v.num, 'reason', v.reason, 'at', v.updated_at) order by v.created_at)
              from public.cv_votes v where v.session_id = s.id), '[]'::jsonb),
    'picks', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'round', p.round, 'vote_id', p.vote_id, 'device', p.device_id, 'role', p.role, 'slot', p.slot,
              'done', p.done, 'name', coalesce(v.name, m.name, '（已離開）'), 'choice', v.choice, 'answers', v.answers, 'num', v.num, 'reason', v.reason, 'at', p.created_at) order by p.created_at)
              from public.cv_picks p
              left join public.cv_votes v on v.id = p.vote_id
              left join public.cv_members m on m.session_id = p.session_id and m.device_id = p.device_id
              where p.session_id = s.id), '[]'::jsonb)
  );
end $$;

-- 學生端：沒作答被抽到也看得到（取代 004 的版本）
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
             from public.cv_picks p left join public.cv_votes v on v.id = p.vote_id
             where p.session_id = s.id and p.round = s.current_round and p.device_id = p_device), '[]'::jsonb)
  ) into r;
  return r;
end $$;

revoke execute on function public.cv_admin_pick(text,text,text,text), public.cv_admin_state(text,text), public.cv_me(text,text) from public;
grant execute on function public.cv_admin_pick(text,text,text,text), public.cv_admin_state(text,text), public.cv_me(text,text) to anon, authenticated;
revoke execute on function public.cv_link_pick_vote() from public, anon, authenticated;


-- ===== 009_blind_results.sql =====
-- 課堂互動 v9：作答中不公布結果（避免邊看開票邊投票）
-- 新增投影設定 live_results（預設 false＝作答中隱藏、截止後公布）。
-- 只是讓 cv_admin_display 接受這個新開關；不改資料表。
create or replace function public.cv_admin_display(p_code text, p_key text, p_display jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; d jsonb := '{}'::jsonb;
begin
  s := public.cv_admin_session(p_code, p_key);
  if jsonb_typeof(p_display) <> 'object' then raise exception 'bad_display'; end if;
  select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) into d
  from jsonb_each(p_display) where key in ('hide_names','show_reasons','big_qr','show_results','live_results') and jsonb_typeof(value) = 'boolean';
  update public.cv_sessions set display = display || d where id = s.id;
  return jsonb_build_object('ok', true);
end $$;


-- ===== 010_note_cloud.sql =====
-- 課堂互動 v10：講義頁（Markdown，可開放留言）與文字雲頁
-- 在 Supabase SQL 編輯器整段貼上執行一次即可；可重複執行。

alter table public.cv_questions drop constraint if exists cv_questions_kind_check;
alter table public.cv_questions add constraint cv_questions_kind_check check (kind in ('vote','camps','matrix','number','note','cloud'));
alter table public.cv_questions add column if not exists body text;
alter table public.cv_questions add column if not exists settings jsonb;

-- 文字雲關鍵字整理：全形轉半形、英文小寫、去頭尾空白與標點、最多 20 字
create or replace function public.cv_norm_word(p text)
returns text language sql immutable set search_path = '' as $$
  select left(btrim(regexp_replace(regexp_replace(lower(translate(coalesce(p,''),
    '０１２３４５６７８９ＡＢＣＤＥＦＧＨＩＪＫＬＭＮＯＰＱＲＳＴＵＶＷＸＹＺａｂｃｄｅｆｇｈｉｊｋｌｍｎｏｐｑｒｓｔｕｖｗｘｙｚ　',
    '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz ')),
    '[「」『』《》〈〉“”‘’"（）()\[\]#*]', '', 'g'), '\s+', ' ', 'g'), ' ,，。.、;；:：!！?？~～-'), 20)
$$;
revoke execute on function public.cv_norm_word(text) from public, anon, authenticated;

create or replace function public.cv_clean_questions(p jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare q jsonb; out jsonb := '[]'::jsonb; i int := 0; kind text; opts jsonb; rws jsonb; ans numeric; st jsonb; bd text; mw int;
begin
  if jsonb_typeof(p) <> 'array' or jsonb_array_length(p) not between 1 and 60 then raise exception 'bad_questions'; end if;
  for q in select * from jsonb_array_elements(p) loop
    i := i + 1;
    kind := coalesce(q->>'kind','vote');
    if kind not in ('vote','camps','matrix','number','note','cloud') then raise exception 'bad_kind_%', i; end if;
    if coalesce(trim(q->>'title'),'') = '' then raise exception 'title_required_%', i; end if;
    if jsonb_typeof(q->'roles') <> 'array' or jsonb_array_length(q->'roles') not between 1 and 6 then raise exception 'bad_roles_%', i; end if;
    opts := '[]'::jsonb; rws := null; ans := null; st := null; bd := null;
    if kind in ('vote','camps') then
      opts := public.cv_clean_items(q->'options', 2, 8, 'bad_options_' || i);
    elsif kind = 'matrix' then
      opts := public.cv_clean_items(q->'options', 2, 6, 'bad_options_' || i);
      rws := public.cv_clean_items(q->'rows', 2, 10, 'bad_rows_' || i);
    elsif kind = 'note' then
      bd := nullif(left(coalesce(q->>'body',''), 30000), '');
      st := jsonb_build_object('comments', coalesce((q->'settings'->>'comments')::boolean, false));
    elsif kind = 'cloud' then
      mw := case when coalesce(q->'settings'->>'max_words','') ~ '^\d+$' then least(greatest((q->'settings'->>'max_words')::int, 1), 5) else 3 end;
      st := jsonb_build_object('max_words', mw);
    else
      if coalesce(q->>'answer','') ~ '^-?\d+(\.\d+)?$' then ans := (q->>'answer')::numeric; end if;
    end if;
    out := out || jsonb_build_object(
      'seq', i, 'kind', kind,
      'title', left(trim(q->>'title'), 120),
      'prompt', nullif(left(trim(coalesce(q->>'prompt','')), 300), ''),
      'options', opts, 'rows', rws,
      'unit', case when kind = 'number' then nullif(left(trim(coalesce(q->>'unit','')), 20), '') end,
      'answer', ans, 'body', bd, 'settings', st,
      'answer_text', case when kind = 'number' then nullif(left(trim(coalesce(q->>'answer_text','')), 80), '') end,
      'roles', coalesce((select jsonb_agg(left(trim(r #>> '{}'), 60)) from jsonb_array_elements(q->'roles') r where trim(r #>> '{}') <> ''), '["發言人"]'::jsonb),
      'compare_to', case when kind = 'vote' and (q->>'compare_to') ~ '^\d+$' and (q->>'compare_to')::int between 1 and i - 1 then (q->>'compare_to')::int end
    );
  end loop;
  return out;
end $$;

create or replace function public.cv_write_questions(p_session uuid, p_clean jsonb)
returns void language plpgsql security definer set search_path = '' as $$
begin
  delete from public.cv_questions where session_id = p_session and seq > jsonb_array_length(p_clean);
  insert into public.cv_questions (session_id, seq, kind, title, prompt, options, roles, compare_to, rows, unit, answer, answer_text, body, settings)
  select p_session, (q->>'seq')::int, q->>'kind', q->>'title', q->>'prompt', q->'options', q->'roles', (q->>'compare_to')::int,
         case when jsonb_typeof(q->'rows') = 'array' then q->'rows' end, q->>'unit', (q->>'answer')::numeric, q->>'answer_text', q->>'body', case when jsonb_typeof(q->'settings') = 'object' then q->'settings' end
  from jsonb_array_elements(p_clean) q
  on conflict (session_id, seq) do update set kind = excluded.kind, title = excluded.title, prompt = excluded.prompt,
    options = excluded.options, roles = excluded.roles, compare_to = excluded.compare_to, rows = excluded.rows,
    unit = excluded.unit, answer = excluded.answer, answer_text = excluded.answer_text,
    body = excluded.body, settings = excluded.settings;
end $$;

create or replace function public.cv_question_json(p_session uuid, p_seq int, p_admin boolean default false)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('seq', seq, 'kind', kind, 'title', title, 'prompt', prompt, 'options', options, 'roles', roles,
    'compare_to', compare_to, 'body', body, 'settings', settings, 'rows', rows, 'unit', unit, 'revealed', revealed,
    'answer', case when p_admin or revealed then answer end,
    'answer_text', case when p_admin or revealed then answer_text end)
  from public.cv_questions where session_id = p_session and seq = p_seq
$$;

create or replace function public.cv_answer(p_code text, p_device text, p_choice text, p_answers jsonb, p_num numeric, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.cv_sessions; q public.cv_questions; v_name text; v_choice text; v_answers jsonb; v_num numeric;
  v_reason text := nullif(left(trim(coalesce(p_reason,'')), 200), '');
  r jsonb; w text; ws text[] := '{}'; mw int;
begin
  select * into s from public.cv_sessions where code = upper(trim(p_code));
  if s.id is null then raise exception 'no_session'; end if;
  select * into q from public.cv_questions where session_id = s.id and seq = s.current_round;
  if q.seq is null or q.kind = 'camps' then raise exception 'not_a_vote'; end if;
  if not s.is_open then raise exception 'closed'; end if;
  if p_device is null or length(p_device) < 8 or length(p_device) > 64 then raise exception 'bad_device'; end if;
  select name into v_name from public.cv_members where session_id = s.id and device_id = p_device;
  if v_name is null then raise exception 'name_required'; end if;

  if q.kind = 'vote' then
    if not exists (select 1 from jsonb_array_elements(q.options) o where o->>'key' = p_choice) then raise exception 'bad_choice'; end if;
    v_choice := p_choice;
  elsif q.kind = 'matrix' then
    if jsonb_typeof(p_answers) <> 'object' then raise exception 'bad_answers'; end if;
    v_answers := '{}'::jsonb;
    for r in select * from jsonb_array_elements(q.rows) loop
      if not exists (select 1 from jsonb_array_elements(q.options) o where o->>'key' = p_answers->>(r->>'key')) then
        raise exception 'incomplete';
      end if;
      v_answers := v_answers || jsonb_build_object(r->>'key', p_answers->>(r->>'key'));
    end loop;
  elsif q.kind = 'note' then
    if not coalesce((q.settings->>'comments')::boolean, false) then raise exception 'not_a_vote'; end if;
    v_reason := nullif(left(trim(coalesce(p_reason,'')), 500), '');
    if v_reason is null then raise exception 'comment_required'; end if;
  elsif q.kind = 'cloud' then
    if jsonb_typeof(p_answers) <> 'array' then raise exception 'bad_answers'; end if;
    mw := coalesce((q.settings->>'max_words')::int, 3);
    for r in select * from jsonb_array_elements(p_answers) loop
      w := public.cv_norm_word(r #>> '{}');
      if w <> '' and not (w = any(ws)) then ws := ws || w; end if;
    end loop;
    if cardinality(ws) = 0 then raise exception 'words_required'; end if;
    v_answers := jsonb_build_object('words', to_jsonb(ws[1:mw]));
  else
    if p_num is null or abs(p_num) > 1e12 then raise exception 'bad_number'; end if;
    v_num := p_num;
  end if;

  insert into public.cv_votes (session_id, round, device_id, name, choice, answers, num, reason)
  values (s.id, s.current_round, p_device, v_name, v_choice, v_answers, v_num, v_reason)
  on conflict (session_id, round, device_id)
  do update set name = excluded.name, choice = excluded.choice, answers = excluded.answers, num = excluded.num,
    reason = excluded.reason, updated_at = now();
  return jsonb_build_object('ok', true, 'round', s.current_round);
end $$;

create or replace function public.cv_admin_pick(p_code text, p_key text, p_role text, p_choice text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.cv_sessions; q public.cv_questions; v public.cv_votes; m record; pid uuid; r_key text; c_key text;
begin
  s := public.cv_admin_session(p_code, p_key);
  select * into q from public.cv_questions where session_id = s.id and seq = s.current_round;
  if p_choice = 'none' then
    select mb.device_id into m from public.cv_members mb
    where mb.session_id = s.id
      and not exists (select 1 from public.cv_votes x where x.session_id = s.id and x.round = s.current_round and x.device_id = mb.device_id)
      and not exists (select 1 from public.cv_picks p where p.session_id = s.id and p.round = s.current_round and p.device_id = mb.device_id)
    order by random() limit 1;
    if m.device_id is null then return jsonb_build_object('ok', false, 'reason', 'nobody_left'); end if;
    insert into public.cv_picks (session_id, round, vote_id, device_id, role, slot)
    values (s.id, s.current_round, null, m.device_id, left(p_role, 60), 'none') returning id into pid;
    return jsonb_build_object('ok', true, 'id', pid);
  end if;
  if q.kind = 'matrix' and p_choice is not null then
    r_key := split_part(p_choice, ':', 1); c_key := split_part(p_choice, ':', 2);
  end if;
  if q.kind = 'number' and p_choice = 'closest' and q.answer is null then raise exception 'no_answer'; end if;
  select * into v from public.cv_votes x
  where x.session_id = s.id and x.round = s.current_round
    and not exists (select 1 from public.cv_picks p where p.session_id = s.id and p.round = s.current_round and p.device_id = x.device_id)
    and case
      when q.kind in ('vote','camps') then (p_choice is null or x.choice = p_choice)
      when q.kind = 'matrix' then (p_choice is null or x.answers->>r_key = c_key)
      when q.kind = 'number' then x.num is not null
      when q.kind = 'cloud' then (p_choice is null or coalesce(x.answers->'words', '[]'::jsonb) ? p_choice)
      else true
    end
  order by
    case when q.kind = 'number' and p_choice = 'closest' then abs(x.num - q.answer) end asc nulls last,
    case when q.kind = 'number' and p_choice = 'high' then x.num end desc nulls last,
    case when q.kind = 'number' and p_choice = 'low' then x.num end asc nulls last,
    random()
  limit 1;
  if v.id is null then return jsonb_build_object('ok', false, 'reason', 'nobody_left'); end if;
  insert into public.cv_picks (session_id, round, vote_id, device_id, role, slot)
  values (s.id, s.current_round, v.id, v.device_id, left(p_role, 60), left(p_choice, 40)) returning id into pid;
  return jsonb_build_object('ok', true, 'id', pid);
end $$;

revoke execute on function public.cv_clean_questions(jsonb) from public, anon, authenticated;
revoke execute on function public.cv_write_questions(uuid, jsonb) from public, anon, authenticated;
revoke execute on function public.cv_question_json(uuid, int, boolean) from public, anon, authenticated;
revoke execute on function public.cv_answer(text,text,text,jsonb,numeric,text), public.cv_admin_pick(text,text,text,text) from public;
grant execute on function public.cv_answer(text,text,text,jsonb,numeric,text), public.cv_admin_pick(text,text,text,text) to anon, authenticated;


-- ===== 011_teacher_accounts.sql =====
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

