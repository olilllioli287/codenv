#!/usr/bin/env node
/**
 * 聊天室思考區塊顯示／隱藏開關（b-think）純邏輯與契約檢查：
 * 1. chat.js 啟動預設加上 html.hide-thinking；wb.setTheme({ showThinking }) 與 wb.setShowThinking 即時切換 class，
 *    未帶 showThinking 的 setTheme 呼叫維持現狀。
 * 2. 紀錄與 DOM 完整保留：有文字的思考區塊（.think.think-inline）、無文字的思考小標（Thinking…／Thought）與
 *    redacted_thinking 都在 DOM 中，不刪內容；正式回覆（.md）與多步驟工具組（Ran 2 shell commands）正常存在。
 * 3. index.html 預設帶 class="hide-thinking"，避免初始載入閃一下灰字。
 * 4. chat.css 規則完整涵蓋隱藏 .think、無工具 .grp、僅含思考的 .turn.assistant 與間距重設，且不含無效的巢狀 :has()。
 *
 * 用法：node scripts/exam/think-visibility-logic.mjs [worktree 根目錄]
 */

import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const dom = require('./dom.cjs');

const root = path.resolve(process.argv[2] || process.cwd());
const chatDir = path.join(root, 'Resources/chat');

let total = 0;
let failed = 0;
function check(label, fn) {
  total++;
  try {
    fn();
    console.log(`PASS：${label}`);
  } catch (err) {
    failed++;
    console.log(`FAIL：${label}｜${err && err.message ? err.message : String(err)}`);
  }
}

const { wb, document, flushFrames } = dom(chatDir);

// dom.cjs 只提供最小 Element；補齊測試需要的標準 DOM 方法，讓 ToolCard.setInput 與 ThinkBlock.promote 都能跑完整路徑
const ElemProto = Object.getPrototypeOf(document.body);
if (!ElemProto.replaceWith) {
  ElemProto.replaceWith = function (...nodes) {
    const p = this.parentElement;
    if (!p) return;
    for (const n of nodes) p.insertBefore(n, this);
    this.remove();
  };
}
if (!ElemProto.after) {
  ElemProto.after = function (...nodes) {
    const p = this.parentElement;
    if (!p) return;
    const idx = p.children.indexOf(this);
    const next = idx >= 0 ? p.children[idx + 1] || null : null;
    for (const n of nodes) {
      if (next) p.insertBefore(n, next);
      else p.appendChild(n);
    }
  };
}
if (!ElemProto.prepend) {
  ElemProto.prepend = function (...nodes) {
    const first = this.children[0] || null;
    for (const n of nodes) {
      if (first) this.insertBefore(n, first);
      else this.appendChild(n);
    }
  };
}
if (!ElemProto.append) {
  ElemProto.append = function (...nodes) {
    for (const n of nodes) this.appendChild(typeof n === 'string' ? document.createTextNode(n) : n);
  };
}

check('啟動時預設隱藏思考（html.hide-thinking）', () => {
  assert.equal(document.documentElement.classList.contains('hide-thinking'), true);
});

check('setTheme({ showThinking }) 與 setShowThinking 即時切換 class', () => {
  wb.setTheme({ dark: true, showThinking: true });
  assert.equal(document.documentElement.classList.contains('hide-thinking'), false);

  // 未傳 showThinking 的 setTheme（例如只切深淺色）不應覆蓋既有顯示狀態
  wb.setTheme({ dark: false });
  assert.equal(document.documentElement.classList.contains('hide-thinking'), false);

  wb.setTheme({ dark: true, showThinking: false });
  assert.equal(document.documentElement.classList.contains('hide-thinking'), true);

  wb.setShowThinking(true);
  assert.equal(document.documentElement.classList.contains('hide-thinking'), false);

  wb.setShowThinking(false);
  assert.equal(document.documentElement.classList.contains('hide-thinking'), true);
});

check('歷史載入保留 think-inline 內容、工具組（Ran 2 shell commands）與正式回覆', () => {
  wb.history([
    { type: 'user', uuid: 'u1', message: { role: 'user', content: '請跑兩個指令並回答' } },
    {
      type: 'assistant',
      message: {
        id: 'm1',
        role: 'assistant',
        content: [
          { type: 'thinking', thinking: '這是一段灰色的思考中的說明內容。' },
          { type: 'tool_use', id: 't1', name: 'Bash', input: { command: 'echo 1' } },
          { type: 'tool_use', id: 't2', name: 'Bash', input: { command: 'echo 2' } },
        ],
      },
    },
    {
      type: 'user',
      message: {
        role: 'user',
        content: [
          { type: 'tool_result', tool_use_id: 't1', content: '1' },
          { type: 'tool_result', tool_use_id: 't2', content: '2' },
        ],
      },
    },
    {
      type: 'assistant',
      message: {
        id: 'm2',
        role: 'assistant',
        stop_reason: 'end_turn',
        content: [{ type: 'text', text: '這是白字正式回覆。' }],
      },
    },
  ]);
  flushFrames();

  const inlineThinks = document.querySelectorAll('.think.think-inline');
  assert.equal(inlineThinks.length, 1, '應保留 1 個 think-inline 區塊（不刪除內容）');
  assert.ok(inlineThinks[0].textContent.includes('思考中的說明'), '保留思考標題');
  assert.ok(inlineThinks[0].textContent.includes('這是一段灰色的思考中的說明內容。'), '保留思考內文');

  const groupSum = document.body.querySelector('.grp-sum');
  assert.ok(groupSum, '多步驟工具組摘要列應存在');
  assert.equal(groupSum.textContent, 'Ran 2 shell commands');

  const md = document.body.querySelector('.turn.assistant .md');
  assert.ok(md && md.textContent.includes('這是白字正式回覆。'), '正式回覆應存在');
  assert.equal(document.documentElement.classList.contains('hide-thinking'), true, '載入歷史不改變隱藏狀態');
});

