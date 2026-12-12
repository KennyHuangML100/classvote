# AGENTS.md — 給 AI Agent 的安裝引導腳本

你（AI Agent）的任務：帶一位**沒有寫程式經驗的老師**，從零架好自己的一份 ClassVote 課堂互動。老師會在自己的瀏覽器操作 Supabase 和 GitHub 網站；你負責一步一步說明、確認每一步成功，再往下走。

全程用老師的語言（預設臺灣繁體中文）對話。畫面上的按鈕名稱照英文原文寫，因為 Supabase 和 GitHub 介面是英文。

## 引導原則

1. **一次只給一個步驟**。說清楚要點哪裡、會看到什麼，請老師回報結果或貼截圖，確認成功才進下一步。
2. **先問清楚再開始**：老師有沒有 GitHub 帳號、Supabase 帳號，用電腦還是平板（請用電腦）。
3. **絕對不要**請老師把下列東西貼給你，也不要寫進任何檔案：Supabase 資料庫密碼、`sb_secret_` 開頭的 secret key、`service_role` key、GitHub 密碼或 token。老師要設定的管理者密碼也請他自己在 SQL Editor 裡打，不必告訴你。
4. `config.js` 只放 **Project URL** 和 **Publishable key**（`sb_publishable_` 開頭）。這兩個本來就公開，可以放在 public repo。
5. 介面和這份文件不一樣時，請老師截圖，依畫面上實際的文字引導，不要硬套舊步驟。
6. 如果你能直接操作檔案或 GitHub（例如有 `gh` CLI 或 GitHub 連接器），可以替老師完成第 4～6 步；但 Supabase 的 SQL 一律請老師自己在 SQL Editor 執行，讓他知道資料庫裡發生了什麼。

## 步驟總覽

| # | 在哪裡 | 做什麼 | 怎麼確認成功 |
|---|---|---|---|
| 0 | — | 確認帳號與電腦 | 老師有 GitHub 帳號、能登入 supabase.com |
| 1 | Supabase | 建立新專案 | 專案首頁出現，狀態不是 Setting up |
| 2 | Supabase SQL Editor | 執行 `supabase/install.sql` | 顯示 Success，沒有紅字錯誤 |
| 3 | Supabase SQL Editor | 執行 `cv_setup_admin` 建立管理者 | 回傳「完成：管理者帳號…已建立」 |
| 4 | Supabase SQL Editor | 執行 `supabase/verify.sql` | 每一列 ok 都是 true |
| 5 | GitHub | 用這個 repo 建立自己的 repo | 老師的帳號下出現新的 public repo |
| 6 | GitHub | 改 `config.js` 兩行 | commit 成功 |
| 7 | GitHub | 開 GitHub Pages | Settings → Pages 顯示網址 |
| 8 | 瀏覽器 | 登入老師頁、開一堂測試課、用手機掃碼 | 手機能進場作答，老師頁看得到 |

---

## 步驟 0：準備

- 需要一台電腦（Windows、Mac、Chromebook 都可以）和一支手機（測試用）。
- GitHub 帳號：沒有的話到 <https://github.com/signup> 免費註冊。
- Supabase 帳號：到 <https://supabase.com> 按 **Start your project**，建議直接用 **Continue with GitHub** 登入。

## 步驟 1：建立 Supabase 專案

1. 登入後在 Dashboard 按 **New project**。如果要選 Organization，用預設的個人組織即可，方案選 **Free**。
2. 填：
   - **Project name**：例如 `classvote`
   - **Database Password**：按 **Generate a password**，請老師**自己存到安全的地方**（之後幾乎用不到，但不要告訴任何人，也不要貼給你）。
   - **Region**：選離學生最近的地區（臺灣選 Northeast Asia (Tokyo) 或 Southeast Asia (Singapore)）。
3. 按 **Create new project**，等 1～2 分鐘直到專案首頁出現。

> 免費方案最多 2 個進行中的專案。如果老師已經有 2 個，可以把這套裝進其中一個既有專案：所有資料表都以 `cv_` 開頭，不會和其他東西衝突（先確認那個專案裡沒有 `cv_` 開頭的資料表）。

## 步驟 2：執行安裝檔

1. 在這個 repo 打開 [`supabase/install.sql`](supabase/install.sql)，按檔案右上角的 **Copy raw file**（複製圖示）。
   - 若老師用的是自己 repo 的副本也一樣。
