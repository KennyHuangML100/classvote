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
