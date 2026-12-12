# ClassVote 課堂互動

學生掃 QR code 用手機作答，老師在投影畫面即時看結果、從作答的人裡抽人發言。整套是純靜態網頁＋一個免費的 Supabase 資料庫，**不用寫程式、不用架伺服器**，一位老師大約 30 分鐘可以架好自己的一份。

> 🤖 **用 AI Agent 幫你安裝？** 把這個 repo 的網址貼給 Claude、ChatGPT、Gemini、Copilot 這類 AI，說「請依照 AGENTS.md 一步一步帶我安裝」。[AGENTS.md](AGENTS.md) 是寫給 AI 看的完整引導腳本。

## 可以做什麼

| 題型 | 用途 |
|---|---|
| 投票 | 單選並可寫一句理由；可設「前後測對照」看票數怎麼移動 |
| 陣營分派 | 系統把進場的學生隨機平均分到各陣營，用來辯論、角色扮演 |
| 矩陣 | 每一列各選一個選項，例如「三種做法 × 風險高低」 |
| 數字估算 | 費米估算、預測題，公布答案後可抽「最接近答案」的人 |
| 講義頁 | Markdown 公告或個案背景，可開放留言 |
| 文字雲 | 每人寫 1～5 個詞，即時長成文字雲 |

其他功能：

- **抽點**：依選項、角色抽人；也能抽「進場了但沒作答」的人。
- **盲投**：作答中只顯示人數，截止後才公布，避免跟風。
- **名單**：匯入 Excel／CSV 名單，學生點自己的名字進場。
- **一堂課一個 QR code**：中途換題組，QR code 也不變。
- **回顧與匯出**：下課後看完整紀錄，匯出成 CSV。
- **多位老師**：每位老師有自己的帳號、課堂、範本，範本可以分享給所有老師。
- **使用手冊**：[manual.md](manual.md)，網站上每個畫面的「？」都會連到對應段落。
- **請 AI 設計題組**：手冊的「小秘技」有一段提示詞，貼給任何 AI 就能產生可匯入的 `.classvote.json`。

## 安裝（概要）

詳細、逐步、含檢查方法的版本在 [AGENTS.md](AGENTS.md)。

1. **Supabase**：到 [supabase.com](https://supabase.com) 免費註冊，建立一個新專案。
2. **建資料庫**：在專案的 **SQL Editor** 貼上 [`supabase/install.sql`](supabase/install.sql) 全部內容並執行。
3. **建第一位管理者**：在 SQL Editor 執行下面這行（換成你自己的帳號、名字、密碼）：
   ```sql
   select public.cv_setup_admin('teacher@example.com', '王老師', '至少8個字的密碼');
   ```
4. **複製網站**：在這個 repo 按 **Use this template → Create a new repository**，建立你自己的 **public** repo。
5. **連上資料庫**：在 Supabase 按上方 **Connect**，複製 Project URL 和 Publishable key，填進你 repo 裡的 [`config.js`](config.js)。
6. **開網站**：到你 repo 的 **Settings → Pages**，Source 選 **Deploy from a branch**，Branch 選 `main`、`/ (root)`，按 Save。
7. 一兩分鐘後開啟 `https://你的帳號.github.io/你的repo名稱/teacher.html`，用第 3 步的帳號登入。

學生頁是 `…/`（index.html），老師開課後畫面會顯示 QR code，學生不用自己打網址。

## 檔案

```
index.html          學生頁（手機）
teacher.html        老師主控台、投影畫面、回顧
manual.html / .md   使用手冊
config.js           ★ 唯一要改的檔案：Supabase 網址與 Publishable key
vendor/             Markdown 轉換與 HTML 消毒（marked、DOMPurify）
samples/            範例題組，可在「題組範本 → 匯入範本檔」讀入
supabase/
  install.sql       全新安裝用（= migrations 全部合併）
  migrations/       001～011，從舊版升級時只跑新的檔案
  verify.sql        安裝檢查
scripts/build_install.sh   開發者改版後重新產生 install.sql
```

## 安全設計

- 所有資料表都開 RLS，網頁（anon）**不能直接讀寫任何資料表**，只能呼叫 `security definer` 資料庫函式，每個函式自己檢查身分。
- 老師密碼用 bcrypt 雜湊；輸錯 5 次鎖 15 分鐘；登入後拿到 90 天通行證。
- 學生不用帳號，只看得到自己的答案；同一裝置每題一票，可以改。
- `config.js` 裡的 Publishable key 本來就是公開的。**不要**把 secret key、service_role key 或資料庫密碼放進 repo。

## 費用與限制

- Supabase 免費方案：500 MB 資料庫，一般課堂用量遠低於上限。**連續一週沒有任何使用會自動暫停**，到 Supabase 後台按 Restore 就能恢復；上課前一天記得打開老師頁確認。
- GitHub Pages 免費方案需要 repo 是 public。

## 授權

- 程式碼：[PolyForm Noncommercial License 1.0.0](LICENSE.md)。學校、教師、學生、研究與公益團體可以自由使用、修改、自架、分享。
- 使用手冊與文件：[CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/deed.zh-hant)。
- 商業用途（收費平台、企業內訓產品等）需要另外取得授權。
- 第三方元件：`vendor/marked`（MIT）、`vendor/purify`（Apache-2.0 或 MPL-2.0）。老師頁執行時會從 cdnjs 載入 qrcodejs（MIT）、匯入名單時載入 SheetJS（Apache-2.0）與 pdf.js（Apache-2.0）。

---

**English summary.** ClassVote is a no-build classroom response system: students scan a QR code and answer on their phones (vote, camps, matrix, estimate, handout, word cloud); teachers see live results and randomly pick students to speak. It is static HTML on GitHub Pages plus a free Supabase database. Run `supabase/install.sql` in the Supabase SQL Editor, create the first admin with `cv_setup_admin`, put your project URL and publishable key in `config.js`, and enable GitHub Pages. AI agents: follow [AGENTS.md](AGENTS.md). License: PolyForm Noncommercial 1.0.0 (code), CC BY-NC 4.0 (docs). The UI is in Traditional Chinese.
