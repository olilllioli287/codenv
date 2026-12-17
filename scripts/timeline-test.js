#!/usr/bin/env node
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const base = path.join(__dirname, '..', 'Resources', 'chat');
const Q = require(path.join(base, 'quote.js'));

class Element {
  constructor(tag) {
    this.tagName = tag.toUpperCase(); this.nodeType = 1; this.children = []; this.parentElement = null;
    if (this.tagName === 'TEMPLATE') this.content = new Element('fragment');
    this.dataset = {}; this.attrs = {}; this.listeners = {}; this.style = { setProperty() {}, removeProperty() {} };
    this.className = ''; this._text = ''; this.hidden = false; this.scrollTop = 0; this.scrollHeight = 4000; this.clientHeight = 500;
    this.offsetHeight = 100;
    this.classList = {
      contains: (c) => this.className.split(/\s+/).includes(c),
      add: (...cs) => { this.className = [...new Set([...this.className.split(/\s+/).filter(Boolean), ...cs])].join(' '); },
      remove: (...cs) => { this.className = this.className.split(/\s+/).filter((c) => !cs.includes(c)).join(' '); },
      toggle: (c, on) => { on = on ?? !this.classList.contains(c); on ? this.classList.add(c) : this.classList.remove(c); return on; }
    };
  }
  appendChild(child) { child.remove(); this.children.push(child); child.parentElement = this; return child; }
  insertBefore(child, before) { child.remove(); const i = this.children.indexOf(before); this.children.splice(i < 0 ? this.children.length : i, 0, child); child.parentElement = this; return child; }
  remove() { if (this.parentElement) this.parentElement.children.splice(this.parentElement.children.indexOf(this), 1); this.parentElement = null; }
  replaceChildren(...children) { for (const c of [...this.children]) c.remove(); this._text = ''; children.forEach((c) => this.appendChild(c)); }
  set textContent(text) { this.replaceChildren(); this._text = String(text); }
  get textContent() { return this._text + this.children.map((c) => c.textContent).join(''); }
  set innerHTML(text) {
    if (this.tagName === 'TEMPLATE' && this.content) {
      const p = new Element('p'); p._text = String(text);
      this.content.replaceChildren(p); return;
    }
    this.replaceChildren(); this._text = String(text);
  }
  get innerHTML() { return this._text; }
  get childNodes() { return this.children; }
  get firstChild() { return this.children[0] || null; }
  get lastElementChild() { return this.children.at(-1) || null; }
  get nextSibling() { if (!this.parentElement) return null; const i = this.parentElement.children.indexOf(this); return i >= 0 ? this.parentElement.children[i + 1] || null : null; }
  get isConnected() { return this === document.body || !!this.parentElement?.isConnected; }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  getAttribute(k) { return this.attrs[k] ?? null; }
  addEventListener(k, fn) { (this.listeners[k] ||= []).push(fn); }
  matches(part) {
    if (part === '*') return true;
    const tag = part.match(/^[a-z]+/i);
    if (tag && this.tagName !== tag[0].toUpperCase()) return false;
    for (const c of part.matchAll(/\.([\w-]+)/g)) if (!this.classList.contains(c[1])) return false;
    for (const a of part.matchAll(/\[([\w-]+)\]/g)) if (a[1] === 'data-qid' && !this.dataset.qid) return false;
    return true;
  }
  matchesSelector(selector) {
    return selector.split(',').some((sel) => {
      const parts = sel.trim().split(/\s+/); let cur = this;
      if (!cur.matches(parts.pop())) return false;
      while (parts.length) {
        const p = parts.pop();
        if (p === '>') { cur = cur.parentElement; const parent = parts.pop(); if (!cur?.matches(parent)) return false; }
        else { cur = cur.parentElement; while (cur && !cur.matches(p)) cur = cur.parentElement; if (!cur) return false; }
      }
      return true;
    });
  }
  closest(selector) { for (let cur = this; cur; cur = cur.parentElement) if (cur.matchesSelector(selector)) return cur; return null; }
  querySelectorAll(selector) {
    const all = [];
    const visit = (e) => { for (const c of e.children) { all.push(c); visit(c); } };
    visit(this);
    return all.filter((e) => selector.split(',').some((sel) => {
      const parts = sel.trim().split(/\s+/); let cur = e;
      if (!cur.matches(parts.pop())) return false;
      while (parts.length) {
        const p = parts.pop();
        if (p === '>') { cur = cur.parentElement; const parent = parts.pop(); if (parent === ':scope') { if (cur !== this) return false; } else if (!cur?.matches(parent)) return false; }
        else { cur = cur.parentElement; while (cur && !cur.matches(p)) cur = cur.parentElement; if (!cur) return false; }
      }
      return true;
    }));
  }
  querySelector(s) { return this.querySelectorAll(s)[0] || null; }
  contains(e) { return e === this || this.children.some((c) => c.contains(e)); }
}

