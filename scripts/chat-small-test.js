// chat.js 兩個小地方：時間進位（119.6 秒不能顯示「1 分 60 秒」）、TodoWrite 的 todos 不是陣列時卡片照樣要出現。
// 用法：node scripts/chat-small-test.js
const fs = require('fs'), path = require('path'), assert = require('assert');
const src = fs.readFileSync(path.join(__dirname, '../Resources/chat/chat.js'), 'utf8');
const L = (s, ...v) => (Array.isArray(s) ? s.reduce((a, x, i) => a + x + (i < v.length ? v[i] : ''), '') : s);
const dur = src.match(/const fmtDur = ([\s\S]*?\n  });?\n/)[1];
const fmtDur = eval('(' + dur.replace(/;$/, '') + ')');
const todo = src.match(/case 'TodoWrite': \{\n([\s\S]*?)\n        \}\n/)[1];
const card = new Function('L', todo);
let bad = 0;
const check = (name, f) => { try { f(); console.log('PASS', name); } catch (e) { bad++; console.log('FAIL', name, '→', e.message.split('\n')[0]); } };
check('119.6 秒', () => assert.equal(fmtDur(119600), '2 分 0 秒'));
check('59.7 秒', () => assert.equal(fmtDur(59700), '1 分 0 秒'));
check('照舊的寫法', () => assert.deepEqual([1234, 45000, 61000, 125400].map(fmtDur), ['1.2 秒', '45 秒', '1 分 1 秒', '2 分 5 秒']));
check('todos 是字串', () => assert.equal(card.call({ input: { todos: '[{"status":"completed"}]' } }, L).meta, ''));
check('todos 是陣列', () => assert.equal(card.call({ input: { todos: [{ status: 'completed' }, null, {}] } }, L).meta, '完成 1/3'));
process.exit(bad ? 1 : 0);