check('即時串流空思考／redacted_thinking／promote 升格與工具列互不干擾，且切換開關即時生效', () => {
  wb.event({ type: 'stream_event', api_message_id: 'live1', event: { type: 'message_start', message: { id: 'live1' } } });
  wb.event({ type: 'stream_event', api_message_id: 'live1', event: { type: 'content_block_start', index: 0, content_block: { type: 'thinking', thinking: '' } } });
  wb.event({ type: 'stream_event', api_message_id: 'live1', event: { type: 'content_block_stop', index: 0 } });
  wb.event({ type: 'stream_event', api_message_id: 'live1', event: { type: 'content_block_start', index: 1, content_block: { type: 'redacted_thinking' } } });
  wb.event({ type: 'stream_event', api_message_id: 'live1', event: { type: 'content_block_stop', index: 1 } });
  wb.event({ type: 'stream_event', api_message_id: 'live1', event: { type: 'content_block_start', index: 2, content_block: { type: 'thinking', thinking: '' } } });
  wb.event({ type: 'stream_event', api_message_id: 'live1', event: { type: 'content_block_delta', index: 2, delta: { type: 'thinking_delta', thinking: '串流中升格的思考說明' } } });
  wb.event({ type: 'stream_event', api_message_id: 'live1', event: { type: 'content_block_stop', index: 2 } });
  wb.event({
    type: 'assistant',
    message: {
      id: 'live1',
      role: 'assistant',
      content: [
        { type: 'tool_use', id: 'lt1', name: 'Bash', input: { command: 'pwd' } },
        { type: 'tool_use', id: 'lt2', name: 'Bash', input: { command: 'ls' } },
      ],
    },
  });
  wb.event({
    type: 'user',
    message: {
      role: 'user',
      content: [
        { type: 'tool_result', tool_use_id: 'lt1', content: '/tmp' },
        { type: 'tool_result', tool_use_id: 'lt2', content: 'a.txt' },
      ],
    },
  });
  wb.event({
    type: 'assistant',
    message: {
      id: 'live2',
      role: 'assistant',
      content: [{ type: 'text', text: '即時正式回覆。' }],
    },
  });
  wb.event({ type: 'result', subtype: 'success', is_error: false });
  flushFrames();

  const allThinks = document.querySelectorAll('.think');
  assert.ok(allThinks.length >= 4, '包含歷史 inline、即時升格 inline、空思考與 redacted_thinking');
  const promoted = document.querySelectorAll('.think.think-inline').find((n) => n.textContent.includes('串流中升格的思考說明'));
  assert.ok(promoted, '串流 thinking_delta 應正常升格為 .think.think-inline 並保留文字');

  const groupSums = document.querySelectorAll('.grp-sum').map((n) => n.textContent);
  assert.equal(groupSums.filter((s) => s === 'Ran 2 shell commands').length, 2, '歷史與即時的工具組皆維持 Ran 2 shell commands');

  // 切換開啟再關閉
  wb.setShowThinking(true);
  assert.equal(document.documentElement.classList.contains('hide-thinking'), false);
  wb.setShowThinking(false);
  assert.equal(document.documentElement.classList.contains('hide-thinking'), true);
});

check('index.html 與 chat.css 隱藏規則契約與無巢狀 :has()', () => {
  const html = fs.readFileSync(path.join(chatDir, 'index.html'), 'utf8');
  assert.match(html, /<html\b[^>]*\bclass="[^"]*\bhide-thinking\b[^"]*"/, 'index.html 預設應帶 hide-thinking class');

  const css = fs.readFileSync(path.join(chatDir, 'chat.css'), 'utf8');
  assert.ok(css.includes(':root.hide-thinking .think { display: none; }'), '缺少隱藏 .think 規則');
  assert.ok(css.includes(':root.hide-thinking .grp:not(:has(.tool)) { display: none; }'), '缺少隱藏無工具 .grp 規則');
  assert.ok(css.includes(':root.hide-thinking .turn.assistant:not(:has(> :not(.think):not(.grp), > .grp .tool)) { display: none; }'), '缺少隱藏純思考回合規則');
  assert.ok(css.includes(':root.hide-thinking .grp-list > .tool { margin-top: 0; }'), '缺少工具組首項間距重設');
  assert.ok(css.includes(':root.hide-thinking .turn.assistant > .grp:has(.tool) ~ * { margin-top: 10px; }'), '缺少可見區塊間距重設');

  // 檢查沒有任何無效的巢狀 :has(...:has(...))
  const hasRe = /:has\(/g;
  let m;
  while ((m = hasRe.exec(css)) !== null) {
    let depth = 1;
    let i = m.index + m[0].length;
    while (i < css.length && depth > 0) {
      if (css[i] === '(') depth++;
      else if (css[i] === ')') depth--;
      i++;
    }
    const inner = css.slice(m.index + m[0].length, i - 1);
    assert.equal(inner.includes(':has('), false, `CSS 不可含巢狀 :has()：${inner}`);
  }
});

console.log(`摘要：think-visibility-logic 共 ${total} 項斷言，失敗 ${failed} 項`);
process.exit(failed ? 1 : 0);