const document = {
  body: new Element('body'), documentElement: new Element('html'), readyState: 'complete',
  activeElement: null, visibilityState: 'visible', listeners: {}, hasFocus() { return false; },
  addEventListener(k, fn) { (this.listeners[k] ||= []).push(fn); },
  createElement: (tag) => new Element(tag), createTextNode: (t) => { const e = new Element('text'); e.textContent = t; return e; },
  querySelectorAll(s) { return this.body.querySelectorAll(s); }, getElementById() { return null; }, createTreeWalker() { return { nextNode() { return null; } }; }
};
const messages = [];
const rafQueue = [];
const timers = new Map();
let nextTimerId = 1;
const flushRaf = () => { while (rafQueue.length) rafQueue.shift()(); };
const flushTimers = () => { for (const [id, fn] of [...timers.entries()]) { timers.delete(id); fn(); } };
const winListeners = {};
const scrollToCalls = [];
const roCallbacks = [];
let fakeNow = 1_700_000_000_000;
class FakeDate extends Date {
  static now() { return fakeNow; }
}
let segmenterConstructs = 0;
const segmentCalls = [];
const RealSegmenter = Intl.Segmenter;
const SpyIntl = Object.create(Intl);
SpyIntl.Segmenter = function (...args) {
  segmenterConstructs++;
  const real = new RealSegmenter(...args);
  return {
    segment(str) {
      segmentCalls.push(String(str).length);
      return real.segment(str);
    }
  };
};
const fireWin = (name, evt) => { for (const fn of winListeners[name] || []) fn(evt); };
const fireResize = () => { for (const cb of roCallbacks) cb(); };
const window = {
  cdvQuote: Q,
  requestAnimationFrame: (fn) => { rafQueue.push(fn); return rafQueue.length; },
  addEventListener(k, fn) { (winListeners[k] ||= []).push(fn); },
  scrollTo(opts) {
    scrollToCalls.push(opts);
    document.documentElement.scrollTop = Math.min(document.documentElement.scrollHeight - document.documentElement.clientHeight, opts.top);
  },
  innerHeight: 500, isSecureContext: true, matchMedia: () => ({ matches: true }),
  webkit: { messageHandlers: { wb: { postMessage: (m) => messages.push(m) } } }
};
const context = {
  addEventListener(k, fn) { (winListeners[k] ||= []).push(fn); },
  window, document, console, queueMicrotask, Date: FakeDate, Intl: SpyIntl,
  setTimeout(fn) { const id = nextTimerId++; timers.set(id, fn); return id; },
  clearTimeout(id) { timers.delete(id); },
  setInterval() { return 1; }, clearInterval() {},
  IntersectionObserver: class { observe() {} unobserve() {} },
  ResizeObserver: class { constructor(cb) { roCallbacks.push(cb); } observe() {} },
  MutationObserver: class { observe() {} disconnect() {} },
  NodeFilter: { SHOW_TEXT: 4, FILTER_REJECT: 2, FILTER_ACCEPT: 1 },
  marked: require(path.join(base, 'vendor/marked.umd.js')),
  performance: { now: () => 0 },
  navigator: { clipboard: { writeText: () => Promise.resolve() } }
};
vm.runInNewContext(fs.readFileSync(path.join(base, 'chat.js'), 'utf8'), context);
const wb = window.wb;
const lastTimeline = () => messages.filter((m) => m.type === 'timeline').at(-1);

