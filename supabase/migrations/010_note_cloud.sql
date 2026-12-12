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
