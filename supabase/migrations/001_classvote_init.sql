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
