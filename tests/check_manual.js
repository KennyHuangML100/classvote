// 使用手冊檢查：題型名稱、主控台主要按鈕、問號按鈕的錨點，都要在 manual.md 出現；版本號要一致。
// 用法：node check_manual.js <share/classvote 資料夾>
const fs = require('fs'), path = require('path');
const dir = process.argv[2] || '.';
const th = fs.readFileSync(path.join(dir, 'teacher.html'), 'utf8');
const md = fs.readFileSync(path.join(dir, 'manual.md'), 'utf8');
const cfg = fs.readFileSync(path.join(dir, 'config.js'), 'utf8');
const fails = [];
const kshort = /const KSHORT = (\{[^}]*\})/.exec(th);
Object.values(eval('(' + kshort[1] + ')')).forEach(k => { if (!md.includes(k)) fails.push('題型沒寫進手冊：' + k); });
['開投影畫面','大 QR code','截止作答','只在這台偷看','作答中也即時公布結果','以學生視角預覽','學生名單與出席','編輯題組','換題組（QR code 不變）',
 '回顧與匯出','合併同名學員','結束課堂','公布答案','未作答','另存為範本','分享給所有老師','複製成我的範本','匯入 .md 檔','新增老師','重設密碼','停用','更改密碼','登出我所有的裝置','全部重新分派']
  .forEach(b => { if (!th.includes(b)) fails.push('按鈕已不在介面（請更新檢查清單）：' + b); else if (!md.includes(b)) fails.push('按鈕沒寫進手冊：' + b); });
const anchors = new Set([...th.matchAll(/help\('([a-z0-9-]+)'/g), ...th.matchAll(/manual\.html#([a-z0-9-]+)/g)].map(m => m[1]));
anchors.forEach(a => { if (!md.includes('{#' + a + '}')) fails.push('問號連到不存在的段落：#' + a); });
const ver = /CV_VERSION = '([^']+)'/.exec(cfg)[1];
if (!new RegExp('\\|\\s*' + ver + '\\s*\\|').test(md)) fails.push('版本紀錄沒有 ' + ver);
if (fails.length) { console.log('FAIL\n' + fails.join('\n')); process.exit(1); }
console.log('PASS 使用手冊檢查（題型 ' + Object.keys(eval('(' + kshort[1] + ')')).length + '、錨點 ' + anchors.size + '、版本 ' + ver + '）');
