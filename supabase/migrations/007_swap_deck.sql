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
