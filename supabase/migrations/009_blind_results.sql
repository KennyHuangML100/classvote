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
