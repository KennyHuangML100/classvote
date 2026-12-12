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
