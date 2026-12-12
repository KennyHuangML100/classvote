#!/usr/bin/env bash
# 把 supabase/migrations/*.sql 合併成 supabase/install.sql（改版時執行一次）
set -euo pipefail
cd "$(dirname "$0")/.."
VER=$(sed -n "s/^window.CV_VERSION = '\(.*\)';/\1/p" config.js)
{
  cat <<HDR
-- ClassVote 課堂互動｜一次安裝檔（${VER}）— 由 scripts/build_install.sh 產生，請不要手改
-- 用法：在 Supabase 後台 SQL Editor 新增查詢，整份貼上按 Run。只在「全新的」專案執行一次。
-- 已經裝過舊版的人不要跑這份，請只跑 supabase/migrations/ 裡比你現有版本新的檔案。
-- 跑完後再執行（換成你自己的帳號、名字、密碼）：
--   select public.cv_setup_admin('teacher@example.com', '王老師', '至少8個字的密碼');

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

HDR
  for f in supabase/migrations/0*.sql; do
    printf -- '\n-- ===== %s =====\n' "$(basename "$f")"
    cat "$f"; printf '\n'
  done
} > supabase/install.sql
echo "supabase/install.sql 已更新（${VER}）"