2. 回到 Supabase，左側選單點 **SQL Editor**，按 **+**（New query / New SQL snippet）開一個新的查詢。
3. 貼上全部內容，按右下角 **Run**（或 Ctrl＋Enter／⌘＋Enter）。
4. 如果跳出「Potential issue detected」或「destructive operation」之類的確認視窗，這是因為安裝檔裡有 `drop function if exists` 這類清理舊版本的語法。全新專案沒有東西會被刪，按 **Run this query** 繼續。
5. 成功時下方 Results 會顯示 `Success. No rows returned`。

**失敗怎麼辦**

| 錯誤訊息 | 原因與處理 |
|---|---|
| `relation "cv_config" already exists` 或其他 `already exists` | 這個專案以前裝過。不要再跑 install.sql，改看下面「升級」一節；或另開一個新專案重來。 |
| `extension "pgcrypto" ...` | 到 **Database → Extensions** 搜尋 pgcrypto 並啟用（schema 選 `extensions`），再重跑。 |
| `function extensions.gen_random_bytes does not exist` | 同上，pgcrypto 沒裝在 `extensions` schema。 |
| 只貼到一半、語法錯誤在很後面的行 | 複製不完整。用 Copy raw file 重新複製整份。 |

## 步驟 3：建立第一位管理者

在 SQL Editor 再開一個新查詢，請老師把三個值改成自己的再執行：

```sql
select public.cv_setup_admin('teacher@example.com', '王老師', '至少8個字的密碼');
```

- 第一個是**登入帳號**（建議用 Email，不分大小寫），第二個是畫面上顯示的名字，第三個是密碼（至少 8 個字）。
- 成功會回傳：`完成：管理者帳號「…」已建立，可以到老師頁登入了。`
- 這個指令只在還沒有管理者時有效；網頁端無法呼叫它。之後要加其他老師，請用老師頁的「帳號管理」。
- 執行完提醒老師：**把這個查詢分頁關掉或刪掉**，因為裡面有明碼密碼（Supabase 會保存 SQL 片段）。

| 錯誤訊息 | 處理 |
|---|---|
| `密碼至少 8 個字` / `帳號至少 3 個字` | 改長一點再執行。 |
| `已經有管理者帳號了` | 已經建好了。忘記密碼見「常見問題」。 |
| `function public.cv_setup_admin(...) does not exist` | 步驟 2 沒有成功，回去重跑。 |

## 步驟 4：安裝檢查

在 SQL Editor 執行 [`supabase/verify.sql`](supabase/verify.sql) 的內容。每一列的 `ok` 欄都應該是 `true`。有 `false` 的話，依「檢查項目」那一欄回頭處理對應步驟。

## 步驟 5：建立老師自己的 GitHub repo

1. 打開這個 repo 的 GitHub 頁面，按右上角綠色 **Use this template → Create a new repository**。
   - 沒有這個按鈕時，改按 **Fork**，效果一樣。
2. **Repository name**：例如 `classvote`。網址會是 `https://帳號.github.io/這個名字/`。
3. 選 **Public**（GitHub 免費帳號的 Pages 需要 public repo）。按 **Create repository**。

## 步驟 6：填 `config.js`

1. 回到 Supabase 專案首頁，按畫面上方的 **Connect**。
   - 在出現的視窗裡找到 **Project URL**（`https://xxxx.supabase.co`）和 **Publishable key**（`sb_publishable_` 開頭）。
   - 找不到時改到左下 **Project Settings → API Keys**；Project URL 也可以在 **Project Settings → Data API**（或 General）找到。
   - 只有舊專案、只看到 `anon` key（`eyJ` 開頭）也可以用，但優先用 Publishable key。
   - **不要**複製 `sb_secret_`、`service_role` 開頭的 key。
2. 在老師自己的 repo 打開 `config.js`，按鉛筆圖示（Edit this file）。
3. 改這兩行（保留單引號）：
   ```js
   url: 'https://你的專案代碼.supabase.co',
   key: 'sb_publishable_你的金鑰',
   ```
4. 按 **Commit changes…** → 再按一次 **Commit changes**。

如果你（Agent）有 repo 寫入權限，可以直接幫老師改並 commit；改完把 diff 給老師看。

## 步驟 7：開 GitHub Pages

1. 在老師的 repo 按 **Settings** → 左側 **Pages**。
2. **Build and deployment → Source** 選 **Deploy from a branch**。
3. **Branch** 選 `main`，資料夾選 `/ (root)`，按 **Save**。
4. 等 1～3 分鐘，重新整理這一頁，上方會出現 `Your site is live at https://帳號.github.io/repo名稱/`。
   - 也可以到 repo 的 **Actions** 分頁看 `pages build and deployment` 是否變成綠色勾勾。

## 步驟 8：實際測一次

