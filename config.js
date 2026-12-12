// ============================================================
// ★ 只要改這兩行：換成你自己的 Supabase 專案網址與 Publishable key
//   在 Supabase 後台按上方的「Connect」，或到 Project Settings → API Keys 可以找到。
//   Publishable key（sb_publishable_ 開頭）本來就是公開金鑰，可以放在網頁裡；
//   資料安全靠資料庫函式把關。千萬不要放 secret key（sb_secret_ 開頭）或 service_role key。
// ============================================================
window.CV_CONFIG = {
  url: 'https://udjvsjheqpqbowxvzvdi.supabase.co',
  key: 'sb_publishable_yUDfCXwxRHRkjT0ZBgDQ7A_76opj5Bc',
};

// 還沒設定時，在每一頁頂端顯示提醒
window.CV_CONFIGURED = !/YOUR-PROJECT-REF|YOUR-KEY/.test(window.CV_CONFIG.url + window.CV_CONFIG.key);
if (!window.CV_CONFIGURED) {
  document.addEventListener('DOMContentLoaded', function () {
    var d = document.createElement('div');
    d.setAttribute('role', 'alert');
    d.style.cssText = 'position:sticky;top:0;z-index:9999;background:#fff3cd;color:#664d03;border-bottom:1px solid #e6c35c;padding:10px 16px;font:15px/1.5 system-ui,sans-serif;text-align:center';
    d.textContent = '尚未設定資料庫：請打開 config.js，填入你自己的 Supabase 專案網址與 Publishable key（說明見 README）。';
    document.body.insertBefore(d, document.body.firstChild);
  });
}

// 目前版本（改版時一起改，使用手冊頁頂端也會顯示）
window.CV_VERSION = 'v11.1';

// 呼叫資料庫函式（PostgREST RPC）
window.cvRpc = async function (fn, args) {
  if (!window.CV_CONFIGURED) throw new Error('尚未設定資料庫（config.js）');
  const res = await fetch(`${CV_CONFIG.url}/rest/v1/rpc/${fn}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', apikey: CV_CONFIG.key },
    body: JSON.stringify(args || {}),
  });
  const text = await res.text();
  const data = text ? JSON.parse(text) : null;
  if (!res.ok) {
    const err = new Error((data && data.message) || `HTTP ${res.status}`);
    err.status = res.status;
    throw err;
  }
  return data;
};

window.cvEsc = function (s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
};

// 講義頁：Markdown 轉成安全的 HTML（需先載入 vendor/marked 與 vendor/purify）
window.cvMd = function (src) {
  if (!src) return '';
  if (!window.marked || !window.DOMPurify) return '<pre style="white-space:pre-wrap">' + cvEsc(src) + '</pre>';
  const html = marked.parse(String(src), { gfm: true, breaks: true });
  const clean = DOMPurify.sanitize(html, { ADD_ATTR: ['target'] });
  const box = document.createElement('div');
  box.innerHTML = clean;
  box.querySelectorAll('a[href]').forEach((a) => { a.target = '_blank'; a.rel = 'noopener'; });
  return box.innerHTML;
};

// 文字雲：統計每個關鍵字被幾個人寫到
window.cvWordCounts = function (votes) {
  const m = new Map();
  (votes || []).forEach((v) => ((v.answers && v.answers.words) || []).forEach((w) => {
    if (!w) return;
    const e = m.get(w) || { word: w, n: 0, names: [] };
    e.n += 1; e.names.push(v.name);
    m.set(w, e);
  }));
  return [...m.values()].sort((a, b) => b.n - a.n || a.word.localeCompare(b.word, 'zh-Hant'));
};