// 1. 載入 32 則含工具呼叫、! 指令、系統提示、無時間戳舊使用者、內部標記的歷史
const recs = [
  { type: 'wbDivider', text: '換模型分隔線' },
  { type: 'wbBang', rec: { id: 'b1', cmd: 'ls', status: 'done', code: 0, segs: [] } },
  { type: 'user', uuid: 'u-1', message: { content: '<bash-input>ls</bash-input><bash-stdout>ok</bash-stdout>第一則問題\n\n〔codenv 程式碼區〕foo.swift' } },
  { type: 'assistant', uuid: 'a-1', timestamp: '2026-12-14T01:00:00.000Z', message: { id: 'm-1', content: [{ type: 'tool_use', id: 't1', name: 'Bash', input: { command: 'ls' } }] } },
  { type: 'user', uuid: 'tr-1', message: { content: [{ type: 'tool_result', tool_use_id: 't1', content: 'done' }] } },
  { type: 'user', message: { content: '重複文字' } },
  { type: 'user', message: { content: '重複文字' } },
];
for (let i = 0; i < 14; i++) {
  recs.push({ type: 'user', uuid: `u-loop-${i}`, timestamp: '2026-12-14T01:05:00.000Z', message: { content: `第 ${i + 1} 問：` + '很長的內容'.repeat(15) } });
  recs.push({ type: 'assistant', uuid: `a-loop-${i}`, replyTimeLabel: `早上 9:${String(10 + i).padStart(2, '0')}`, message: { id: `m-loop-${i}`, content: [{ type: 'text', text: `第 ${i + 1} 答` }] } });
}
wb.history(recs);
wb.moreAbove();

const tl1 = lastTimeline();
assert.equal(tl1.items.length, 32);
assert.equal(tl1.hasMore, true);
assert.equal(tl1.items[0].role, 'user');
assert.equal(tl1.items[0].preview, '第一則問題');
assert.equal(tl1.items[0].time, '');
assert.equal(tl1.items[1].role, 'assistant');
assert.equal(tl1.items[1].preview, '（執行工具）');
assert.notEqual(tl1.items[1].time, '');
assert.notEqual(tl1.items[2].id, tl1.items[3].id);
assert.equal(Array.from(tl1.items[4].preview).length, 40);
assert.ok(tl1.items[4].preview.endsWith('…'));
assert.equal(tl1.activeId, tl1.items.at(-1).id);

// 2. prepend 更早訊息：變長、既有 id 保留、hasMore 轉 false
const oldFirstId = tl1.items[0].id;
wb.historyPrepend([
  { type: 'user', uuid: 'u-older-0', message: { content: '最早的第一則' } },
  { type: 'assistant', uuid: 'a-older-0', message: { id: 'm-older-0', content: [{ type: 'text', text: '最早回覆' }] } }
], false);
const tl2 = lastTimeline();
assert.equal(tl2.items.length, 34);
assert.equal(tl2.hasMore, false);
assert.equal(tl2.items[0].preview, '最早的第一則');
assert.equal(tl2.items[2].id, oldFirstId);
assert.equal(tl2.change, 'prepend');

// 3. 即時送出使用者訊息補時間、撤回後數量減少
wb.localUser({ uuid: 'u-live', text: '即時送出' });
const tl3 = lastTimeline();
assert.equal(tl3.items.length, 35);
assert.equal(tl3.items.at(-1).preview, '即時送出');
assert.ok(tl3.items.at(-1).time.length > 0);
wb.unsend('u-live');
assert.equal(lastTimeline().items.length, 34);