1. 電腦開 `https://帳號.github.io/repo名稱/teacher.html`，用步驟 3 的帳號密碼登入。
   - 頁面最上方出現黃色「尚未設定資料庫」→ `config.js` 沒改到或 Pages 還沒更新，等一分鐘強制重新整理（Ctrl＋Shift＋R）。
   - 「帳號或密碼不對」→ 帳號打錯或密碼錯；連續錯 5 次會鎖 15 分鐘。
2. 按「＋ 開新課堂」。第一次使用時題目會預先放好內建範例「新產品定價工作坊」（上方可切換題組來源），按「**開始上課**」。
3. 用手機掃畫面上的 QR code，輸入名字進場，作答一題。
4. 老師主控台看到 1 人作答、按「**抽點發言**」能抽到這支手機 → **安裝完成**。
5. 請老師打開 `manual.html`（老師頁右上「？使用手冊」）瀏覽一次，並建議他：
   - 到「題組範本」建立自己的題組，或用手冊「小秘技：請 AI 幫你設計題組」的提示詞產生 `.classvote.json` 再匯入。
   - 要加其他老師：老師頁名字選單 →「帳號管理」。

## 常見問題（引導時可能遇到）

| 狀況 | 處理 |
|---|---|
| 網頁一直轉圈或顯示 `Failed to fetch` | Supabase 專案可能被暫停（免費方案連續一週沒使用會自動暫停）。到 Supabase Dashboard 打開專案按 **Restore project**，等幾分鐘。 |
| `Could not find the function public.cv_…` | 資料庫沒裝好或版本比網頁舊。確認 install.sql 成功；升級時要跑新的 migration。 |
| `Invalid API key` / 401 | `config.js` 的 key 貼錯或多了空白；重新從 Connect 複製。 |
| 管理者忘記密碼 | 在 SQL Editor 執行：`update public.cv_teachers set pw_hash = extensions.crypt('新密碼至少8字', extensions.gen_salt('bf', 10)), failed = 0, locked_until = null where login = '帳號';` 跑完刪掉這個查詢。 |
| 其他老師忘記密碼 | 管理者登入 →「帳號管理」→ 重設密碼。 |
| 學生說進不去 | 確認課堂沒有結束；學生頁網址要有 `?c=課堂代碼`，直接掃 QR code 最保險。 |
| 想用自己的網域 | GitHub Pages 支援 custom domain（Settings → Pages → Custom domain），照 GitHub 說明設定 DNS 即可，程式不用改。 |

## 升級（已經裝過舊版）

1. 看老師現在的版本：老師頁右上名字選單最下面，或 `config.js` 的 `CV_VERSION`。
2. 在 [`manual.md` 的版本紀錄](manual.md#changelog) 找出之後新增了哪些版本，在 `supabase/migrations/` 找到對應的新檔案，**依編號順序**在 SQL Editor 一個一個執行（每個檔案都可以重複執行）。
3. 再把網頁檔案（`index.html`、`teacher.html`、`manual.*`、`vendor/`、`config.js` 除了 url／key 兩行以外的內容）更新成新版。GitHub 上可以用 **Sync fork**（fork 的情況）或手動覆蓋檔案。
4. 執行 `supabase/verify.sql` 確認。

## 給要修改程式的 Agent

- 沒有建置步驟：純 HTML＋原生 JavaScript，`config.js` 提供 `cvRpc(函式名, 參數)` 呼叫 Supabase RPC。
- **資料庫規則**：資料表全部開 RLS 且撤銷 anon／authenticated 權限；所有讀寫都透過 `security definer`、`set search_path = ''` 的 `public.cv_*` 函式。老師身分用 `cv_teacher(p_token)`／`cv_require_admin`，單一課堂用 `cv_admin_session(p_code, p_key)`（課堂鑰匙或老師通行證）。新函式要明確 `grant execute ... to anon` 或 `revoke ... from public, anon, authenticated`。
- 改資料庫：新增 `supabase/migrations/0NN_說明.sql`（要能重複執行），然後跑 `scripts/build_install.sh` 重新產生 `install.sql`。
- 每次改版同時更新：`config.js` 的 `CV_VERSION`、`manual.md`（對應段落＋版本紀錄第一列）。teacher.html 的「？」按鈕用 `help('錨點')` 連到 `manual.md` 的 `{#錨點}`，新增按鈕時兩邊都要有。
- 題組檔案格式（`.classvote.json`）的完整規格與範例在 `manual.md` 的 `#ai-prompt` 段落；`samples/` 有一份可匯入的範例。
- 授權：PolyForm Noncommercial 1.0.0。不要加入商業授權不相容的程式碼，也不要加入有版權的教材內容。
