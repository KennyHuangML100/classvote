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