// 4. 點刻度：解除自動貼底、捲到頂端下約 30px、加 quote-flash、更新 activeId、觸發 raf 二次校正
const firstId = lastTimeline().items[0].id;
const midId = lastTimeline().items[10].id;
const lastId = lastTimeline().items.at(-1).id;
assert.equal(wb.scrollToTurn(midId), true);
flushRaf();
const midTurn = document.querySelectorAll('.turn').find((t) => t.dataset.tlid === midId);
assert.equal(midTurn.classList.contains('quote-flash'), true);
assert.equal(document.documentElement.scrollTop, 970);
assert.equal(messages.filter((m) => m.type === 'timelineActive').at(-1).activeId, midId);

assert.equal(wb.scrollToTurn(firstId), true);
flushRaf();
assert.equal(document.documentElement.scrollTop, 0);
assert.equal(messages.filter((m) => m.type === 'timelineActive').at(-1).activeId, firstId);

// 5. 捲動中間位置：只在回合改變時回報 timelineActive
const activeBefore = messages.filter((m) => m.type === 'timelineActive').length;
document.documentElement.scrollTop = 510;
for (const fn of winListeners.scroll || []) fn();
flushTimers();
const activeAfter1 = messages.filter((m) => m.type === 'timelineActive');
assert.equal(activeAfter1.length, activeBefore + 1);
assert.equal(activeAfter1.at(-1).activeId, lastTimeline().items[5].id);
// 同一個回合微調捲動不重複送 IPC
document.documentElement.scrollTop = 520;
for (const fn of winListeners.scroll || []) fn();
flushTimers();
assert.equal(messages.filter((m) => m.type === 'timelineActive').length, activeBefore + 1);

// 6. 點最後一條：走 jumpToBottom，activeId 回到最後一條
scrollToCalls.length = 0;
assert.equal(wb.scrollToTurn(lastId), true);
assert.equal(scrollToCalls.length, 1);
assert.equal(messages.filter((m) => m.type === 'timelineActive').at(-1).activeId, lastId);

// 7. 審查第 1 項：點靠近底部的非末條刻度（下方不足一個畫面、捲動被限制在底部）仍維持解除貼底，新內容不可把畫面拉走
{
  const items = lastTimeline().items;
  const secondLastId = items.at(-2).id;
  document.documentElement.clientHeight = 500;
  document.documentElement.scrollHeight = 3500; // maxTop = 3000，倒數第二條在 3200 → 被夾在底部 (d = 0)
  document.documentElement.scrollTop = 3000;
  assert.equal(wb.scrollToTurn(secondLastId), true);
  flushRaf();
  assert.equal(document.documentElement.scrollTop, 3000);
  // 模擬瀏覽器在 scrollTop 被夾在底部後送出的 scroll 事件
  fireWin('scroll');
  assert.equal(messages.filter((m) => m.type === 'timelineActive').at(-1).activeId, secondLastId);
  // 過了 400ms 視窗（userScrolled() 為 false），新串流內容把 scrollHeight 撐高
  fakeNow += 1000;
  document.documentElement.scrollHeight = 4100;
  wb.event({ type: 'stream_event', event: { type: 'message_start', message: { id: 'm-hold-1' } } });
  wb.event({ type: 'stream_event', event: { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } } });
  wb.event({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '串流新增內容' } } });
  fireResize();
  flushRaf();
  flushTimers();
  assert.equal(document.documentElement.scrollTop, 3000, '點靠近底部的非末條後，新內容不可拉回底部');

  // 使用者自己往下捲到底後，恢復自動貼底
  document.documentElement.scrollTop = 3600; // maxTop = 4100 - 500 = 3600
  fireWin('scroll');
  document.documentElement.scrollHeight = 4400;
  fireResize();
  assert.equal(document.documentElement.scrollTop, 3900, '使用者自己捲到底後應恢復貼底');

  // 未長出新內容時就鎖在底部，使用者滾輪往下也應恢復貼底
  const curItems = lastTimeline().items;
  const nearBottomId = curItems.at(-2).id;
  document.documentElement.scrollHeight = 3600;
  document.documentElement.scrollTop = 3100;
  assert.equal(wb.scrollToTurn(nearBottomId), true);
  flushRaf();
  fireWin('scroll');
  fakeNow += 1000;
  fireWin('wheel', { deltaY: 20 });
  document.documentElement.scrollHeight = 4200;
  fireResize();
  assert.equal(document.documentElement.scrollTop, 3700, '使用者滾輪往下應解除鎖定並恢復貼底');

  // 點最後一條同樣恢復自動貼底
  const latestItems = lastTimeline().items;
  document.documentElement.scrollHeight = 3600;
  document.documentElement.scrollTop = 3100;
  assert.equal(wb.scrollToTurn(latestItems.at(-2).id), true);
  flushRaf();
  fireWin('scroll');
  fakeNow += 1000;
  assert.equal(wb.scrollToTurn(latestItems.at(-1).id), true);
  flushTimers();
  document.documentElement.scrollHeight = 4300;
  fireResize();
  assert.equal(document.documentElement.scrollTop, 3800, '點最後一條後應恢復貼底');
}

