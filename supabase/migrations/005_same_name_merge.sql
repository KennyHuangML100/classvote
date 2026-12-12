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
