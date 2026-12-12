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