// 8. 附帶修正：點刻度後 500ms 內自動捲動不觸發 loadOlder，但使用者滾輪／觸控往上捲立刻解除抑制並載入
{
  wb.moreAbove();
  const curFirstId = lastTimeline().items[0].id;
  const loadOlderCount = () => messages.filter((m) => m.type === 'loadOlder').length;

  const before = loadOlderCount();
  assert.equal(wb.scrollToTurn(curFirstId), true);
  flushRaf();
  assert.equal(document.documentElement.scrollTop, 0);
  // 100ms 內單純由程式捲動引發的 scroll 不得觸發自動續載
  fakeNow += 100;
  fireWin('scroll');
  assert.equal(loadOlderCount(), before, '點刻度後 500ms 內自動 scroll 應抑制 loadOlder');

  // 使用者滾輪往上（仍在 500ms 內）應立即解除抑制並送出 loadOlder
  fakeNow += 50;
  fireWin('wheel', { deltaY: -24 });
  assert.equal(loadOlderCount(), before + 1, '使用者滾輪往上不可被 500ms 抑制擋掉');

  // 還原 loadingOlder 後再測觸控往上捲
  wb.historyPrepend([], true);
  assert.equal(wb.scrollToTurn(curFirstId), true);
  flushRaf();
  fakeNow += 100;
  fireWin('touchmove');
  assert.equal(loadOlderCount(), before + 2, '使用者觸控往上不可被 500ms 抑制擋掉');
  wb.historyPrepend([], false);
}

// 9. 審查第 2 項：每個 .turn 預覽快取、字素切割先粗截再切、以及 setTimelineReporting 開關
{
  const bigRecs = [];
  for (let i = 0; i < 60; i++) {
    bigRecs.push({ type: 'user', uuid: `big-u-${i}`, message: { content: `問題${i}：` + '長'.repeat(3000) } });
    bigRecs.push({ type: 'assistant', uuid: `big-a-${i}`, message: { id: `big-m-${i}`, content: [{ type: 'text', text: `回覆${i}：` + '字'.repeat(3000) }] } });
  }
  segmentCalls.length = 0;
  wb.history(bigRecs);
  const bigTl = lastTimeline();
  assert.equal(bigTl.items.length, 120);
  assert.equal(segmenterConstructs, 1, 'Intl.Segmenter 應只建立一次並重用');
  assert.ok(segmentCalls.length > 0 && segmentCalls.every((len) => len <= 641), `字素切割前應先粗略截斷（實際最大長度=${Math.max(0, ...segmentCalls)}）`);
  assert.equal(Array.from(bigTl.items[0].preview).length, 40);
  assert.ok(bigTl.items[0].preview.endsWith('…'));

  // 串流新回合時，舊的 120 則回合不應重跑字素切割（只處理有變動的回合）
  segmentCalls.length = 0;
  wb.event({ type: 'stream_event', event: { type: 'message_start', message: { id: 'stream-cache-1' } } });
  wb.event({ type: 'stream_event', event: { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } } });
  wb.event({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '串流中的長回覆：' + '測'.repeat(50) } } });
  flushTimers();
  assert.equal(segmentCalls.length, 1, `串流中只應重算有變動的回合（實際呼叫 ${segmentCalls.length} 次）`);
  assert.equal(lastTimeline().items.length, 121);
  assert.ok(lastTimeline().items.at(-1).preview.startsWith('串流中的長回覆：'));

  // 複合 emoji（ZWJ 字素）邊界：40 個不截斷、41 個截成 39 + …
  const family = '👨‍👩‍👧‍👦';
  wb.localUser({ uuid: 'emoji-40', text: family.repeat(40) });
  assert.equal(lastTimeline().items.at(-1).preview, family.repeat(40));
  wb.localUser({ uuid: 'emoji-41', text: family.repeat(41) });
  assert.equal(lastTimeline().items.at(-1).preview, family.repeat(39) + '…');

  // 關閉回報時（時鐘分頁未開）不重算也不送 IPC；開啟後立刻同步最新清單
  wb.setTimelineReporting(false);
  const tlCountBefore = messages.filter((m) => m.type === 'timeline').length;
  const activeCountBefore = messages.filter((m) => m.type === 'timelineActive').length;
  segmentCalls.length = 0;
  wb.localUser({ uuid: 'off-u-1', text: '分頁關閉時送出的長訊息：' + '訊'.repeat(200) });
  wb.event({ type: 'stream_event', event: { type: 'message_start', message: { id: 'off-m-1' } } });
  wb.event({ type: 'stream_event', event: { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } } });
  wb.event({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '分頁關閉時的回覆：' + '答'.repeat(200) } } });
  fireWin('scroll');
  flushTimers();
  assert.equal(messages.filter((m) => m.type === 'timeline').length, tlCountBefore, '回報關閉時不應送出 timeline IPC');
  assert.equal(messages.filter((m) => m.type === 'timelineActive').length, activeCountBefore, '回報關閉時不應送出 timelineActive IPC');
  assert.equal(segmentCalls.length, 0, '回報關閉時不應執行字素切割');

  wb.setTimelineReporting(true);
  assert.equal(messages.filter((m) => m.type === 'timeline').length, tlCountBefore + 1, '開啟回報時應立即同步完整清單');
  const synced = lastTimeline();
  assert.equal(synced.items.length, 125);
  assert.ok(synced.items.at(-2).preview.startsWith('分頁關閉時送出的長訊息：'));
  assert.ok(synced.items.at(-1).preview.startsWith('分頁關閉時的回覆：'));
}

// 9b. 節流中（計時器還沒跑）就關閉回報：重開時要補送，不可停在舊清單
{
  // 先放一則使用者訊息，下一個串流回覆才會開新回合（連續回覆會併成同一回合）
  wb.localUser({ uuid: 'pending-off-u', text: '先問一句' });
  flushTimers();
  const before = lastTimeline().items.length;
  wb.event({ type: 'stream_event', event: { type: 'message_start', message: { id: 'pending-off-m' } } });
  wb.event({ type: 'stream_event', event: { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } } });
  wb.event({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '關閉瞬間的回覆' } } });
  wb.setTimelineReporting(false);
  flushTimers();
  wb.setTimelineReporting(true);
  flushTimers();
  assert.ok(lastTimeline().items.some((x) => x.preview === '關閉瞬間的回覆'), `重開回報後要看得到關閉瞬間的回覆（原 ${before} 條，現 ${lastTimeline().items.length} 條）`);
}

// 10. wb.clear：清空
wb.clear();
assert.equal(lastTimeline().items.length, 0);
assert.equal(lastTimeline().hasMore, false);

console.log('timeline-test: PASS (DOM timeline + scroll + holdUnfollow + suppressAutoOlder + preview cache + reporting)');
