/* AI 工作台：聊天畫面。把 Claude Code 的 stream-json 事件畫成聊天介面。
 * 約定見 docs/chat-protocol.md。全域物件 window.wb 提供給 Swift 呼叫。
 */
(() => {
  'use strict';

  // ───────────────────────── 小工具 ─────────────────────────
  const el = (tag, cls, text) => {
    const e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  };
  const Q = window.cdvQuote;
  const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const raf = window.requestAnimationFrame.bind(window);
  const stripAnsi = (s) => String(s).replace(/\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[@-Z\\-_]/g, '');
  const firstLine = (s) => String(s || '').split('\n')[0];
  const clip = (s, n) => (s.length > n ? s.slice(0, n - 1) + '…' : s);
  const lines = (s) => (s ? String(s).replace(/\n$/, '').split('\n').length : 0);

  // ───────────────────────── 介面語言 ─────────────────────────
  // L('中文原文') 或 L`共 ${n} 筆`：查 Swift 傳來的對照表（wb.setLocale，跟 Swift 的 L() 同一份 en.json），查不到就原文。中文介面表是空的，原樣輸出
  let LOCALE = window.__LOCALE || {};      // 英文介面：Swift 在頁面開始前放好（ChatPane 的 WKUserScript）；之後 wb.setLocale 也會再給一次
  const L = (s, ...vals) => {
    const tagged = Array.isArray(s) && s.raw;
    const key = tagged ? s.join('%@') : s;
    const args = tagged ? vals : [];
    let out = (Object.prototype.hasOwnProperty.call(LOCALE, key) && LOCALE[key]) ? LOCALE[key] : key;     // 值是空字串＝還沒翻，顯示中文原文
    if (LOCALE.__pseudo) out = '⟪' + key + '⟫';     // 測試用（--lang pseudo）：標出哪些字有包 L()
    args.forEach((a, i) => { out = out.split('%' + (i + 1) + '$@').join(String(a)); });
    let n = 0;
    return out.replace(/%@/g, () => (n < args.length ? String(args[n++]) : '%@'));
  };

  let followGuard = 0;
  // 每次頁面載入產生新的文件代號，搭配頁面內序號避免重載前後的 editing 回報錯序。
  const docId = Math.random().toString(36).slice(2) + Date.now().toString(36);
  function post(msg) {
    try { window.webkit.messageHandlers.wb.postMessage(msg); }
    catch (_) { console.log('[wb→Swift]', JSON.stringify(msg)); }
  }

  // ───────────────────────── 狀態 ─────────────────────────
  const S = {
    cwd: null,
    home: null,
    busy: false,
    busySince: 0,
    agent: 'Claude',      // 這個聊天室實際在跑的模型（init 事件決定）：權限卡、選擇題上的名字
    agentOverride: false,
    following: true,
    jumping: false,
    holdUnfollow: null,   // 點靠近底部的非末條刻度後鎖住不自動恢復貼底，直到使用者自己捲到底或點最後一條
    magnet: false,        // 卡扣：送出訊息（或 Claude 開始做時本來就在底）就扣上，一直貼底；只有使用者自己往上捲（滾輪、觸控、按鍵、按著滑鼠拖）才放開
    pointerDown: false,
    userScrollAt: 0,      // 使用者最近一次滾輪／觸控／捲動按鍵的時間   // 滑鼠按著（拖捲軸、選字往上拉）：這時捲動位置往上才算使用者捲的
    lastScrollTop: 0,
    tools: new Map(),     // tool_use_id → ToolCard
    perms: new Map(),     // request_id → PermCard / AskCard
    animating: new Set(), // 正在打字的 TextBlock
    interrupted: false,
    ctxMain: null,
    bulk: false,          // wb.history 整批載入中
    batch: 0,             // wb.historyAppend 的批次編號
    openGroups: new Set(),  // 已結束、但因為裡面還有工具在跑而沒收起的步驟組：這一輪結束時重新判斷
    stray: new Map(),        // 找不到卡片的工具結果（卡片在更早、還沒載入的那頁）：補載到那張卡時再給它
    hadBefore: null,         // 往上補載時：補載前就有的卡片
    olderCtx: [],            // 往上補載時：收到較早步驟的子代理
    agentGroups: new Set(),   // 連續的補卡合成的組（AgentGroup）
    orphans: new Map(),   // parent_tool_use_id → 補的子代理卡（原本的 Agent 卡不在畫面上）
    agentDesc: new Map(), // 子代理編號／它的 tool_use_id → 描述
    agentTool: new Map(), // 子代理編號 → tool_use_id
    deferred: new Set(),  // 使用者正在看、現在收會讓畫面被拉動的組：等捲走或回到底部再收
  };

  // DOM 骨架（index.html 與 test.html 共用；這裡自己建，HTML 只要放 script 就好）
  let root, log, live, queueBox, typing, bgLine, jumpBtn, lightbox;
  const queued = new Map();   // uuid → 排隊中的使用者泡泡（Claude 還沒讀進去）
  const unconfirmed = new Map();   // 一輪結束時先移進對話、但 Claude 還沒回送讀進的（下一輪結束或回送才算確定）
  function buildSkeleton() {
    root = document.getElementById('wb-root') || document.body.appendChild(el('div'));
    root.id = 'wb-root';
    root.innerHTML = '';
    log = root.appendChild(el('main', 'log'));
    typing = root.appendChild(el('div', 'typing'));
    typing.hidden = true;
    typing.innerHTML = `<span class="typing-dots"><i></i><i></i><i></i></span><span class="typing-t">${L('Claude 正在處理')}</span><span class="typing-s"></span>`;
    bgLine = root.appendChild(el('div', 'bg-line'));   // 背景工作還在跑：一行較淡的字，跟「正在處理」不同時出現
    bgLine.hidden = true;
    queueBox = root.appendChild(el('div', 'queue-box'));   // 排隊中的訊息放在「正在處理」下面
    live = document.body.appendChild(el('div', 'say'));   // 給 VoiceOver 念的，畫面上看不到
    live.setAttribute('aria-live', 'polite');
    jumpBtn = document.body.appendChild(el('button', 'jump', L('↓ 最新')));
    jumpBtn.type = 'button';
    jumpBtn.hidden = true;
    jumpBtn.addEventListener('click', jumpToBottom);
    lightbox = document.body.appendChild(el('div', 'lightbox'));
    lightbox.hidden = true;
    lightbox.addEventListener('click', () => { lightbox.hidden = true; lightbox.innerHTML = ''; });
    S.ctxMain = new Ctx(log, true);
  }
  // 即時播報：新回覆、要使用者處理的卡、提示與錯誤。不能把整個聊天設成播報區：
  // 每變一個字系統就整區重掃一遍，兩千則的對話逐字輸出會慢好幾倍。
  // 念完就拿掉，免得用 VoiceOver 瀏覽時在頁尾又讀到一次
  function announce(text) {
    if (S.bulk || S.historyMode) return;
    text = clip(String(text || '').replace(/\s+/g, ' ').trim(), 1000);
    if (!text) return;
    const n = live.appendChild(el('div', '', text));
    setTimeout(() => n.remove(), 10000);
  }

  // ───────────────────────── 很長的對話：舊訊息分段，離畫面遠的整段略過 ─────────────────────────
  // 不分段的話，每多一個字都要把幾千則全部重新排版、重畫一遍。每 SEG 則包成一段（.seg），最後 TAIL 則維持原樣。
  // 離畫面遠的段用 content-visibility: auto 略過，高度照上次量到的撐著；靠近畫面前先還原，
  // 高度變了（視窗寬度、字級、工具結果更新過）就補捲動位置，眼前的內容不會跳
  const SEG = 20, TAIL = 30, NEAR = 2500;
  const ANCHORS = CSS.supports('overflow-anchor', 'auto');      // 新的系統自己會補捲動位置，再補就變兩次
  const segs = new Set();
  let unsettled = [], leftOver = false, packedAt = -1;
  let keepAll = false;      // 開著 VoiceOver：全部留著，略過的段讀不到文字，搜尋和標題清單會漏掉
  const segOf = (n) => { const g = n.closest('.seg'); return g && segs.has(g) ? g : null; };
  // 對話裡的每一則，不管有沒有包進段裡
  const logItems = () => [...log.children].flatMap((n) => (segs.has(n) ? [...n.children] : [n]));
  // 照 near（在畫面附近）、held（選取範圍裡，略過的字複製不到）決定每段要不要略過。
  // 一次量完再一起改：讀寫交錯的話，每段都要整頁重新排版一次
  function segUpdate(list) {
    const want = (g) => !!(keepAll || g._near || g._held);
    // 還沒有尺寸、還沒量過的（unsettled）先不略過：現在量到的高度是假的，settle 會處理
    const off = list.filter((g) => g._on && !want(g) && !unsettled.includes(g)), on = list.filter((g) => !g._on && want(g));
    const heights = off.map((g) => g.getBoundingClientRect().height);
    // 舊系統不會自己補捲動位置：記住畫面最上面那則，還原後它跑了多少就補多少
    const ref = on.length && !ANCHORS && !S.following ? logItems()[firstBelow(logItems(), 0)] : null;
    const y = ref ? ref.getBoundingClientRect().top : 0;
    off.forEach((g, i) => segSkip(g, heights[i]));
    for (const g of on) { g._on = true; g.classList.add('on'); }
    if (!ref) return;
    const d = ref.getBoundingClientRect().top - y;
    if (Math.abs(d) > 0.5) shiftScroll(d);
  }
  function segSkip(g, h) {
    g._on = false;
    g.style.containIntrinsicHeight = h + 'px';
    g.classList.remove('on');
  }
  // 要捲到或改到某一則之前：它和附近的段先還原，不然捲過去之後上面的高度才變，位置會偏
  function showAround(n) {
    const at = segOf(n) || n, near = [];
    for (const next of ['previousElementSibling', 'nextElementSibling']) {
      let h = 0;
      for (let k = at; k && h < NEAR + window.innerHeight; k = k[next]) {
        if (segs.has(k) && !k._on) near.push(k);
        if (k !== at) h += k.getBoundingClientRect().height;
      }
    }
    for (const g of near) {
      g._near = true;
      segWatch.unobserve(g);      // 重新看一次在不在附近，不在的之後會再略過
      segWatch.observe(g);
    }
    segUpdate(near);
  }
  const segWatch = new IntersectionObserver((entries) => {
    const list = entries.filter((e) => segs.has(e.target));
    for (const e of list) e.target._near = e.isIntersecting;
    segUpdate([...new Set(list.map((e) => e.target))]);
  }, { rootMargin: NEAR + 'px 0px' });
  // 正在選取或有焦點的不能搬動（會消失）
  const selected = () => { const s = getSelection(); return s && !s.isCollapsed && s.rangeCount ? s.getRangeAt(0) : null; };
  const inUse = () => { const range = selected(), focus = document.activeElement; return (n) => (range && range.intersectsNode(n)) || n.contains(focus); };
  document.addEventListener('selectionchange', () => {
    const range = selected();
    for (const g of segs) g._held = !!range && range.intersectsNode(g);
    segUpdate([...segs]);
    if (leftOver) setTimeout(packNew, 0, true);
  });
  document.addEventListener('focusout', () => { if (leftOver) setTimeout(packNew, 0, true); });
  // 包成段。還沒排版的節點先包再量最快；已經在畫面上的搬動要重新排版，一次別搬太多
  function wrap(items) {
    const busy = inUse(), made = [];
    for (let i = 0; i < items.length; i += SEG) {
      const part = items.slice(i, i + SEG);
      if (part.some(busy)) { leftOver = true; continue; }      // 放開之後再包
      const g = el('div', 'seg on');
      g._on = true;
      part[0].before(g);
      g.append(...part);
      segs.add(g);
      made.push(g);
    }
    return made;
  }
  // 記住實際高度，離畫面遠的開始略過。網頁還沒有尺寸（在背景建的）量到的是假的：等有尺寸再做
  function settle(made) {
    unsettled.push(...made);
    if (!unsettled.length || !log.clientWidth || !window.innerHeight) return;
    const list = unsettled.splice(0).filter((g) => segs.has(g));
    const rects = list.map((g) => g.getBoundingClientRect());
    list.forEach((g, i) => {
      g._near = rects[i].bottom > -NEAR && rects[i].top < window.innerHeight + NEAR;
      segWatch.observe(g);
    });
    segUpdate(list);
  }
  // 沒包的：最後面留 TAIL 則、湊滿一段才包；夾在段中間的是上次有焦點或選取而跳過的，放開了就補
  function pack() {
    leftOver = false;
    const made = [];
    let run = [];
    for (const n of [...log.children]) {
      if (!segs.has(n) && !n.matches('.more-top')) { run.push(n); continue; }
      made.push(...wrap(run));
      run = [];
    }
    made.push(...wrap(run.slice(0, Math.max(0, Math.floor((run.length - TAIL) / SEG) * SEG))));
    packedAt = log.childElementCount;
    if (S.following) stick();
    settle(made);
  }
  // 新訊息一直來：則數變了（逐字輸出時不變）或跳過的放開了，才看要不要包。使用者往上捲在看的時候不動
  function packNew(freed) {
    if (S.following && !S.pointerDown && (freed || log.childElementCount !== packedAt)) pack();
  }
  // 裡面的搬到別處後剩下的空殼
  function dropEmptySegs() {
    for (const g of [...segs]) if (!g.childElementCount) { segs.delete(g); segWatch.unobserve(g); g.remove(); }
  }
  function shiftScroll(d) {
    const s = sc();
    s.scrollTop += d;
    if (S.holdUnfollow) S.holdUnfollow.scrollTop += d;
    if (S.pinnedActive) S.pinnedActive.scrollTop += d;
    S.lastScrollTop = s.scrollTop;
  }

  // 上面要加很多東西時，眼前的內容不動：記住畫面上的幾樣東西（最裡面那層，外層和摘要列底下可能會接上別的），
  // 改完看還在的那個跑了多少就補多少；系統自己補過也沒關係，量的是最後的差。回傳捲動位置改了多少
  function holdPlace() {
    const s = sc(), top = s.scrollTop, height = s.scrollHeight, seen = new Map();
    for (let y = 1; y < window.innerHeight && seen.size < 8; y += 24) {
      for (const x of [0.25, 0.5, 0.75]) {
        const n = document.elementFromPoint(window.innerWidth * x, y);
        if (n && n !== log && log.contains(n) && !n.closest('.more-top, .grp-h') && !n.querySelector('.tool, .md, .think')) seen.set(n, n.getBoundingClientRect().top);
      }
    }
    return () => {
      if (S.following && !S.jumping && !userScrolled()) stick();
      else {
        const n = [...seen.keys()].find((k) => k.getClientRects().length);
        s.scrollTop += n ? n.getBoundingClientRect().top - seen.get(n) : s.scrollHeight - height;
      }
      return s.scrollTop - top;
    };
  }
  // 節點換位置時，系統會丟掉裡面的反白和鍵盤焦點：搬完放回去
  function holdUse() {
    const sel = getSelection(), focus = document.activeElement;
    const was = sel && sel.rangeCount ? [sel.anchorNode, sel.anchorOffset, sel.focusNode, sel.focusOffset] : null;
    return () => {
      if (focus && focus.isConnected && focus !== document.activeElement) focus.focus({ preventScroll: true });
      if (was && was[0].isConnected && was[2].isConnected && (sel.anchorNode !== was[0] || sel.anchorOffset !== was[1] || sel.focusNode !== was[2] || sel.focusOffset !== was[3])) sel.setBaseAndExtent(...was);
    };
  }

  // ───────────────────────── 捲動：跟到底／使用者往上捲就停 ─────────────────────────
  const sc = () => document.scrollingElement || document.documentElement;
  const userScrolled = () => Date.now() - S.userScrollAt < 400;
  const distFromBottom = () => { const s = sc(); return s.scrollHeight - s.scrollTop - s.clientHeight; };
  function stick() {
    if (!S.following || S.jumping || userScrolled()) return;   // 使用者剛往上捲：先別拉回去，等捲動事件決定
    const s = sc();
    const target = s.scrollHeight - s.clientHeight;
    if (Math.abs(s.scrollTop - target) > 1) s.scrollTop = target;
    S.lastScrollTop = s.scrollTop;
  }
  // 捲到頂端附近：跟 App 要更早的訊息（一次一批，等它回來才要下一批）
  function maybeLoadOlder() {
    if (!S.hasOlder || S.loadingOlder) return;
    if (Date.now() < (S.suppressAutoOlderUntil || 0)) return;
    if (sc().scrollTop < 800) {
      S.loadingOlder = true;
      const n = log.querySelector('.notice.more-top');
      if (n) n.textContent = L('載入更早的訊息…');
      post({ type: 'loadOlder' });
    }
  }
  addEventListener('scroll', () => {
    if (S.pointerDown && sc().scrollTop < S.lastScrollTop - 2) S.suppressAutoOlderUntil = 0;
    maybeLoadOlder();
  }, { passive: true });
  // 查「沒貼底」用：跟到底被關掉、或該貼底卻沒貼到時記一筆（App 寫進 drop.log，前面標「捲動」）
  function scrollLog(why) {
    try { post({ type: 'scrollLog', text: `${why} 離底=${Math.round(distFromBottom())} busy=${!!S.busy} jumping=${!!S.jumping}` }); } catch (_) {}
  }
  // 使用者自己往上捲：放開卡扣
  function release(why) {
    if (S.magnet) scrollLog('放開卡扣：' + why);
    S.magnet = false;
  }
  // 滾輪／觸控／按鍵往上：捲動事件不一定馬上來（也可能在剛好在底時被擋掉），過一下直接看離底多遠
  function userUp(why) {
    S.pinnedActive = null;
    S.userScrollAt = Date.now();
    const wasSuppressed = Date.now() < (S.suppressAutoOlderUntil || 0);
    S.suppressAutoOlderUntil = 0;
    release(why);
    unfollow(why);
    if (wasSuppressed) maybeLoadOlder();
    clearTimeout(userUp.t);
    userUp.t = setTimeout(() => { if (S.following && distFromBottom() > 6) unfollow(why + '（事後確認）'); }, 120);
  }
  // 使用者自己往下捲：若先前因點非末條被夾在底部而鎖住解除貼底，這裡解鎖並在底部恢復貼底
  function userDown() {
    if (!S.holdUnfollow) return;
    S.holdUnfollow = null;
    if (distFromBottom() < 6) {
      S.pinnedActive = null;
      S.following = true;
      S.jumping = false;
      updateJump();
      reportTimelineActive();
    }
  }
  function unfollow(why) {
    if (distFromBottom() < 4) return;
    if (S.following) scrollLog('不跟了：' + (why || '使用者往上'));
    S.following = false;
    S.jumping = false;
    updateJump();
  }
  function jumpToBottom() {
    S.pinnedActive = null;
    S.holdUnfollow = null;
    S.suppressAutoOlderUntil = 0;
    S.following = true;
    S.jumping = true;
    const s = sc();
    if (typeof window.scrollTo === 'function') window.scrollTo({ top: s.scrollHeight, behavior: 'smooth' });
    else s.scrollTop = Math.max(0, s.scrollHeight - s.clientHeight);
    clearTimeout(jumpToBottom.t);
    jumpToBottom.t = setTimeout(() => { S.jumping = false; stick(); updateJump(); reportTimelineActive(); }, 700);
    updateJump();
    reportTimelineActive();
  }
  function updateJump() {
    const show = !S.following && distFromBottom() > 120;
    if (show) {
      const waiting = [...S.perms.values()].some((p) => p.pending);
      jumpBtn.textContent = waiting ? L('↓ 等你回應') : L('↓ 最新');
      jumpBtn.classList.toggle('attn', waiting);
    }
    if (jumpBtn.hidden === show) jumpBtn.hidden = !show;
  }
  function flushDeferred() {
    flushDeferred.q = false;
    for (const g of [...S.deferred]) g.refresh();
  }
  function initScroll() {
    window.addEventListener('wheel', (e) => {
      if (e.deltaY < 0) userUp('滾輪往上 ' + Math.round(e.deltaY));
      else if (e.deltaY > 0) userDown();
    }, { passive: true });
    window.addEventListener('touchmove', () => userUp('觸控'), { passive: true });
    window.addEventListener('mousedown', () => { S.pointerDown = true; }, { passive: true, capture: true });
    // 按著時不搬動訊息；這段時間漏包的，放開後補（排在點擊事件之後）
    const released = () => {
      if (!S.pointerDown) return;
      S.pointerDown = false;
      if (leftOver || log.childElementCount !== packedAt) setTimeout(packNew, 0, leftOver);
    };
    window.addEventListener('mouseup', released, { passive: true, capture: true });
    window.addEventListener('mousemove', (e) => { if (!e.buttons) released(); }, { passive: true });   // 在視窗外放開的
    window.addEventListener('keydown', (e) => {
      // ⌘ ↑／⌘ ↓：跳到對話最上面／最下面（焦點在對話區時；輸入框裡的由 App 處理）
      const t = e.target;
      const inEditable = !!(t && (t.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(t.tagName)));
      if (e.metaKey && !e.shiftKey && !e.altKey && !e.ctrlKey && (e.key === 'ArrowUp' || e.key === 'ArrowDown')) {
        if (!inEditable) { e.preventDefault(); wb.scrollEdge(e.key === 'ArrowUp'); return; }
      }
      if (['PageUp', 'ArrowUp', 'Home'].includes(e.key) || (e.key === ' ' && e.shiftKey)) userUp('按鍵 ' + e.key);
      else if (!inEditable && (['PageDown', 'ArrowDown', 'End'].includes(e.key) || (e.key === ' ' && !e.shiftKey))) userDown();
    });
    window.addEventListener('scroll', () => {
      const st = sc().scrollTop;
      const d = distFromBottom();
      if (d < 6) {
        if (S.holdUnfollow) {
          if (st > S.holdUnfollow.scrollTop + 2) {
            S.holdUnfollow = null;
            S.pinnedActive = null;
            S.following = true;
            S.jumping = false;
          } else if (st < S.holdUnfollow.scrollTop) {
            S.holdUnfollow.scrollTop = st;
          }
        } else {
          S.following = true;
          S.jumping = false;
        }
      } else {
        if (S.holdUnfollow && Math.abs(st - S.holdUnfollow.scrollTop) > 4) S.holdUnfollow = null;
        // 捲動位置往上：只有滑鼠按著（拖捲軸）才算使用者捲的。
        // 沒按滑鼠時位置自己往上跑，是內容先縮一下、瀏覽器把位置夾上去（之後又長回來），不是使用者，照樣貼底
        if (st < S.lastScrollTop - 2 && !S.jumping && (S.pointerDown || userScrolled())) {
          release(S.pointerDown ? '拖捲軸' : '往上捲');
          if (S.following) scrollLog(`不跟了：${S.pointerDown ? '拖捲軸' : '往上捲'} ${Math.round(S.lastScrollTop)}→${Math.round(st)}`);
          S.following = false;
        }
        else if (S.following && !S.jumping && d > 2 && !userScrolled()) { stick(); return; }   // 不是使用者捲的：馬上貼回去
      }
      S.lastScrollTop = st;
      updateJump();
      scheduleTimelineActive();
      if (S.deferred.size && !flushDeferred.q) { flushDeferred.q = true; raf(flushDeferred); }
    }, { passive: true });
    // 網頁裡有沒有真的聚焦在可編輯欄位：元素可能在 focusout 前被移除，所以事件目標不足以維持狀態。
    const editable = (t) => {
      if (!t || !t.isConnected) return false;
      if (/^(INPUT|TEXTAREA|SELECT)$/.test(t.tagName)) {
        return !t.disabled && !t.hasAttribute('disabled')
          && !t.readOnly && !t.hasAttribute('readonly');
      }
      return t.isContentEditable;
    };
    const editingState = () => {
      const active = document.activeElement;
      const documentHasFocus = document.hasFocus();
      const visible = document.visibilityState !== 'hidden';
      const activeConnected = !!active && active.isConnected;
      const activeEditable = editable(active);
      return {
        documentHasFocus, visible, activeConnected, activeEditable,
        expected: documentHasFocus && visible && activeConnected && activeEditable
      };
    };
    let editingReported = false;
    let editingSequence = 0;
    const reportEditing = (force = false, allowActive = true) => {
      const on = allowActive && editingState().expected;
      if (force || on !== editingReported) {
        editingReported = on;
        post({ type: 'editing', on, docId, sequence: ++editingSequence });
      }
    };
    const scheduleEditingCheck = () => queueMicrotask(() => reportEditing());
    document.addEventListener('focusin', scheduleEditingCheck);
    document.addEventListener('focusout', scheduleEditingCheck);
    // 聚焦中的欄位若被框架重繪移除，WebKit 不一定送 focusout；DOM 變動後查 activeElement 補送 false。
    const editingObserver = new MutationObserver(scheduleEditingCheck);
    editingObserver.observe(document.documentElement, {
      subtree: true, childList: true, attributes: true,
      attributeFilter: ['contenteditable', 'disabled', 'readonly']
    });
    window.addEventListener('blur', () => reportEditing(true, false));
    window.addEventListener('focus', () => reportEditing(true));
    window.addEventListener('pagehide', () => reportEditing(true, false));
    document.addEventListener('visibilitychange', () => reportEditing(true, document.visibilityState !== 'hidden'));
    window.__codenvRefreshEditing = () => reportEditing(true);
    window.__codenvResetEditing = () => {
      editingReported = false;
      reportEditing(true);
      return editingReported;
    };
    window.__codenvEditingSnapshot = editingState;
    reportEditing(true);
    const ro = new ResizeObserver(() => { settle([]); stick(); updateJump(); });
    ro.observe(log);
    ro.observe(typing);
    ro.observe(queueBox);
    window.addEventListener('resize', () => { stick(); settle([]); });      // 只有高度變時 ro 不會叫：還沒量過的段在這裡補
  }

  // ───────────────────────── 路徑顯示 ─────────────────────────
  function shortPath(p) {
    if (!p) return '';
    p = String(p);
    if (S.cwd && (p === S.cwd || p.startsWith(S.cwd + '/'))) return p.slice(S.cwd.length + 1) || '.';
    const m = p.match(/^\/Users\/[^/]+/);
    if (m) return '~' + p.slice(m[0].length);
    return p;
  }
  function absPath(p) {
    p = String(p).replace(/^file:\/\//, '');
    try { p = decodeURI(p); } catch (_) {}
    p = p.replace(/:\d+(?::\d+)?$/, '');
    if (p.startsWith('~/') && S.home) return S.home + p.slice(1);
    if (p.startsWith('/') || p.startsWith('~')) return p;
    if (S.cwd) return S.cwd + '/' + p.replace(/^\.\//, '');
    return p;
  }
  function pathEl(p, cls) {
    const a = el('span', 'path' + (cls ? ' ' + cls : ''), shortPath(p));
    a.dataset.path = p;
    a.title = p;
    return a;
  }
  // 完整路徑（/…、~/…）：沒有空格直接可點；有空格的（`~/My Files/a.md`）要問 Swift 存在才算
  const looksAbsPath = (t) => /^(~\/|\/)[^`'"<>\n]*[^\s`'"<>.,:;)]$/.test(t) && t.length > 2 && !/^\/\//.test(t);
  // 相對路徑或只有檔名（可以是中文）：一律問 Swift 在工作目錄找不找得到，找不到不做成連結
  const looksRelPath = (t) => !!S.cwd && /^(\.\/)?[\p{L}\p{N}_.\-@\[\]]+(\/[\p{L}\p{N}_.\-@\[\] ]+)*\.[A-Za-z0-9]{1,8}(:\d+(:\d+)?|#L\d+(-L?\d+)?)?$/u.test(t)
    && !/^\d+(\.\d+)+$/.test(t);
  // 直接可點的：沒有空格、至少兩層（/loop 這種斜線指令只有一層，要問 Swift）
  const looksLikePath = (t) => looksAbsPath(t) && !/\s/.test(t) && (t.startsWith('~/') || /^\/[^/]+\//.test(t));

  // 一般文字裡沒包反引號的完整路徑：~/… 或常見的根目錄開頭；遇到空白、引號、全形標點就停
  // 路徑可能緊接中文（「~/Desktop/a.pdf也能點」），斷在哪由 Swift 找「最長的存在前綴」決定
  const BARE_PATH = /(?<![\w/.~])(?:~\/|\/(?:Users|Volumes|Applications|Library|System|private|tmp|opt|usr|var|etc)\/)[^\s`'"<>，。、；：！？（）「」『』【】《》…]+/gu;

  // 問 Swift「這些路徑在不在」：同一段文字重畫（串流中會一直重畫）時用快取，不重問
  // 找不到的只記 5 秒：Claude 常先說「我建了 foo.md」才真的寫檔，之後重畫要再問一次
  const pathCache = new Map();   // key → { hit: 找到的那段文字（'' ＝找不到）, at }
  const pathWait = new Map();    // key → [拿到結果後要做的事]
  let pathBatch = null;
  function askPath(key, item, apply) {
    const c = pathCache.get(key);
    if (c && (c.hit || Date.now() - c.at < 5000)) { apply(c.hit); return; }
    const w = pathWait.get(key);
    if (w) { w.push(apply); return; }
    pathWait.set(key, [apply]);
    if (!pathBatch) { pathBatch = []; queueMicrotask(() => { const b = pathBatch; pathBatch = null; post({ type: 'pathCheck', items: b }); }); }
    pathBatch.push({ key, ...item });
  }
  /// Swift 查完：[{key, hit}]，hit 是存在的那段文字（找不到為 null）
  function pathsChecked(list) {
    for (const r of list || []) {
      const hit = r.hit || '';
      pathCache.set(r.key, { hit, at: Date.now() });
      const w = pathWait.get(r.key) || [];
      pathWait.delete(r.key);
      for (const f of w) f(hit);
    }
  }
  function markCodePath(c, t) { c.classList.add('path'); c.dataset.path = t; }
  // 候選路徑先包成一般文字樣子的 span，Swift 回覆後換成「可點的那段＋剩下的字」
  function linkBareText(tn) {
    const s = tn.nodeValue;
    const m = [...s.matchAll(BARE_PATH)];
    if (!m.length) return;
    const frag = document.createDocumentFragment();
    let at = 0;
    for (const x of m) {
      frag.append(s.slice(at, x.index));
      const cand = x[0], span = el('span', 'path-wait', cand);
      frag.append(span);
      at = x.index + cand.length;
      askPath('p:' + cand, { path: cand, prefix: true }, (hit) => {
        if (!hit || !cand.startsWith(hit)) { span.replaceWith(cand); return; }
        const a = el('span', 'path md-path', hit);
        a.dataset.path = hit;
        a.title = absPath(hit);
        span.replaceWith(a, cand.slice(hit.length));
      });
    }
    frag.append(s.slice(at));
    tn.replaceWith(frag);
  }

  /// Markdown 圖片網址 → 本機路徑（file:// 解開成路徑；不是本機的回 null）
  function localImgPath(href) {
    if (/^file:/i.test(href)) { try { return decodeURIComponent(new URL(href).pathname); } catch (_) { return null; } }
    if (href.startsWith('/') && !href.startsWith('//')) { try { return decodeURI(href); } catch (_) { return href; } }
    if (href.startsWith('~/')) { try { return decodeURI(href); } catch (_) { return href; } }
    return null;
  }
  const isPdfPath = (p) => /\.pdf$/i.test(String(p || ''));
  /// 在原 localImgPath 行為上加一層 PDF 頁碼後綴解析：
  /// 只剝掉結尾的 #page=正整數 或 ?page=正整數（正整數不帶前導零）；同時有 ?page 與 #page 時以 #page 為準。
  /// 非法或重複的 page 參數不視為頁碼後綴，整串視為路徑的一部分；一般圖片（非 PDF）與 file:///~/ 行為與原 localImgPath 完全相同。
  function parseLocalImgHref(href) {
    if (!href) return null;
    if (/^file:/i.test(href)) {
      let u, rawPath;
      try {
        u = new URL(href);
        rawPath = decodeURIComponent(u.pathname);
      } catch (_) { return null; }
      if (!rawPath) return null;
      if (!isPdfPath(rawPath)) return { path: rawPath, isPdf: false, page: 1 };
      let queryPage = null, hashPage = null;
      if (u.search) {
        const qm = u.search.match(/^\?page=([1-9]\d*)$/);
        const n = qm ? Number(qm[1]) : NaN;
        if (!Number.isSafeInteger(n)) return { path: rawPath + u.search + u.hash, isPdf: false, page: 1 };
        queryPage = n;
      }
      if (u.hash) {
        const hm = u.hash.match(/^#page=([1-9]\d*)$/);
        const n = hm ? Number(hm[1]) : NaN;
        if (!Number.isSafeInteger(n)) return { path: rawPath + u.search + u.hash, isPdf: false, page: 1 };
        hashPage = n;
      }
      // 同時有 ?page 與 #page 時以 #page 為準
      return { path: rawPath, isPdf: true, page: hashPage || queryPage || 1 };
    }
    if ((href.startsWith('/') && !href.startsWith('//')) || href.startsWith('~/')) {
      let base = href;
      let hashPage = null, queryPage = null;
      const hm = base.match(/#page=([1-9]\d*)$/);
      if (hm) {
        const n = Number(hm[1]);
        if (Number.isSafeInteger(n)) { hashPage = n; base = base.slice(0, hm.index); }
      }
      const qm = base.match(/\?page=([1-9]\d*)$/);
      if (qm) {
        const n = Number(qm[1]);
        if (Number.isSafeInteger(n)) { queryPage = n; base = base.slice(0, qm.index); }
      }
      const pdfPath = localImgPath(base);
      if (pdfPath && isPdfPath(pdfPath)) {
        // 同時有 ?page 與 #page 時以 #page 為準
        return { path: pdfPath, isPdf: true, page: hashPage || queryPage || 1 };
      }
      const imgPath = localImgPath(href);
      return imgPath ? { path: imgPath, isPdf: false, page: 1 } : null;
    }
    return null;
  }
  const pdfFileName = (p) => {
    const s = String(p || '').replace(/\/+$/, '');
    const i = s.lastIndexOf('/');
    return i >= 0 ? s.slice(i + 1) : s;
  };
  /// 每一段分開做百分比編碼（中文、空格、#、? 都不會弄壞網址）；~ 開頭留給 App 換成家目錄
  const localImgURL = (p) => 'codenv-img://local/' + p.replace(/^\/+/, '').split('/').map(encodeURIComponent).join('/');
  const localPdfURL = (p, page, rev) => `${localImgURL(p)}?page=${page}&v=${rev}`;     // v：同 imgRev，檔案換過內容時新訊息才會重讀
  function renderPdfCardHtml(p, alt, initPage) {
    const name = pdfFileName(p);
    const label = alt || name;
    const page = initPage >= 1 ? initPage : 1;
    return `<span class="md-pdf" data-path="${esc(p)}" data-alt="${esc(alt || '')}" data-init-page="${page}">`
      + `<span class="md-pdf-stage">`
      + `<img class="md-pdf-img" alt="${esc(label)}" title="${esc(L('開啟 PDF'))}" loading="lazy" draggable="false">`
      + `<span class="md-pdf-error" hidden></span>`
      + `</span>`
      + `<span class="md-pdf-bar">`
      + `<span class="md-pdf-name" title="${esc(p)}">${esc(name)}</span>`
      + `<span class="md-pdf-ctrl">`
      + `<button class="md-pdf-btn md-pdf-prev" type="button" aria-label="${esc(L('上一頁'))}"${page <= 1 ? ' disabled' : ''}>${esc(L('上一頁'))}</button>`
      + `<span class="md-pdf-page">${esc(L`第 ${page} 頁`)}</span>`
      + `<button class="md-pdf-btn md-pdf-next" type="button" aria-label="${esc(L('下一頁'))}">${esc(L('下一頁'))}</button>`
      + `</span>`
      + `</span>`
      + `</span>`;
  }
  // 每個訊息區塊（.md）各自保存 PDF 翻頁狀態（鍵＝同一訊息內序號＋起始頁＋路徑），避免串流重繪洗回第 1 頁
  const pdfStateByContainer = new WeakMap();
  function mountPdfCard(card, key, stateMap, rev) {
    const path = card.dataset.path || '';
    const alt = card.dataset.alt || '';
    const name = pdfFileName(path);
    const initPage = Math.max(1, parseInt(card.dataset.initPage, 10) || 1);
    const stage = card.querySelector('.md-pdf-stage');
    let img = card.querySelector('.md-pdf-img');
    const errEl = card.querySelector('.md-pdf-error');
    const ctrl = card.querySelector('.md-pdf-ctrl');
    const prevBtn = card.querySelector('.md-pdf-prev');
    const nextBtn = card.querySelector('.md-pdf-next');
    const pageEl = card.querySelector('.md-pdf-page');

    let state = stateMap.get(key);
    if (!state) {
      state = { page: initPage, maxPage: null, reqSeq: 0, probeSeq: 0, loaded: false, failed: false, switching: false };
      stateMap.set(key, state);
    }
    let pageVerified = false;

    function syncUI() {
      if (pageEl) pageEl.textContent = L`第 ${state.page} 頁`;
      const atFirst = state.page <= 1;
      const atLast = state.maxPage != null && state.page >= state.maxPage;
      const singlePage = atFirst && atLast;
      if (prevBtn) prevBtn.disabled = atFirst;
      if (nextBtn) nextBtn.disabled = atLast;
      card.classList.toggle('is-loaded', !!state.loaded && !state.failed);
      card.classList.toggle('is-switching', !!state.switching);
      card.classList.toggle('is-error', !!state.failed);
      if (ctrl) ctrl.hidden = !!state.failed || singlePage;
    }

    function showError() {
      state.failed = true;
      state.loaded = false;
      state.switching = false;
      state.probeSeq++;
      if (errEl) {
        errEl.textContent = '';
        errEl.append('📄 ' + (alt || name) + L('（載不到：'));
        errEl.appendChild(pathEl(path));
        errEl.append(L('）'));
        errEl.hidden = false;
      }
      if (img) img.hidden = true;
      syncUI();
    }

    // 每頁載入成功後預先探測下一頁（page+1）：404 → 標記末頁並停用下一頁；若同時為第 1 頁則隱藏整個控制列（單頁 PDF）。
    // 探測成功不改變畫面（可預熱 Swift 端快取）；序號防過期結果套到別頁。
    function probeNext(forPage) {
      if (state.failed) return;
      const pSeq = ++state.probeSeq;
      const probe = new Image();
      probe.addEventListener('load', () => {
        if (!card.isConnected || pSeq !== state.probeSeq || state.page !== forPage) return;
        if (state.maxPage != null && state.maxPage <= forPage) {
          state.maxPage = null;
          syncUI();
        }
      });
      probe.addEventListener('error', () => {
        if (!card.isConnected || pSeq !== state.probeSeq || state.page !== forPage) return;
        state.maxPage = forPage;
        syncUI();
      });
      probe.src = localPdfURL(path, forPage + 1, rev);
    }

    function goToPage(target) {
      if (!pageVerified || state.failed || state.switching) return;
      target = Math.max(1, target);
      if (state.maxPage != null && target > state.maxPage) return;
      if (target === state.page) return;
      const seq = ++state.reqSeq;
      state.probeSeq++;
      state.switching = true;
      syncUI();
      const nextImg = new Image();
      nextImg.className = 'md-pdf-img';
      nextImg.alt = alt || name;
      nextImg.title = L('開啟 PDF');
      nextImg.draggable = false;
      nextImg.addEventListener('load', () => {
        if (!card.isConnected || seq !== state.reqSeq) return;
        state.page = target;
        state.loaded = true;
        state.failed = false;
        state.switching = false;
        if (state.maxPage != null && target > state.maxPage) state.maxPage = null;
        if (img && img.parentNode) img.replaceWith(nextImg);
        else if (stage) stage.insertBefore(nextImg, errEl || null);
        img = nextImg;
        syncUI();
        probeNext(state.page);
      });
      nextImg.addEventListener('error', () => {
        if (!card.isConnected || seq !== state.reqSeq) return;
        state.switching = false;
        if (target === state.page + 1) state.maxPage = state.page;
        syncUI();
        if (state.maxPage == null) probeNext(state.page);
      });
      nextImg.src = localPdfURL(path, target, rev);
    }

    if (ctrl) {
      ctrl.addEventListener('click', (e) => { e.stopPropagation(); });
    }
    if (prevBtn) {
      prevBtn.addEventListener('click', (e) => {
        e.preventDefault();
        e.stopPropagation();
        if (!pageVerified || state.failed || state.switching || state.page <= 1) return;
        goToPage(state.page - 1);
      });
    }
    if (nextBtn) {
      nextBtn.addEventListener('click', (e) => {
        e.preventDefault();
        e.stopPropagation();
        if (!pageVerified || state.failed || state.switching) return;
        if (state.maxPage != null && state.page >= state.maxPage) return;
        goToPage(state.page + 1);
      });
    }

    // 首次掛載或串流重繪重掛皆重新驗證目前頁：失敗即顯示「載不到」並隱藏控制列
    state.failed = false;
    const initSeq = ++state.reqSeq;
    state.probeSeq++;
    state.switching = false;
    syncUI();

    let initHandled = false;
    const onInitLoad = () => {
      if (initHandled || !card.isConnected || !img.isConnected || initSeq !== state.reqSeq) return;
      initHandled = true;
      pageVerified = true;
      state.loaded = true;
      state.failed = false;
      syncUI();
      probeNext(state.page);
    };
    const onInitError = () => {
      if (initHandled || !card.isConnected || initSeq !== state.reqSeq) return;
      initHandled = true;
      showError();
    };
    img.addEventListener('load', onInitLoad);
    img.addEventListener('error', onInitError);
    img.src = localPdfURL(path, state.page, rev);
    if (img.complete && img.naturalWidth > 0) onInitLoad();
  }
  function initPdfCards(node) {
    const scope = node.closest ? (node.closest('.md') || node) : node;
    const cards = node.classList && node.classList.contains('md-pdf')
      ? [node]
      : [...node.querySelectorAll('.md-pdf')];
    let stateMap = pdfStateByContainer.get(scope);
    if (!cards.length) {
      if (stateMap && !scope.querySelector('.md-pdf')) stateMap.clear();
      return;
    }
    if (!stateMap) { stateMap = new Map(); pdfStateByContainer.set(scope, stateMap); }
    const allInScope = [...scope.querySelectorAll('.md-pdf')];
    const cardKey = (card, idx) => {
      const initPage = Math.max(1, parseInt(card.dataset.initPage, 10) || 1);
      return `${idx}|${initPage}|${card.dataset.path || ''}`;
    };
    const activeKeys = new Set(allInScope.map((card, idx) => cardKey(card, idx)));
    for (const k of stateMap.keys()) {
      if (!activeKeys.has(k)) stateMap.delete(k);
    }
    for (const card of cards) {
      if (card._pdfInit) continue;
      card._pdfInit = true;
      const idx = allInScope.indexOf(card);
      mountPdfCard(card, cardKey(card, idx), stateMap, scope._imgRev || imgRev);
    }
  }
  // 圖載完才決定要不要框邊（chat.css 的 .md-img.edge）：長邊也不到 48 的是小圖示，框起來像按鈕；載不到的也不留框
  document.addEventListener('load', (e) => {
    const img = e.target;
    if (img instanceof HTMLImageElement && img.classList.contains('md-img')) edgeImage(img);
  }, true);
  function edgeImage(img) {
    const side = Math.max(img.naturalWidth, img.naturalHeight);      // 沒寫大小的 SVG 可能是 0，照一般的圖框
    img.classList.toggle('edge', side === 0 || side >= 48);
  }
  // 本機圖片載不到（不存在、不是圖片）：換成「🖼 說明 + 路徑」，不要出現破圖問號
  document.addEventListener('error', (e) => {
    const img = e.target;
    if (!(img instanceof HTMLImageElement) || !img.classList.contains('md-img') || !img.dataset.path) return;
    const span = el('span', 'md-img-missing');
    span.append('🖼 ' + (img.alt || L('圖片')) + L('（載不到：'));
    span.appendChild(pathEl(img.dataset.path));
    span.append('）');
    img.replaceWith(span);
  }, true);

  // ───────────────────────── Markdown ─────────────────────────
  const INLINE_TAG_OK = /^<\/?(br|kbd|sub|sup|b|i|em|strong|u|s|del|ins|mark|small)\s*\/?>$/i;
  const safeHref = (h) => /^(https?:|mailto:|file:|\/|~\/|\.{0,2}\/|#)/i.test(h) || /^[\w.\-]+(\/[\w.\-]+)*$/.test(h);
  const md = new marked.Marked({ gfm: true, breaks: true }); // 單一換行就換行（中文詩、條列常這樣寫）
  md.use({
    // 單一個 ~ 不當刪除線（GFM 預設會），不然沒包反引號的 ~/路徑 兩個之間的字全被劃掉；~~ 照舊
    tokenizer: {
      del(src) { return /^~(?!~)/.test(src) ? { type: 'text', raw: '~', text: '~' } : false; },
    },
    renderer: {
      html({ text }) { return INLINE_TAG_OK.test(text.trim()) ? text.trim() : esc(text); },
      code({ text, lang }) { return codeBlockHtml(text, (lang || '').trim().split(/\s+/)[0], md._hl); },
      link({ href, title, tokens }) {
        const inner = this.parser.parseInline(tokens);
        if (!href || !safeHref(href)) return inner;
        return `<a href="${esc(href)}"${title ? ` title="${esc(title)}"` : ''}>${inner}</a>`;
      },
      image({ href, text }) {
        if (!href || !/^(https?:|file:|data:image\/|\/|~\/)/i.test(href)) return esc(text || '');
        // 網路上的圖不自動載入：被網頁誘導的 Claude 可以把資料藏在圖片網址裡送出去。改成連結，點了才用瀏覽器開
        if (/^https?:/i.test(href)) {
          let host = ''; try { host = new URL(href).host; } catch (_) {}
          return `<a href="${esc(href)}" class="md-img-remote" title="${esc(href)}">🖼 ${esc(text || L('網路圖片'))}${L('（')}${esc(host)}${L('，點了才開）')}</a>`;
        }
        if (/^data:/i.test(href)) return `<img class="md-img" src="${esc(href)}" alt="${esc(text || '')}" loading="lazy">`;
        // 本機路徑（/…、~/…、file://…）：網頁只能讀 chat 資料夾，改走 codenv-img://（LocalImages.swift 讀檔，只回圖片）
        const parsed = parseLocalImgHref(href);
        if (!parsed) return esc(text || '');
        if (parsed.isPdf) return renderPdfCardHtml(parsed.path, text || '', parsed.page);
        return `<img class="md-img" src="${esc(localImgURL(parsed.path) + '?v=' + imgRev)}" alt="${esc(text || '')}" data-path="${esc(parsed.path)}" loading="lazy">`;
      },
      table(token) {
        // 外面包一層可以左右捲的框
        let h = '<div class="tbl"><table><thead><tr>';
        for (const c of token.header) h += this.tablecell(c);
        h += '</tr></thead><tbody>';
        for (const row of token.rows) { h += '<tr>'; for (const c of row) h += this.tablecell(c); h += '</tr>'; }
        return h + '</tbody></table></div>';
      },
      // 儲存格照 marked 預設輸出（<td>／<th>，有對齊就帶 align），16 字以內的短格多加 class nw（CSS 整格不換行）。
      // 門檻 16 的理由：800px 下 13–16 字的第一欄（例如「2025/12/02（星期三上）」）也要單行，否則會被擠成 2–3 行；
      // 窄視窗下 nowrap 的格子寬於欄位時，表格在 .tbl 內橫向捲動，不撐出整頁。
      tablecell(c) {
        const html = marked.Renderer.prototype.tablecell.call(this, c);
        return [...(c.text || '').trim()].length <= 16 ? html.replace(/^<(td|th)/, '<$1 class="nw"') : html;
      },
    },
  });
  md._hl = 'sync';

  const LANG_ALIAS = { sh: 'bash', zsh: 'bash', shell: 'bash', console: 'bash', js: 'javascript', jsx: 'javascript', ts: 'typescript', tsx: 'typescript', py: 'python', rb: 'ruby', yml: 'yaml', md: 'markdown', objc: 'objectivec', 'objective-c': 'objectivec', html: 'xml', plist: 'xml', svg: 'xml', kt: 'kotlin', rs: 'rust', 'c++': 'cpp', h: 'c', hpp: 'cpp', m: 'objectivec', cs: 'csharp', jsonc: 'json', diff: 'diff', patch: 'diff', toml: 'ini', conf: 'ini', text: 'plaintext', txt: 'plaintext' };
  function hlLang(lang) {
    if (!lang || !window.hljs) return null;
    lang = lang.toLowerCase();
    lang = LANG_ALIAS[lang] || lang;
    return hljs.getLanguage(lang) ? lang : null;
  }
  const EXT_LANG = { swift: 'swift', py: 'python', js: 'javascript', mjs: 'javascript', cjs: 'javascript', ts: 'typescript', tsx: 'typescript', jsx: 'javascript', json: 'json', md: 'markdown', sh: 'bash', zsh: 'bash', bash: 'bash', rb: 'ruby', go: 'go', rs: 'rust', c: 'c', h: 'c', m: 'objectivec', mm: 'objectivec', cpp: 'cpp', cc: 'cpp', hpp: 'cpp', java: 'java', kt: 'kotlin', css: 'css', scss: 'scss', less: 'less', html: 'xml', xml: 'xml', plist: 'xml', svg: 'xml', yml: 'yaml', yaml: 'yaml', toml: 'ini', ini: 'ini', sql: 'sql', lua: 'lua', php: 'php', pl: 'perl', r: 'r', cs: 'csharp', diff: 'diff', mk: 'makefile', makefile: 'makefile' };
  const langFromPath = (p) => { const m = String(p || '').toLowerCase().match(/(?:\.([a-z0-9]+)|\/(makefile))$/); return m ? EXT_LANG[m[1] || m[2]] || null : null; };

  function highlightTo(code, text, lang) {
    const l = hlLang(lang);
    if (l && text.length < 200000) {
      try { code.innerHTML = hljs.highlight(text, { language: l, ignoreIllegals: true }).value; code.classList.add('hljs'); return; } catch (_) {}
    }
    code.textContent = text;
  }
  // 'sync'：馬上上色；'lazy'：捲到看得到才上色（接回舊對話時用）；'none'：不上色（串流中的大段程式碼）
  // 複製鈕的圖示（兩張卡；按了換成打勾一下）：程式碼區右上角、每輪回覆最下面共用
  const COPY_ICON = '<svg class="ic-copy" viewBox="0 0 16 16" aria-hidden="true"><rect x="5.5" y="5.5" width="8.5" height="8.5" rx="1.6"/><path d="M10.5 3.2V3A1.5 1.5 0 0 0 9 1.5H3A1.5 1.5 0 0 0 1.5 3v6A1.5 1.5 0 0 0 3 10.5h.2"/></svg><svg class="ic-done" viewBox="0 0 16 16" aria-hidden="true"><path d="M3 8.5l3.2 3.2L13 4.8"/></svg>';
  // 引用鈕沿用複製鈕的 16px 線條圖示規格。
  const QUOTE_ICON = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="M6.5 3.5H4A2 2 0 0 0 2 5.5v2A2 2 0 0 0 4 9.5h2.5v-4A2 2 0 0 0 4.5 3.5M14 3.5h-2.5a2 2 0 0 0-2 2v2a2 2 0 0 0 2 2H14v-4a2 2 0 0 0-2-2" transform="translate(0 1)"/></svg>';
  function codeBlockHtml(text, lang, mode) {
    if (lang === 'plot' && window.wbPlot) {
      return `<div class="plot">${window.wbPlot.svg(text)}<details><summary>plot</summary><pre><code>${esc(text)}</code></pre></details></div>`;
    }
    const l = hlLang(lang);
    const label = lang ? esc(lang) : '';
    let body;
    if (l && mode === 'sync' && text.length < 60000) {
      try { body = hljs.highlight(text, { language: l, ignoreIllegals: true }).value; } catch (_) { body = esc(text); }
      return `<div class="code"><div class="code-h"><span class="code-l">${label}</span><button class="copy icon-btn" type="button" title="${L('複製')}" aria-label="${L('複製')}">${COPY_ICON}</button></div><pre><code class="hljs">${body}</code></pre></div>`;
    }
    const lazy = l && mode === 'lazy' ? ` data-hl="${l}"` : '';
    return `<div class="code"><div class="code-h"><span class="code-l">${label}</span><button class="copy icon-btn" type="button" title="${L('複製')}" aria-label="${L('複製')}">${COPY_ICON}</button></div><pre><code${lazy}>${esc(text)}</code></pre></div>`;
  }
  const lazyHl = new IntersectionObserver((entries) => {
    for (const en of entries) {
      if (!en.isIntersecting) continue;
      const c = en.target;
      lazyHl.unobserve(c);
      const lang = c.dataset.hl;
      delete c.dataset.hl;
      highlightTo(c, c.textContent, lang);
    }
  }, { rootMargin: '600px 0px' });

  // 插入 DOM 後的小處理：路徑可點、延後上色
  function decorate(node) {
    if (node.nodeType !== 1) return;
    for (const c of node.querySelectorAll('code[data-hl]')) lazyHl.observe(c);
    for (const c of node.querySelectorAll('code')) {
      if (c.parentElement.tagName === 'PRE' || c.closest('a')) continue;
      const t = c.textContent.trim();
      if (looksLikePath(t)) markCodePath(c, t);
      else if (looksAbsPath(t) || looksRelPath(t)) askPath('e:' + (looksAbsPath(t) ? '' : S.cwd) + '|' + t, { path: t }, (hit) => { if (hit) markCodePath(c, t); });
    }
    // 沒包反引號的完整路徑（不碰程式碼、連結、已經是路徑的地方、PDF 預覽卡）
    const tw = document.createTreeWalker(node, NodeFilter.SHOW_TEXT, {
      acceptNode: (n) => !/[~/]/.test(n.nodeValue) || n.parentElement.closest('code, pre, a, .path, .path-wait, kbd, .md-pdf')
        ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT,
    });
    const texts = [];
    while (tw.nextNode()) texts.push(tw.currentNode);
    texts.forEach(linkBareText);
    // 逐字輸出時同一段一直重畫，圖是重新建的：已經載過的當場就框，等 load 事件會先畫出一格沒有框的
    for (const img of node.querySelectorAll('img.md-img')) if (img.complete && img.naturalWidth) edgeImage(img);
    initPdfCards(node);
  }

  function renderMarkdownHtml(src, hlMode) {
    md._hl = hlMode;
    try {
      const math = window.wbMath;
      if (!math) return md.parse(src);
      const protectedMath = math.protect(src);
      return math.restore(md.parse(protectedMath.text), protectedMath.items);
    } catch (e) { return `<p>${esc(src)}</p>`; } finally { md._hl = 'sync'; }
  }
  // 一般文字，只把數學式畫出來（選擇題用）：其他符號照原樣，不當 Markdown
  function setMathText(node, text) {
    text = String(text ?? '');
    try {
      const { text: safe, items } = window.wbMath.protect(text);
      if (items.length) {
        node.innerHTML = window.wbMath.restore(esc(safe), items);
        node.setAttribute('role', 'text');      // 數學式的圖形對 VoiceOver 是藏起來的：念原文
        node.setAttribute('aria-label', text);
        return;
      }
    } catch (_) {}
    node.textContent = text;
  }
  // 同一頁裡網址相同的圖，WebKit 直接重用記憶體裡那張（不再問 App，no-store 也沒用）：檔案換過內容仍顯示舊圖。
  // 所以每則訊息的圖片網址帶自己的編號：新訊息一定重讀檔；同一則重畫（逐字出現）、捲來捲去都不重讀
  let imgRev = 0, imgSeq = 0;
  function useImgRev(container) { imgRev = container._imgRev || (container._imgRev = ++imgSeq); }
  function setMarkdown(container, src, hlMode = 'sync') {
    useImgRev(container);
    container.innerHTML = renderMarkdownHtml(src, hlMode);
    decorate(container);
  }

  // ───────────────────────── 對話脈絡（主對話／子代理） ─────────────────────────
  class Ctx {
    constructor(container, main) {
      this.container = container;
      this.main = main;
      this.turn = null;
      this.msgs = new Map();   // message.id → {blocks:[], byIndex: Map}
      this.curMsg = null;
      this.replyTime = null;
      this.turnTime = null;
      this.onStep = null;      // 子代理：有新工具時通知 Task 卡片
      this.owner = null;       // 子代理：這是哪張卡片的步驟區
      this.older = null;       // 往上補載中：這裡先收較早的內容，收完整批插到最前面
    }
    // 目前這一則還在容器裡就回傳它。看容器、不看有沒有掛上畫面：往上補載時整頁先排在暫存區
    here() { return this.turn && this.container.contains(this.turn) ? this.turn : null; }
    getTurn() {
      if (!this.main) return this.container;
      if (!this.here()) {
        this.turn = el('section', 'turn assistant');
        this.turn._past = S.historyMode;      // 從紀錄畫出來的，不是即時長出來的
        this.turn.dataset.qid = this.quoteID || '';
        if (this.turnTime) this.turn.dataset.time = this.turnTime;
        this.container.appendChild(this.turn);
        if (!S.bulk && !S.historyMode) scheduleTimeline('append', false);
      }
      return this.turn;
    }
    // 工具卡片、思考列放進「步驟組」；子代理裡不分組
    stepParent() {
      if (!this.main) return this.container;
      const turn = this.getTurn();
      if (!this.group || this.group.ended || this.group.el.parentElement !== turn) this.group = new StepGroup(turn);
      return this.group.list;
    }
    addStep(item) { if (this.main && this.group) { item.group = this.group; this.group.add(item); } }
    // 文字段落、選擇題、提示：把目前的步驟組切斷（結束的組會自動收起）
    breakParent() { this.closeGroup(false); return this.getTurn(); }
    closeGroup(forced) {
      const g = this.group;
      if (!g) return;
      this.group = null;
      g.end(forced);
    }
    endTurn() { this.closeGroup(false); if (this.main && this.turn) addTurnCopy(this.turn, this.replyTime); this.turn = null; this.quoteID = null; this.replyTime = null; this.turnTime = null; }
    msg(id) {
      id = id || this.curMsg || '_';
      let m = this.msgs.get(id);
      if (!m) { m = { blocks: [], byIndex: new Map(), ignoredIndices: new Set(), completedFromHistory: false }; this.msgs.set(id, m); }
      return m;
    }
  }
  // 補載前就有的子代理卡又收到較早的步驟：先畫到旁邊，finishOlder 再整批插到現有步驟前面（順序才是由舊到新）
  function beginOlder(card) {
    const ctx = card.sub;
    if (ctx.older) return;
    ctx.older = { box: el('div'), last: null, card };
    ctx.container = ctx.older.box;
    S.olderCtx.push(ctx);
  }
  // 頁是照筆數切的，常切在一則回覆中間：older（舊頁最後一則）和 turn（原本最上面那則）中間沒有別的東西，其實是同一則。
  // 留下 turn（可能還在長），把 older 的內容接到它前面；open＝older 結尾還沒結束的步驟組
  function joinTurn(older, open, turn) {
    const kids = [...turn.children], first = kids.find((n) => !n.matches('.agents')), next = first && first._grp;
    if (open && next) {
      // 使用者正在看的這組留在原地，只搬它旁邊的
      const old = [...older.childNodes], at = old.indexOf(open.el);
      next.el.after(...old.slice(at + 1), ...kids.slice(0, kids.indexOf(first)));
      next.takeBefore(open);
      // 兩頁各有一組補的子代理卡，現在相鄰了：也併成一組
      for (let a; (a = next.el.nextElementSibling) && a._agents && a.nextElementSibling && a.nextElementSibling._agents;) a.nextElementSibling._agents.takeBefore(a._agents);
    }
    for (const n of older.querySelectorAll('.md')) if (n._tb && n._tb.turn === older) n._tb.turn = turn;
    turn.prepend(...older.childNodes);
    older.remove();
    if (!turn.dataset.time && older.dataset.time) turn.dataset.time = older.dataset.time;
    // 識別照一次載入時的：用第一筆的。已經被引用的不換，不然引用會對不到
    const was = turn.dataset.qid, id = older.dataset.qid;
    turn._ids = [...(turn._ids || []), was, id];      // 送出去的訊息記的可能是其中任何一個
    if (id && !selectedQuotes.has(was)) {
      if (S.pinnedActive && S.pinnedActive.id === turn.dataset.tlid) S.pinnedActive.id = id;
      turn.dataset.qid = id;
      delete turn.dataset.tlid;
    }
    invalidateTimelineTurn(turn);
    if (turn !== S.ctxMain.turn) addTurnCopy(turn, turn.dataset.time);
  }
  function finishOlder() {
    for (const ctx of S.olderCtx.splice(0)) {
      const { box, last, card } = ctx.older;
      ctx.older = null;
      ctx.container = card.subEl;
      if (!card.lastStep) card.lastStep = last;
      keepAnchor(card.el, () => card.subEl.prepend(...box.childNodes));
      card.refreshHead();
    }
  }
  function ctxFor(o) {
    const pid = o && o.parent_tool_use_id;
    if (!pid) return S.ctxMain;
    const own = S.tools.get(pid);
    const card = own && own.sub ? own : orphanCard(pid, o);
    if (S.hadBefore && S.hadBefore.has(card)) beginOlder(card);
    // 結束後又被續用（SendMessage）：重新開始轉；只認它自己的輸出，工具結果可能是結束後才到的
    if (card.bg && card.state !== 'running' && !S.historyMode && (o.type === 'assistant' || o.type === 'stream_event')) { card.setState('running'); card.refreshHead(); }
    return card.sub;
  }

  // ───────────────────────── 找不到父卡片的子代理 ─────────────────────────
  // 對話壓縮、重開或只載入最近一段之後，原本的 Agent 卡不在畫面上，背景子代理卻還在跑（或被 SendMessage 續用）：
  // 替它補一張收著的卡，步驟都進那張，不混進主聊天。不放進步驟組，所以也不影響主聊天的收合。
  function orphanTitle(pid, o) {
    const sent = S.tools.get(pid);
    return S.agentDesc.get(pid) || (sent && sent.input && S.agentDesc.get(sent.input.to || sent.input.recipient)) || (o && (o.task_description || o.agent_description)) || '';
  }
  // 大括號「{」：上下兩端和中間的彎角大小固定，只有兩段直線跟著整組的高度伸縮（chat.css），線一樣粗
  function brace() {
    const NS = 'http://www.w3.org/2000/svg', svg = document.createElementNS(NS, 'svg');
    const add = (to, tag, a) => { const n = to.appendChild(document.createElementNS(NS, tag)); for (const k in a) n.setAttribute(k, a[k]); return n; };
    svg.setAttribute('class', 'brace');
    svg.setAttribute('aria-hidden', 'true');
    add(svg, 'path', { d: 'M11 .75 Q5.75 .75 5.75 7' });
    add(svg, 'rect', { class: 'up', x: 5, y: 7, width: 1.5 });
    add(add(svg, 'svg', { y: '50%', overflow: 'visible' }), 'path', { d: 'M5.75 -6 Q5.75 0 .75 0 Q5.75 0 5.75 6' });
    add(svg, 'rect', { class: 'down', x: 5, width: 1.5 });
    add(add(svg, 'svg', { y: '100%', overflow: 'visible' }), 'path', { d: 'M5.75 -7 Q5.75 -.75 11 -.75' });
    return svg;
  }
  // 連續的補卡放同一組：兩張以上左邊畫一個大括號、每張壓成一列，整組約兩張卡的高度；只有一張時跟原本一樣。
  // 五張以上先放四列（等你的、執行中的在前），其餘收成「還有 N 個」；等你的和你自己點開的一定看得到
  class AgentGroup {
    constructor(host) {
      this.cards = [];
      this.all = false;
      this.el = host.appendChild(el('div', 'agents'));
      this.el._agents = this;
      this.el._past = S.historyMode;
      this.el.appendChild(brace());
      this.moreEl = this.el.appendChild(el('button', 'agents-more'));
      this.moreEl.type = 'button';
      this.moreEl.hidden = true;
      this.moreEl.addEventListener('click', () => { this.all = !this.all; this.refresh(); });
      S.agentGroups.add(this);
    }
    add(card) { this.el.insertBefore(card.el, this.moreEl); this.cards.push(card); card.agents = this; this.refresh(); }
    remove(card) {
      this.cards = this.cards.filter((c) => c !== card);
      card.agents = null;
      card.el.remove();
      if (this.cards.length) this.refresh(); else { S.agentGroups.delete(this); this.el.remove(); dropEmptySegs(); }
    }
    // 往上補載後，前一頁結尾的組接在這組前面：併成一組
    takeBefore(older) {
      for (const c of older.cards) { this.el.insertBefore(c.el, this.cards[0].el); c.agents = this; }
      this.cards = [...older.cards, ...this.cards];
      this.all = this.all || older.all;
      S.agentGroups.delete(older);
      older.el.remove();
      this.refresh();
    }
    refresh() {
      const many = this.cards.length > 1, over = this.cards.length > 4;
      for (const c of this.cards) {
        const needs = many ? waitingFor(c) : '';
        if (c.needs !== needs) { c.needs = needs; c.el.classList.toggle('needs', !!needs); c.refreshHead(); }
      }
      const rank = (c) => c.needs ? 0 : { running: 1, error: 2, denied: 2, stopped: 3 }[c.state] || 4;
      const order = over ? [...this.cards].sort((a, b) => rank(a) - rank(b)) : this.cards;   // sort 是穩定的：同一類照出現順序
      const shown = new Set(order.filter((c, i) => !over || this.all || i < 4 || c.needs || c.open));
      const hidden = this.cards.length - shown.size;
      const sig = [many, over, this.all, hidden, ...order.map((c) => c.id + (shown.has(c) ? '+' : '-'))].join();
      if (sig === this.sig) return;
      this.sig = sig;
      keepAnchor(this.el, () => {
        this.el.classList.toggle('many', many);
        this.el.classList.toggle('over', over);
        order.forEach((c, i) => { c.el.style.order = over ? i : ''; c.el.classList.toggle('folded', !shown.has(c)); });
        this.moreEl.hidden = !over || !(hidden || this.all);
        this.moreEl.textContent = this.all ? L('收起') : L`還有 ${hidden} 個`;
        this.moreEl.setAttribute('aria-expanded', String(this.all));
      });
      alignBgLine();
    }
  }
  // 這張卡（或它底下的子代理）有沒有在等使用者：有就回要顯示的字
  function waitingFor(card) {
    for (const p of S.perms.values()) {
      if (!p.pending) continue;
      for (let ctx = p.ctx; ctx; ctx = ctx.owner && ctx.owner.ctx) if (ctx === card.sub) return p instanceof AskCard ? L('等你回覆') : L('等你允許');
    }
    return '';
  }
  function refreshAgentGroups() { for (const g of S.agentGroups) g.refresh(); alignBgLine(); }
  // 等你處理的卡片、除了它們沒有別的內容的輪次或整段
  const blank = (n) => n.matches('.perm.pending, .ask.pending') || ((n.matches('.turn.assistant') || segs.has(n)) && [...n.children].every(blank));
  // 容器最後面（edge＝'last'）或最前面（'first'）是不是一組補卡：空的輪次、等你處理完就會消失的卡片不算隔開
  function agentGroupAt(box, edge) {
    const next = edge === 'last' ? 'previousElementSibling' : 'nextElementSibling';
    for (let n = box[edge + 'ElementChild']; n; n = n[next]) {
      if (n._agents) return n._agents;
      if (blank(n)) continue;
      return n.matches('.turn.assistant') || segs.has(n) ? agentGroupAt(n, edge) : null;
    }
    return null;
  }
  function orphanCard(pid, o) {
    let card = S.orphans.get(pid);
    if (card) return card;
    const turn = S.ctxMain.here();
    const group = agentGroupAt(log, 'last') || new AgentGroup(turn || log);
    const host = group.el;
    card = new ToolCard({ quiet: true, stepParent: () => host, breakParent: () => host, addStep() {} }, pid, 'Agent', { description: orphanTitle(pid, o), subagent_type: (o && o.subagent_type) || undefined });
    card.inputDone = true;
    card.bg = true;
    S.orphans.set(pid, card);
    group.add(card);
    stick();
    return card;
  }
  // 子代理的編號 → 描述：從 Agent 的結果、背景工作事件學到。之後「傳訊息給…」和補的卡片就寫得出名字
  function learnAgent(id, desc, toolId) {
    if (id && toolId) S.agentTool.set(id, toolId);
    if (!desc) return;
    if (toolId) S.agentDesc.set(toolId, desc);
    if (id && S.agentDesc.get(id) !== desc) {
      S.agentDesc.set(id, desc);
      for (const c of S.tools.values()) if (c.name === 'SendMessage') c.refreshHead();
    }
    renameOrphans();
  }
  function renameOrphans() {
    for (const [pid, c] of S.orphans) {
      const d = c.input.description ? '' : orphanTitle(pid);
      if (d) { c.input = { ...c.input, description: d }; c.refreshHead(); }
    }
  }
  // 主聊天提到的對象：是子代理編號就換成描述，查不到寫「子代理」；聊天室名字照原樣
  function agentLabel(to) {
    to = String(to || '');
    return S.agentDesc.get(to) || (/^a[0-9a-f]{6,}$/i.test(to) ? L('子代理') : to);
  }
  // 往上捲載入到原本的 Agent 卡：把補的那張已經收到的步驟整個搬過去，補的拿掉（不會兩張、步驟也不漏）
  function adoptOrphans() {
    for (const [pid, o] of [...S.orphans]) {
      const real = S.tools.get(pid);
      if (!real || !real.sub || real === o) continue;
      S.orphans.delete(pid);
      // 原本的卡可能已經有同一頁較早的步驟：放在前面，再接補的那張（還在收新步驟，容器沿用它的）
      o.subEl.prepend(...real.subEl.childNodes);
      for (const [id, m] of real.sub.msgs) {
        for (const b of m.blocks) if (b.ctx) b.ctx = o.sub;
        const later = o.sub.msgs.get(id);
        if (later) later.blocks.unshift(...m.blocks); else o.sub.msgs.set(id, m);
      }
      real.subEl.replaceWith(o.subEl);
      real.subEl = o.subEl;
      real.sub = o.sub;
      real.sub.owner = real;
      real.sub.onStep = (c) => real.countStep(c);
      real.steps += o.steps;
      real.lastStep = o.lastStep || real.lastStep;
      if (o.finalEl.classList.contains('has')) { real.finalEl.replaceWith(o.finalEl); real.finalEl = o.finalEl; }
      real.bg = true;
      if (o.userToggled && o.open && !real.open) real.toggle();
      o.agents.remove(o);
      if (o.state === 'running' || o.state === 'error') real.setState(o.state);   // 原本的卡只記得「已送出」：還在跑、失敗要帶過去
      real.refreshHead();
    }
    renameOrphans();
  }
  // 補的（或接手過的）子代理卡結束：連同裡面沒等到結果的步驟都停下來，不要一直轉。等你允許的不動
  // told＝引擎明確說了結果（task_notification）：清單清空、一輪結束時推定的「完成」可能先到，以明確的為準
  function endSub(card, state, summary, told) {
    if (!card || !card.bg) return;
    if (summary) { card.finalEl.classList.add('has'); setMarkdown(card.finalEl, summary); }
    for (const c of S.tools.values()) if (c !== card && c.setState && c.state === 'running' && card.subEl.contains(c.el)) { c.setState('stopped'); c.refreshHead(); }
    for (const m of card.sub.msgs.values()) for (const b of m.blocks) { if (b.type === 'text' && !b.final) b.finish(); else if (b.type === 'thinking' && !b.final) b.finish(null, true); }
    if (card.state === 'running' || (told && card.state !== state)) { card.setState(state); card.refreshHead(); }
  }
  const bgCards = () => [...S.orphans.values(), ...[...S.tools.values()].filter((c) => c.bg)];
  function endAllSubs(state) { eachRecord('子代理收尾', bgCards(), (c) => { if (c.state === 'running') endSub(c, state); }); }
  // 一輪結束後主聊天不會再有執行中的工具：之前因為「還在跑」而攤開的組重新判斷一次
  function settleGroups() {
    if (!S.bgCount) endAllSubs('done');
    for (const g of [...S.openGroups]) g.end(true);
  }

  // ───────────────────────── 步驟組：連續的工具卡片＋思考列，結束後收成一行 ─────────────────────────
  const reducedMotion = () => { try { return window.matchMedia('(prefers-reduced-motion: reduce)').matches; } catch (_) { return false; } };
  // 改變某個元素的高度時，別讓使用者正在看的位置跑掉：
  // 跟到底 → 改完再貼底；元素頂端在畫面上方（使用者在看它下面的東西）→ 補回高度差
  function keepAnchor(node, change) {
    const g = segOf(node);
    if (S.bulk || (g && !g._on)) { change(); return; }      // 略過的段：高度等它靠近畫面時再補
    if (S.following && !S.jumping) { change(); stick(); return; }
    const r0 = node.getBoundingClientRect();
    if (r0.top >= 0) { change(); return; }
    change();
    const d = node.getBoundingClientRect().bottom - r0.bottom;
    if (Math.abs(d) > 0.5) { const s = sc(); s.scrollTop += d; S.lastScrollTop = s.scrollTop; }
  }
  const STEP_KIND = { Bash: 'bash', Read: 'read', Write: 'write', Edit: 'edit', MultiEdit: 'edit', NotebookEdit: 'edit', Grep: 'search', Glob: 'search', WebFetch: 'web', WebSearch: 'web', Task: 'agent', Agent: 'agent', TodoWrite: 'todo' };
  class StepGroup {
    constructor(turn) {
      this.tools = [];
      this.ended = false;
      this.forced = false;
      this.manual = null;     // 使用者點過：true＝展開、false＝收起
      this.collapsed = false;
      this.mode = '';
      this.born = S.historyMode ? S.batch : -1;
      this.el = turn.appendChild(el('div', 'grp'));
      this.el._grp = this;
      this.head = null;       // 摘要列：有兩步以上、要收起時才建
      this.list = this.el.appendChild(el('div', 'grp-list'));
    }
    buildHead() {
      this.head = this.el.insertBefore(el('div', 'grp-h'), this.list);
      this.head.tabIndex = 0;
      this.head.setAttribute('role', 'button');
      this.head.setAttribute('aria-expanded', String(!this.collapsed));
      this.head.appendChild(el('span', 'ti'));
      this.sum = this.head.appendChild(el('span', 'grp-sum'));
      this.meta = this.head.appendChild(el('span', 'grp-meta'));
      this.head.appendChild(el('span', 'chev'));
      this.head.addEventListener('click', () => this.toggle());
      this.head.addEventListener('keydown', (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); this.toggle(); } });
    }
    add(item) { if (item instanceof ToolCard) this.tools.push(item); if (this.ended) this.refresh(); }
    // 往上補載後，前一頁結尾的步驟接在這組前面：併成一組
    takeBefore(older) {
      // 只有一步時卡片直接看得到：使用者點開了、正在反白或有焦點，或這組正是因為在眼前而先不收的，併成一組後照樣攤開
      if (S.deferred.has(this) || (this.mode === 'single' && (this.tools.some((t) => t.userToggled && t.open) || inUse()(this.el)))) this.manual = true;
      for (const n of older.list.children) if (n._think) n._think.group = this;
      for (const t of older.tools) t.group = this;
      this.list.prepend(...older.list.childNodes);
      this.tools = [...older.tools, ...this.tools];
      S.openGroups.delete(older);
      older.el.remove();
      this.refresh();
    }
    end(forced) {
      if (forced) this.forced = true;
      this.ended = true;
      this.refresh();
    }
    changed() { if (this.ended) this.refresh(); }   // 組裡的工具狀態變了
    refresh() {
      const n = this.tools.length;
      const mode = n >= 2 ? 'multi' : n === 1 ? 'single' : 'none';
      if (mode !== this.mode) {
        if (this.mode) this.el.classList.remove(this.mode);
        this.el.classList.add(mode);
        this.mode = mode;
      }
      if (!this.ended || mode === 'none') return;
      // 有工具在等允許就一定展開；一輪還沒結束時，還在跑的工具也讓它展開
      const active = this.tools.some((t) => t.state === 'waiting' || (!this.forced && t.state === 'running' && !t.bg));   // bg＝背景子代理的進度，不算主聊天還在跑
      if (active) S.openGroups.add(this); else S.openGroups.delete(this);
      const want = active ? false : this.manual != null ? !this.manual : true;
      // 會改變高度的 class 都放進 pre，讓 keepAnchor 先量到改變前的位置
      const pre = () => {
        this.el.classList.add('ended');
        this.el.classList.toggle('active', active);   // 還在跑：照進行中的樣子逐條顯示，不出摘要列
        if (mode === 'multi') this.renderHead();
      };
      const fresh = S.historyMode && this.born === S.batch;   // 同一批裡才長出來的：還沒畫到畫面上
      S.deferred.delete(this);
      if (want && !this.collapsed && this.manual == null && mode === 'multi' && !fresh && !S.bulk && !(S.following && !S.jumping)) {
        // 使用者往上捲、這組就在眼前，而且收起後頁面會短到捲動位置被往下拉 → 先別收
        const r = this.el.getBoundingClientRect();
        const pull = Math.min(sc().scrollTop, this.list.offsetHeight - 32 - distFromBottom());   // 收起後會被往下拉多少
        if (r.top >= 0 && r.top < window.innerHeight && pull > 2) {
          keepAnchor(this.el, pre);
          S.deferred.add(this);
          return;
        }
      }
      const b = S.bulk;
      if (fresh) S.bulk = true;
      if (want !== this.collapsed) this.setCollapsed(want, !S.bulk, pre);
      else keepAnchor(this.el, pre);
      S.bulk = b;
    }
    renderHead() {
      if (!this.head) this.buildHead();
      const c = { bash: 0, read: new Set(), write: new Set(), edit: new Set(), search: 0, web: 0, agent: 0, todo: 0, other: 0 };
      let fail = 0, denied = 0, stopped = 0, running = 0;
      for (const t of this.tools) {
        const k = STEP_KIND[t.name] || 'other';
        const key = t.input.file_path || t.input.notebook_path || t.id;
        if (c[k] instanceof Set) c[k].add(key); else c[k]++;
        if (t.state === 'error') fail++;
        else if (t.state === 'denied') denied++;
        else if (t.state === 'stopped') stopped++;
        else if (t.state === 'running' || t.state === 'waiting') running++;
      }
      const sz = (v) => (v instanceof Set ? v.size : v);
      // 跟 Claude Code 一樣用英文：Ran 1 shell command, read 2 files
      const parts = [];
      const n = (k, one, many) => `${k} ${k === 1 ? one : many}`;
      if (c.bash) parts.push(`Ran ${n(c.bash, 'shell command', 'shell commands')}`);
      if (sz(c.read)) parts.push(`Read ${n(sz(c.read), 'file', 'files')}`);
      if (sz(c.edit)) parts.push(`Edited ${n(sz(c.edit), 'file', 'files')}`);
      if (sz(c.write)) parts.push(`Wrote ${n(sz(c.write), 'file', 'files')}`);
      if (c.search) parts.push(`Searched for ${n(c.search, 'pattern', 'patterns')}`);
      if (c.web) parts.push(`Fetched ${n(c.web, 'web page', 'web pages')}`);
      if (c.agent) parts.push(`Ran ${n(c.agent, 'agent', 'agents')}`);
      if (c.todo) parts.push('Updated todos');
      if (c.other) parts.push(`Used ${n(c.other, 'tool', 'tools')}`);
      this.sum.textContent = parts.map((p, i) => (i ? p[0].toLowerCase() + p.slice(1) : p)).join(', ');
      const bad = [];
      if (fail) bad.push(`${fail} failed`);
      if (denied) bad.push(`${denied} denied`);
      let meta = bad.join(', ');
      if (!meta && stopped) meta = 'stopped';
      if (!meta && running) meta = `${running} running`;
      this.meta.textContent = meta;
      const st = bad.length ? 'bad' : stopped ? 'stop' : running ? 'run' : 'ok';
      if (st !== this.st) { if (this.st) this.el.classList.remove(this.st); this.el.classList.add(st); this.st = st; }
    }
    toggle() {
      if (this.mode !== 'multi' || !this.ended || this.el.classList.contains('active')) return;
      const expanding = this.collapsed;
      this.manual = expanding;   // 收著就展開，反之亦然
      // 使用者自己點開：摘要列留在原地，不要被「跟到底」帶走
      if (expanding && S.following && !S.magnet) { S.following = false; S.jumping = false; }
      this.setCollapsed(!this.collapsed, true);
      updateJump();
    }
    setCollapsed(c, anim, pre) {
      this.collapsed = c;
      const L = this.list;
      clearTimeout(this._animT);
      if (this._animEnd) this._animEnd();
      const apply = () => {
        if (pre) pre();
        this.el.classList.toggle('collapsed', c);
        if (this.head) this.head.setAttribute('aria-expanded', String(!c));
      };
      // 只在看得到的地方、而且是整組收合時才做動畫；畫面外的直接切換（並補回捲動位置）
      let doAnim = anim && this.mode === 'multi' && !reducedMotion();
      if (doAnim && !(S.following && !S.jumping)) {
        const r = this.el.getBoundingClientRect();
        doAnim = r.top >= 0 && r.top < window.innerHeight;
      }
      if (!doAnim) { keepAnchor(this.el, apply); return; }
      this.el.classList.add('anim');      // 動畫期間清單保持顯示
      const from = c ? L.offsetHeight : 0;
      apply();
      L.style.height = '';
      const to = c ? 0 : L.offsetHeight;
      L.style.overflow = 'hidden';
      L.style.height = from + 'px';
      L.style.opacity = c ? '1' : '0';
      void L.offsetHeight;
      L.style.transition = 'height .2s ease, opacity .16s ease';
      L.style.height = to + 'px';
      L.style.opacity = c ? '0' : '1';
      const done = () => {
        this._animEnd = null;
        clearTimeout(this._animT);
        L.removeEventListener('transitionend', onEnd);
        L.style.transition = L.style.height = L.style.opacity = L.style.overflow = '';
        this.el.classList.remove('anim');
        stick();
      };
      const onEnd = (e) => { if (e.target === L && e.propertyName === 'height') done(); };
      L.addEventListener('transitionend', onEnd);
      this._animEnd = done;
      this._animT = setTimeout(done, 320);
    }
  }

  // ───────────────────────── 文字區塊（逐字出現、只重畫最後一段） ─────────────────────────
  class TextBlock {
    constructor(parent, animate) {
      this.type = 'text';
      this.turn = parent && parent.classList && parent.classList.contains('turn') ? parent : null;
      this.el = parent.appendChild(el('div', 'md'));
      this.el._tb = this;    // 「複製」整段回覆時拿原文（Markdown）
      this.raw = '';
      this.shown = 0;
      this.final = false;
      this.done = false;
      this.animate = animate;
      this.parts = [];       // [{key, nodes}]
      invalidateTimelineTurn(this.turn);
    }
    append(t) {
      const prevLen = this.raw.length;
      this.raw += t;
      this.kick();
      if (this.raw.length !== prevLen && this.turn) {
        invalidateTimelineTurn(this.turn);
        if (prevLen < 160 && !S.bulk && !S.historyMode) scheduleTimeline('update', false);
      }
    }
    setFull(t, isFinal) {
      const prevRaw = this.raw;
      if (typeof t === 'string' && t.length >= this.raw.length) this.raw = t;
      else if (typeof t === 'string' && !t.startsWith(this.raw)) this.raw = t;
      if (isFinal) this.final = true;
      if (this.raw !== prevRaw && this.turn) {
        invalidateTimelineTurn(this.turn);
        if (prevRaw.length < 160 && !S.bulk && !S.historyMode) scheduleTimeline('update', false);
      }
      if (!this.animate) { this.shown = this.raw.length; this.renderNow(); return; }
      this.kick();
    }
    finish() { this.final = true; if (!this.animate) this.renderNow(); else this.kick(); }
    kick() {
      if (this.done) return;
      // 看不到的頁面系統不給動畫更新：寫完了就直接畫完，不然要等使用者回來才會念
      if (this.final && document.hidden) { this.shown = this.raw.length; this.renderNow(); return; }
      S.animating.add(this);
      scheduleTick();
    }
    renderNow() {
      // 一次畫完（歷史記錄、或打字追上之後）
      this.parts = [];
      setMarkdown(this.el, this.raw, this.lazy ? 'lazy' : 'sync');
      this.el.classList.remove('streaming');
      if (this.final) { this.finished(); S.animating.delete(this); }
    }
    finished() {
      if (!this.done && this.turn) announce(this.spoken());   // 只念主對話的，子代理的不念
      this.done = true;
    }
    // 要念的字：收起來的、圖上的座標、按鈕、標了不念的都不算
    spoken() {
      const c = this.el.cloneNode(true);
      for (const n of c.querySelectorAll('svg, button, [aria-hidden="true"], details:not([open]) > :not(summary)')) n.remove();
      return [...c.childNodes].map((n) => n.textContent).join(' ');
    }
    tick() {
      const backlog = this.raw.length - this.shown;
      if (backlog > 0) {
        // 很長的回覆：每畫一次都要整段重新解析，一秒畫 8 次就好，不然越後面越卡
        const now = performance.now();
        if (this.shown > 8000 && now - (this._lastR || 0) < 120) return true;
        this._lastR = now;
        let step = Math.max(1, Math.ceil(backlog * 0.14));
        if (backlog > 4000) step = backlog; // 太落後就直接追上
        let n = this.shown + step;
        const c = this.raw.charCodeAt(n - 1);
        if (c >= 0xd800 && c <= 0xdbff) n++;
        this.shown = Math.min(n, this.raw.length);
        this.renderPartial(this.raw.slice(0, this.shown), false);
      }
      if (this.shown >= this.raw.length && this.final) {
        this.renderPartial(this.raw, true);
        this.el.classList.remove('streaming');
        this.finished();
        return false;
      }
      this.el.classList.add('streaming');
      return this.shown < this.raw.length; // 還有字要出
    }
    renderPartial(src, isFinal) {
      useImgRev(this.el);
      // 數學式先換成佔位字再切段（和整則轉換同一套），否則串流中的 $…$ 會照原文印出來
      const math = window.wbMath;
      let pm = null;
      if (math) { try { pm = math.protect(src); src = pm.text; } catch (_) { pm = null; } }
      const items = pm && pm.items && pm.items.length ? pm.items : null;
      const unmath = items ? new Map(items.map((it) => [it.token, it.raw])) : null;
      const unmathRe = items ? new RegExp(items.map((it) => it.token).join('|'), 'g') : null;
      const keyOf = (raw) => (items ? raw.replace(unmathRe, (k) => unmath.get(k)) : raw);
      let tokens;
      try { tokens = md.lexer(src); } catch (_) { tokens = [{ type: 'paragraph', raw: src, text: src, tokens: [{ type: 'text', raw: src, text: src }] }]; }
      const links = tokens.links;
      const toks = tokens.filter((t) => t.type !== 'space' && t.type !== 'def');
      const keys = toks.map((t, i) => (i === toks.length - 1 && !isFinal ? '~' : '') + keyOf(t.raw));
      let i = 0;
      while (i < this.parts.length && i < keys.length && this.parts[i].key === keys[i]) i++;
      // 移除變動的部分
      for (let j = this.parts.length - 1; j >= i; j--) for (const n of this.parts[j].nodes) n.remove();
      this.parts.length = i;
      const tpl = document.createElement('template');
      for (let j = i; j < toks.length; j++) {
        const t = toks[j];
        const isTail = keys[j].startsWith('~');
        const list = [t]; list.links = links;
        let mode = 'sync';
        if (isTail && t.type === 'code' && t.text.length > 6000) mode = 'none';
        md._hl = mode;
        let h;
        try { h = md.parser(list); } catch (_) { h = `<p>${esc(keyOf(t.raw))}</p>`; }
        md._hl = 'sync';
        if (items) { try { h = math.restore(h, items); } catch (_) { h = h.replace(unmathRe, (k) => esc(unmath.get(k))); } }
        tpl.innerHTML = h;
        const nodes = [...tpl.content.childNodes].filter((n) => n.nodeType === 1 || n.textContent.trim());
        for (const n of nodes) { this.el.appendChild(n); decorate(n); }
        this.parts.push({ key: keys[j], nodes });
      }
      // 打字中的小圓點放在最後一段文字的尾巴
      const old = this.el.querySelector('.caret');
      if (old) old.classList.remove('caret');
      if (!isFinal) {
        let n = this.el.lastElementChild;
        while (n && n.lastElementChild && /^(OL|UL|LI|BLOCKQUOTE|P|H[1-6]|TABLE|TBODY|THEAD|TR|TD|TH|DIV)$/.test(n.lastElementChild.tagName) && !n.lastElementChild.classList.contains('code')) n = n.lastElementChild;
        if (n && !n.classList.contains('code') && !n.classList.contains('tbl')) n.classList.add('caret');
      }
    }
  }

  let tickScheduled = false;
  function scheduleTick() {
    if (tickScheduled) return;
    tickScheduled = true;
    raf(runTick);
  }
  function runTick() {
    tickScheduled = false;
    let more = false;
    for (const b of S.animating) {
      if (b.done || !b.el.isConnected) { S.animating.delete(b); continue; }
      const keep = b.tick();
      if (b.done) S.animating.delete(b);
      else if (keep) more = true;
    }
    if (more) scheduleTick();
    stick();
  }

  // ───────────────────────── 思考 ─────────────────────────
  class ThinkBlock {
    constructor(ctx, parent, opts = {}) {
      this.ctx = ctx;
      this.type = 'thinking';
      this.redacted = !!opts.redacted;
      this.inline = !this.redacted && !!opts.inline;
      this._live = !!opts.live;
      this.el = parent.appendChild(el('div', 'think' + (this.inline ? ' think-inline' : '') + (this._live ? ' live' : '')));
      this.el._think = this;
      this.text = '';
      this.start = Date.now();
      this.final = false;
      this._raf = 0;
      if (this.inline) {
        this.head = this.el.appendChild(el('div', 'think-tag'));
        this.label = this.head.appendChild(el('span', 'think-l', L('思考中的說明')));
        this.extra = null;
        this.body = this.el.appendChild(el('div', 'think-b'));
      } else {
        this.head = this.el.appendChild(el('button', 'think-h'));
        this.head.type = 'button';
        this.label = this.head.appendChild(el('span', 'think-l', this._live ? 'Thinking…' : 'Thought'));
        this.extra = this.head.appendChild(el('span', 'think-x'));
        this.body = null;
        this.head.addEventListener('click', () => { this.userToggled = true; this.toggle(); });
      }
      this.refresh();
    }
    promote() {
      if (this.inline || this.redacted) return;
      this.inline = true;
      this.el.classList.add('think-inline');
      this.el.classList.remove('has', 'open');
      const tag = el('div', 'think-tag');
      this.label = tag.appendChild(el('span', 'think-l', L('思考中的說明')));
      this.extra = null;
      if (this.head) this.head.replaceWith(tag);
      else this.el.prepend(tag);
      this.head = tag;
      if (!this.body) this.body = this.el.appendChild(el('div', 'think-b'));
      this.body.hidden = false;
      this.body.textContent = this.text;

      const g = this.group;
      if (!g) return;
      this.group = null;
      const turn = g.el.parentElement;
      if (!turn) return;
      const kids = [...g.list.children];
      const idx = kids.indexOf(this.el);
      if (idx < 0) return;
      const before = kids.slice(0, idx);
      const after = kids.slice(idx + 1);
      if (!before.length && !after.length) {
        turn.insertBefore(this.el, g.el);
        g.el.remove();
        S.deferred.delete(g);
        S.openGroups.delete(g);
        if (this.ctx && this.ctx.group === g) this.ctx.group = null;
      } else if (before.length && !after.length) {
        g.el.after(this.el);
        if (this.ctx && this.ctx.group === g) this.ctx.closeGroup(false);
        else g.refresh();
      } else if (!before.length && after.length) {
        turn.insertBefore(this.el, g.el);
        g.refresh();
      } else {
        const g2 = new StepGroup(turn);
        g.el.after(this.el);
        this.el.after(g2.el);
        const afterSet = new Set(after);
        for (const node of after) {
          g2.list.appendChild(node);
          if (node._think) node._think.group = g2;
        }
        const stayTools = [];
        for (const t of g.tools) {
          if (afterSet.has(t.el)) { t.group = g2; g2.tools.push(t); }
          else stayTools.push(t);
        }
        g.tools = stayTools;
        if (this.ctx && this.ctx.group === g) {
          this.ctx.group = g2;
          g.end(false);
        } else {
          g.refresh();
          if (g.ended) g2.end(g.forced);
        }
      }
    }
    // 一個字一個字來的時候不要每次都整段重畫：合併到下一個畫面更新；第一段非空白文字立即升格出步驟列
    append(t) {
      if (!t || this.redacted) return;
      this.text += t;
      if (!this.inline && /\S/.test(this.text)) this.promote();
      if (!this._raf) this._raf = requestAnimationFrame(() => { this._raf = 0; this.refresh(); });
    }
    tokens() {}   // 思考中不顯示進度，想完才顯示花了多久
    setFull(t, durMs, stopped) {
      if (!this.redacted && typeof t === 'string' && t.length >= this.text.length) this.text = t;
      if (!this.inline && !this.redacted && /\S/.test(this.text)) this.promote();
      this.finish(durMs, stopped);
    }
    finish(durMs, stopped) {
      if (this._raf) { cancelAnimationFrame(this._raf); this._raf = 0; }
      if (this.final) { this.refresh(); return; }
      this.final = true;
      this.el.classList.remove('live');
      if (!this.inline) {
        if (durMs != null || this._live) {
          const ms = durMs != null ? durMs : Date.now() - this.start;
          const sec = Math.max(1, Math.round(ms / 1000));
          this.label.textContent = stopped ? `Thought for ${sec}s (interrupted)` : `Thought for ${sec}s`;
        } else {
          this.label.textContent = stopped ? 'Thought (interrupted)' : 'Thought';
        }
        if (this.extra) this.extra.textContent = '';
        if (this.body) { this.body.hidden = true; this.el.classList.remove('open'); }
      }
      this.refresh();
    }
    refresh() {
      if (this.inline) {
        if (this.body) {
          this.body.hidden = false;
          this.body.textContent = this.text;
        }
        if (!this.final && S.following) stick();
        return;
      }
      if (!this.redacted && /\S/.test(this.text)) {
        this.promote();
        return;
      }
      this.el.classList.remove('has');
      if (this.head && this.head.tagName === 'BUTTON') this.head.disabled = true;
    }
    toggle() {
      if (this.inline || this.redacted || !this.text.trim()) return;
      if (!this.body) { this.body = this.el.appendChild(el('div', 'think-b')); this.body.textContent = this.text; }
      else this.body.hidden = !this.body.hidden;
      this.el.classList.toggle('open', !this.body.hidden);
    }
  }

  // ───────────────────────── 差異（diff） ─────────────────────────
  function lineDiff(a, b) {
    // 回傳 [{t:' '|'-'|'+', s}]；小檔用 LCS，大檔退化成全刪全加
    const A = a === '' ? [] : a.split('\n'), B = b === '' ? [] : b.split('\n');
    let pre = 0;
    while (pre < A.length && pre < B.length && A[pre] === B[pre]) pre++;
    let suf = 0;
    while (suf < A.length - pre && suf < B.length - pre && A[A.length - 1 - suf] === B[B.length - 1 - suf]) suf++;
    const a2 = A.slice(pre, A.length - suf), b2 = B.slice(pre, B.length - suf);
    const out = A.slice(0, pre).map((s) => ({ t: ' ', s }));
    if (a2.length * b2.length <= 250000) {
      const n = a2.length, m = b2.length;
      const dp = Array.from({ length: n + 1 }, () => new Uint32Array(m + 1));
      for (let i = n - 1; i >= 0; i--) for (let j = m - 1; j >= 0; j--) dp[i][j] = a2[i] === b2[j] ? dp[i + 1][j + 1] + 1 : Math.max(dp[i + 1][j], dp[i][j + 1]);
      let i = 0, j = 0;
      while (i < n && j < m) {
        if (a2[i] === b2[j]) { out.push({ t: ' ', s: a2[i] }); i++; j++; }
        else if (dp[i + 1][j] >= dp[i][j + 1]) out.push({ t: '-', s: a2[i++] });
        else out.push({ t: '+', s: b2[j++] });
      }
      while (i < n) out.push({ t: '-', s: a2[i++] });
      while (j < m) out.push({ t: '+', s: b2[j++] });
    } else {
      for (const s of a2) out.push({ t: '-', s });
      for (const s of b2) out.push({ t: '+', s });
    }
    for (const s of A.slice(A.length - suf)) out.push({ t: ' ', s });
    return out;
  }
  // hunks: [{oldStart,newStart,lines:[...]}]
  function hunksFromPatch(patch) {
    return (patch || []).map((h) => ({ oldStart: h.oldStart, newStart: h.newStart, lines: h.lines.map((l) => ({ t: l[0] === '+' || l[0] === '-' ? l[0] : ' ', s: l.slice(1) })) }));
  }
  function hunksFromStrings(a, b) {
    const d = lineDiff(a || '', b || '');
    // 只留變動附近 3 行
    const keep = new Array(d.length).fill(false);
    d.forEach((x, i) => { if (x.t !== ' ') for (let k = Math.max(0, i - 3); k <= Math.min(d.length - 1, i + 3); k++) keep[k] = true; });
    const hunks = [];
    let cur = null, o = 1, n = 1;
    d.forEach((x, i) => {
      if (keep[i]) {
        if (!cur) { cur = { oldStart: o, newStart: n, lines: [], gap: false }; hunks.push(cur); }
        cur.lines.push(x);
      } else cur = null;
      if (x.t !== '+') o++;
      if (x.t !== '-') n++;
    });
    return hunks;
  }
  const countHunks = (hunks) => {
    let add = 0, del = 0;
    for (const h of hunks) for (const l of h.lines) { if (l.t === '+') add++; else if (l.t === '-') del++; }
    return { add, del };
  };
  // 工具給的整段 diff 文字（Codex、Copilot 一次改多個檔）→ hunks；沒有行號的 @@ 從 1 開始算
  function hunksFromDiffText(text) {
    const hunks = [];
    let cur = null;
    const src = String(text || '').split('\n');
    const hasHunk = src.some((l) => l.startsWith('@@'));
    for (const l of src) {
      if (l.startsWith('@@')) {
        const m = l.match(/^@@ -(\d+)(?:,\d+)? \+(\d+)/);
        cur = { oldStart: m ? Number(m[1]) : 1, newStart: m ? Number(m[2]) : 1, lines: [] };
        hunks.push(cur);
        continue;
      }
      if (!cur) { if (hasHunk) continue; cur = { oldStart: 1, newStart: 1, lines: [] }; hunks.push(cur); }   // 第一個 @@ 之前是檔頭
      if (l.startsWith('\\')) continue;     // 「\\ No newline at end of file」
      cur.lines.push(l[0] === '+' || l[0] === '-' ? { t: l[0], s: l.slice(1) } : { t: ' ', s: l[0] === ' ' ? l.slice(1) : l });
    }
    return hunks.filter((h) => h.lines.length);
  }
  const DIFF_MAX = 800;      // ApprovalContent.fullViewLines 要一樣：原生端照同一個上限判斷「有沒有看完」
  // 排到下一個工作。不用 setTimeout：視窗被蓋住時系統會把它壓成一秒一次
  const nextTask = (() => {
    const ch = new MessageChannel(), waiting = [];
    ch.port1.onmessage = () => waiting.shift()();
    return (fn) => { waiting.push(fn); ch.port2.postMessage(0); };
  })();
  // 很長的內容分批畫：每批約 10 毫秒就讓出來，畫面不會卡住。step() 做一小步，回傳 true＝做完。
  // step 拋錯就停下來、叫 failed 而不是 done：沒畫完的不能當成畫完。
  // box 中途離開畫面（卡片已回答、切換聊天室）就停，兩個都不叫：不能再改狀態或念出來
  function inBatches(box, step, done, failed) {
    let first = true;      // 有的先畫第一批才掛上畫面；之後每一批都要還在畫面上
    const tick = () => {
      if (!first && !box.isConnected) return;
      first = false;
      let end = null;
      try {
        const until = performance.now() + 10;
        do { if (step()) end = done || (() => {}); } while (!end && performance.now() < until);
      } catch (e) {
        console.error('inBatches', e);
        end = failed || (() => {});
      }
      if (end) end(); else nextTask(tick);
    };
    tick();
  }
  // onMore：給了就在底下放「顯示全部」（核准卡用），按下去、而且全部畫完之後呼叫
  function diffEl(hunks, lang, absoluteLines, max = DIFF_MAX, onMore = null) {
    const box = el('div', 'diff');
    const hl = hlLang(lang);
    const count = hunks.reduce((n, h) => n + h.lines.length, 0);
    let hi = -1, li = 0, o = 0, n = 0, drawn = 0;
    // 畫下一列；沒有了回傳 null（再叫也一樣）
    const next = () => {
      if (hi >= hunks.length) return null;
      if (hi < 0 || li >= hunks[hi].lines.length) {
        if (++hi >= hunks.length) return null;
        li = 0; o = hunks[hi].oldStart; n = hunks[hi].newStart;
        if (hi > 0) return el('div', 'diff-gap', '⋯');
        if (!hunks[hi].lines.length) return next();
      }
      const l = hunks[hi].lines[li++];
      drawn++;
      const row = el('div', 'dl ' + (l.t === '+' ? 'add' : l.t === '-' ? 'del' : 'ctx'));
      const on = el('span', 'ln', l.t === '+' ? '' : String(o));
      const nn = el('span', 'ln', l.t === '-' ? '' : String(n));
      const sg = el('span', 'sg', l.t === ' ' ? '' : l.t === '-' ? '−' : '+');
      const tx = el('span', 'tx');
      if (hl && l.s.length < 2000) { try { tx.innerHTML = hljs.highlight(l.s, { language: hl, ignoreIllegals: true }).value; } catch (_) { tx.textContent = l.s; } }
      else tx.textContent = l.s;
      if (!l.s) tx.textContent = ' ';
      row.append(on, nn, sg, tx);
      if (l.t !== '+') o++;
      if (l.t !== '-') n++;
      return row;
    };
    while (drawn < Math.min(count, max)) box.appendChild(next());
    if (!absoluteLines) box.classList.add('rel');
    if (count <= max) return box;
    const cut = box.appendChild(el('div', 'diff-gap', L('（差異太長，只顯示前 800 行）')));
    if (onMore) {
      const more = box.appendChild(el('button', 'more', L`顯示全部（共 ${count} 行）`));
      more.type = 'button';
      more.addEventListener('click', () => {
        cut.remove();
        more.disabled = true;
        more.textContent = L('顯示中…');
        inBatches(box, () => {
          // 每 200 列包成一塊再接上去：一列一列插進同一個方塊，每批都要把前面全部重新排版，越畫越慢
          const part = el('div', 'part');
          for (let row; part.childElementCount < 200 && (row = next());) part.appendChild(row);
          if (part.childElementCount) { box.insertBefore(part, more); return false; }
          more.remove();
          return true;
        }, onMore);
      });
    }
    return box;
  }
  // 這個檔要改什麼看得出來嗎？空字串＝空檔案；沒有這個欄位＝對方沒給。不認得的動作也當成看不到（跟 ApprovalContent.swift 同一套）
  const isObj = (x) => !!x && typeof x === 'object' && !Array.isArray(x);
  const filled = (x) => typeof x === 'string' && x !== '';
  function changeMissing(c) {
    if (!isObj(c) || !filled(c.path)) return true;
    if (c.kind === 'add') return typeof c.diff !== 'string';
    if (c.kind === 'update') return !filled(c.diff) && !filled(c.move_to);
    return c.kind !== 'delete';
  }
  // 一次改多個檔：每個檔一列「動作＋路徑」，點開看內容。draw(hunks, lang, onFull)、code(文字, lang, onFull) 由呼叫端決定怎麼畫。
  // onDone：核准卡用，全部畫完後呼叫；有截斷的檔會展開並標出來。onFail：有檔案畫不出來
  const CHANGE_KIND = { add: [L('新增'), 'add'], update: [L('修改'), 'mod'], delete: [L('刪除'), 'del'] };
  function changesEl(box, changes, draw, code, onDone = null, onFail = null) {
    const one = (c) => {
      c = isObj(c) ? c : {};
      const kind = c.move_to ? [L('移動'), 'mod'] : CHANGE_KIND[c.kind] || [L('不明動作'), 'del'];
      const det = box.appendChild(el('details', 'args chg'));
      const sum = det.appendChild(el('summary'));
      sum.append(el('span', 'chg-k ' + kind[1], kind[0]), pathEl(c.path || L('（沒有路徑）')));
      if (c.move_to) sum.append(' → ', pathEl(c.move_to));
      det.open = changes.length <= 3;
      const lang = langFromPath(c.move_to || c.path);
      let cut = null;
      const onFull = () => { if (cut) cut.remove(); };
      if (changeMissing(c)) det.appendChild(el('div', 'note', L('對方沒有提供修改內容')));
      else if (c.kind === 'add' || (c.kind === 'delete' && c.diff && !/^@@/m.test(c.diff))) det.appendChild(code(c.diff || L('（空的檔案）'), lang, onFull));
      else if (c.diff) det.appendChild(draw(hunksFromDiffText(c.diff), lang, onFull));
      else det.appendChild(el('div', 'note', c.kind === 'delete' ? L('整個檔案會被刪掉') : L('只改位置或名稱')));
      if (onDone && det.querySelector('.more')) {
        det.open = true;
        cut = sum.appendChild(el('span', 'chg-cut', L('未顯示完整')));
      }
    };
    let i = 0;
    inBatches(box, () => { if (i < changes.length) one(changes[i++]); return i >= changes.length; }, onDone, onFail);
  }

  // 選擇題的答案是把選的 label 用「、」（或 ", "）接起來的一串字：選項文字本身含「、」「, 」時不能直接 split，
  // 不然會被拆成碎片、當成自己打的「其他」。這裡從左到右，優先認得整個選項 label（長的先），認不得的才當自己打的字切開
  function splitChosen(chosen, labels) {
    const sorted = [...new Set(labels)].filter(Boolean).sort((a, b) => b.length - a.length);
    const seps = ['、', ', '];
    const out = [];
    let i = 0;
    while (i < chosen.length) {
      const hit = sorted.find((l) => chosen.startsWith(l, i) && (i + l.length === chosen.length || seps.some((sp) => chosen.startsWith(sp, i + l.length))));
      let end;
      if (hit) { out.push(hit); end = i + hit.length; }
      else {
        const nexts = seps.map((sp) => chosen.indexOf(sp, i)).filter((n) => n >= 0);
        end = nexts.length ? Math.min(...nexts) : chosen.length;
        out.push(chosen.slice(i, end));
      }
      const sp = seps.find((x) => chosen.startsWith(x, end));
      i = end + (sp ? sp.length : 0);
    }
    return out;
  }

  // ───────────────────────── 工具結果整理 ─────────────────────────
  function normResult(content) {
    // tool_result.content 可能是字串或 [{type:text|image}]
    const out = { text: '', images: [] };
    if (typeof content === 'string') out.text = content;
    else if (Array.isArray(content)) {
      for (const b of content) {
        if (!b) continue;
        if (b.type === 'text') out.text += (out.text ? '\n' : '') + b.text;
        else if (b.type === 'image' && b.source) {
          if (b.source.type === 'base64') out.images.push(`data:${b.source.media_type || 'image/png'};base64,${b.source.data}`);
          else if (b.source.url) out.images.push(b.source.url);
        }
      }
    }
    return out;
  }
  function stripLineNumbers(t) {
    // Read 的輸出每行開頭是「   12→」或「12\t」
    const ls = t.split('\n');
    const re = /^\s*\d+(?:→|\t)/;
    let hits = 0;
    for (const l of ls.slice(0, 20)) if (re.test(l)) hits++;
    if (hits < Math.min(3, ls.length)) return null;
    return ls.map((l) => l.replace(re, '')).join('\n');
  }

  // 整段是 JSON（物件或陣列）就排成多行；不是就回 null
  function jsonPretty(text) {
    const t = String(text || '').trim();
    if (!/^[\[{]/.test(t) || t.length > 200000) return null;
    try { return JSON.stringify(JSON.parse(t), null, 2); } catch (_) { return null; }
  }
  // 「顯示全部」：剩下的行分段接在後面（每段自己一塊，前面排好的不用重排）
  function showRest(target, lines, from, more, onMore) {
    let i = from;
    more.disabled = true;
    more.textContent = L('顯示中…');
    target.appendChild(document.createTextNode('\n'));
    inBatches(target, () => {
      const part = lines.slice(i, i + 200);
      i += part.length;
      target.appendChild(el('span', 'blk', part.join('\n') + (i < lines.length ? '\n' : '')));
      return i >= lines.length;
    }, () => { more.remove(); if (onMore) onMore(); });
  }
  function preEl(text, cls, maxLines = 400, onMore = null) {
    const wrap = el('div', 'out' + (cls ? ' ' + cls : ''));
    const pre = wrap.appendChild(el('pre'));
    const t = stripAnsi(text || '');
    const ls = t.split('\n');
    if (ls.length > maxLines) {
      pre.textContent = ls.slice(0, maxLines).join('\n');
      const more = wrap.appendChild(el('button', 'more', L`顯示全部（共 ${ls.length} 行）`));
      more.type = 'button';
      more.addEventListener('click', () => showRest(pre, ls, maxLines, more, onMore));
    } else pre.textContent = t;
    return wrap;
  }
  function codeEl(text, lang, maxLines = 400, onMore = null) {
    text = String(text);
    const wrap = el('div', 'out code-out');
    const pre = wrap.appendChild(el('pre'));
    const code = pre.appendChild(el('code'));
    const ls = String(text).split('\n');
    const show = ls.length > maxLines ? ls.slice(0, maxLines).join('\n') : String(text);
    highlightTo(code, show, lang);
    if (ls.length > maxLines) {
      const more = wrap.appendChild(el('button', 'more', L`顯示全部（共 ${ls.length} 行）`));
      more.type = 'button';
      more.addEventListener('click', () => {
        if (text.length > 50000) return showRest(code, ls, maxLines, more, onMore);      // 太長：後面的不上色，分段接上
        highlightTo(code, String(text), lang); more.remove(); if (onMore) onMore();
      });
    }
    return wrap;
  }
  function imagesEl(urls) {
    const box = el('div', 'imgs');
    for (const u of urls) {
      // 網路上的圖不自動載入（跟 Markdown 的遠端圖片同一套：網址可以夾帶資料送出去）：改成連結，點了才用瀏覽器開
      if (/^https?:/i.test(u)) {
        let host = ''; try { host = new URL(u).host; } catch (_) {}
        const a = box.appendChild(el('a', 'md-img-remote'));
        a.href = u; a.title = u;
        a.textContent = `🖼 ${L('網路圖片')}${L('（')}${host}${L('，點了才開）')}`;
        continue;
      }
      const img = box.appendChild(el('img'));
      img.src = u;
      img.loading = 'lazy';
      img.alt = L('圖片');
    }
    return box;
  }

  // ───────────────────────── 工具卡片 ─────────────────────────
  const TASK_TOOLS = new Set(['Task', 'Agent']);
  function toolKind(name) {
    if (TASK_TOOLS.has(name)) return 'task';
    if (name === 'AskUserQuestion') return 'ask';
    if (name === 'TodoWrite') return 'todo';
    if (name === 'ExitPlanMode') return 'plan';
    return 'tool';
  }

  // 一行寫出指令在做什麼：有說明文字就用說明，沒有才用指令，並去掉開頭的變數設定與 cd（右欄「正在跑」同一套：RunningActivityProgress.gist）
  function commandGist(card) {
    const d = String(card.field('description') || '').trim();
    if (d) return { verb: '', target: d };
    const cmd = String(card.field('command') || '');
    const word = /^(?:"(?:[^"\\]|\\.)*"|'[^']*'|\$\([^)]*\)|`[^`]*`|\\.|[^\s;&|"'`\\])+/;
    let s = cmd;
    for (;;) {
      s = s.replace(/^[\s;&]+/, '');
      if (s[0] === '#') { const n = s.indexOf('\n'); if (n < 0) { s = ''; break; } s = s.slice(n); continue; }
      const w = (s.match(word) || [''])[0];
      if (/^[A-Za-z_]\w*=/.test(w)) { s = s.slice(w.length); continue; }
      if (!/^(cd|export|set)$/.test(w)) break;
      // 跳過整句，到下一個 ;、&& 或換行（cd 失敗就離開的「|| exit」也算在內）
      let i = w.length;
      while (i < s.length && s[i] !== ';' && s[i] !== '\n' && !s.startsWith('&&', i)) i += (s.slice(i).match(word) || [s[i]])[0].length;
      s = s.slice(i);
    }
    return { verb: L('執行'), target: firstLine(s.trim() || cmd.trim()) };
  }
  class ToolCard {
    constructor(ctx, id, name, input) {
      this.ctx = ctx;
      this.id = id;
      this.name = name || L('工具');
      this.input = input || {};
      this.partial = '';
      this.result = null;     // {text, images}
      this.tur = null;        // tool_use_result
      this.isError = false;
      this.state = 'running';
      this.kind = toolKind(this.name);
      this.ctx = ctx;
      // 計畫（ExitPlanMode）要讓人看得到，不收進步驟組
      const parent = this.kind === 'plan' ? ctx.breakParent() : ctx.stepParent();
      this.el = parent.appendChild(el('div', 'tool k-' + this.kind));
      if (this.kind !== 'plan') ctx.addStep(this);
      this.head = this.el.appendChild(el('div', 'tool-h'));
      this.head.tabIndex = 0;
      this.head.setAttribute('role', 'button');
      this.icon = this.head.appendChild(el('span', 'ti'));
      this.sum = this.head.appendChild(el('span', 'tool-sum'));
      this.meta = this.head.appendChild(el('span', 'tool-meta'));
      this.chev = this.head.appendChild(el('span', 'chev'));
      this.body = null;
      this.open = false;
      this.head.addEventListener('click', (e) => { if (e.target.closest('.path')) return; this.toggle(); });
      this.head.addEventListener('keydown', (e) => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); this.toggle(); } });
      if (this.kind === 'task') {
        this.body = this.el.appendChild(el('div', 'tool-b'));
        this.body.hidden = true;
        this.promptEl = this.body.appendChild(el('div', 'task-prompt'));
        this.subEl = this.body.appendChild(el('div', 'sub'));
        this.finalEl = this.body.appendChild(el('div', 'task-final md'));
        this.sub = new Ctx(this.subEl, false);
        this.sub.owner = this;
        this.steps = 0;
        this.sub.onStep = (card) => this.countStep(card);
      }
      if (this.kind === 'todo' || this.kind === 'plan') this.open = true;
      try { this.start(); } catch (e) {
        if (S.historyMode) { this.discard(); throw e; }
        this.markBroken(e);
        this.open = this.kind === 'todo' || this.kind === 'plan';      // 可能展開到一半
        this.start();
      }
    }
    start() {
      const ctx = this.ctx;
      this.setState('running');
      this.refreshHead();
      // 還沒跑完的展開（內容邊來邊顯示），跑完自動收起；舊對話載入時不展開
      if (!S.historyMode && !this.open && !ctx.quiet) {
        this.autoOpened = true;
        this.open = true;
        this.el.classList.add('auto');      // 自動展開的內容有高度上限（chat.css），使用者自己點開的沒有
        if (this.kind === 'task') { this.body.hidden = false; this.el.classList.add('open'); } else this.buildBody(false);
      }
    }
    // 即時的：內容壞了也要看得到正在做什麼，後面的結果、核准才接得上。留最基本的一列（工具名），展開是原始參數
    markBroken(e) {
      console.error('工具卡的內容畫不出來', this.name, e);
      this.broken = true;
    }
    // 內容壞了畫不出來：半張卡不留在畫面和步驟組裡，不然會一直轉、整組收不起來
    discard() {
      this.el.remove();
      const g = this.group;
      if (!g) return;
      g.tools = g.tools.filter((t) => t !== this);
      if (g.list.childElementCount) { g.refresh(); return; }
      g.el.remove();
      S.deferred.delete(g);
      S.openGroups.delete(g);
      if (this.ctx.group === g) this.ctx.group = null;
    }
    get hasBody() { return true; }
    // 較早的步驟只算數量，不能變成「正在做的那一步」
    countStep(c) {
      this.steps++;
      if (this.sub.older) this.sub.older.last = c; else this.lastStep = c;
      this.refreshHead();
    }
    setPartialJson(chunk) {
      this.partial += chunk;
      if (!this._pq) { this._pq = true; raf(() => { this._pq = false; this.refreshHead(); if (this.open && !this.inputDone && this.kind !== 'task') { this.buildBody(true); this.followInner(); } }); }
    }
    partialField(k) {
      const m = this.partial.slice(0, 4000).match(new RegExp('"' + k + '"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)'));
      if (!m) return undefined;
      try { return JSON.parse('"' + m[1].replace(/\\$/, '') + '"'); } catch (_) { return m[1]; }
    }
    setInput(input) {
      const { partial, inputDone, broken, _hunks, _hunksFrom, _absLines } = this;
      const was = { input: this.input, partial, inputDone, broken, _hunks, _hunksFrom, _absLines };
      const draw = () => { this.refreshHead(); if (this.open) this.buildBody(true); };
      Object.assign(this, { input: input || {}, partial: '', inputDone: true, broken: false, _hunks: null });      // 差異要照新內容重算
      try { draw(); } catch (e) {
        if (S.historyMode || inputDone) {      // 新內容壞了：換回原本的，不然之後每次重畫這張都會出錯
          Object.assign(this, was);
          draw();
          throw e;
        }
        this.markBroken(e);      // 即時的、還沒有過完整內容：沒有能換回去的
        draw();
      }
      if (this.open && this.autoOpened && !this.result) this.followInner();
    }
    setResult(content, tur, isError) {
      this.result = normResult(content);
      this.tur = tur;
      // Bash 指令有跑完、只是結束碼不是 0（結果開頭「Exit code N」）：跟 CLI 一樣當一般結果顯示，不畫紅 ✕；
      // 結束碼只在展開後用灰字標出。被拒絕、中斷、逾時這類照舊算錯誤
      const ec = isError && this.name === 'Bash' && !this.denied ? this.result.text.match(/^(?:Error: )?Exit code (\d+)\n?/) : null;
      this.exitCode = ec ? Number(ec[1]) : null;
      if (ec) {
        this.result = { ...this.result, text: this.result.text.slice(ec[0].length) };
        if (typeof tur === 'string') this.tur = null;
        isError = false;
      }
      this.isError = !!isError;
      if (this.kind === 'task') {
        this.refreshTask();
        const t = this.tur && typeof this.tur === 'object' ? this.tur : {};
        learnAgent(t.agentId || (this.result.text.match(/\bagentId:\s*([\w-]+)/) || [])[1], this.input.description, this.id);
      }
      this.autoClose();
      this.setState(this.isError ? (this.denied ? 'denied' : 'error') : 'done');
      this.refreshHead();
      if (this.open || this.kind === 'todo' || this.kind === 'plan') this.buildBody(true);
      else if (this.body && this.kind !== 'task') { this.body.remove(); this.body = null; }
    }
    // 自動展開、還在長的時候：框裡的內容捲到最新一行，整頁也貼底（使用者往上捲了就不動）
    followInner() {
      if (!S.following || S.jumping || !this.body) return;
      for (const p of this.body.querySelectorAll('.cmd, .out pre, .diff')) p.scrollTop = p.scrollHeight;
      stick();
    }
    // 自動展開的跑完了：收起來（使用者自己點過的不動）
    autoClose() {
      if (!this.autoOpened || this.userToggled || !this.open) return;
      this.open = false;
      this.el.classList.remove('auto');
      if (this.body) this.body.hidden = true;
      this.el.classList.remove('open');
    }
    setState(s) {
      this.state = s;
      if (s === 'stopped') this.autoClose();
      this.el.classList.remove('running', 'done', 'error', 'waiting', 'denied', 'stopped');
      this.el.classList.add(s);
      if (this.group) this.group.changed();
      if (this.agents) this.agents.refresh();
    }
    // 標題列
    field(k) { const v = this.input[k]; return v !== undefined ? v : this.partialField(k); }
    refreshHead() {
      const { verb, target, meta } = this.summary();
      this.sum.innerHTML = '';
      this.sum.appendChild(el('span', 'verb', verb));
      if (target) {
        if (target.nodeType) this.sum.appendChild(target); else this.sum.appendChild(el('span', 'tgt', target));
      }
      let m = meta || '';
      if (this.needs) m = this.needs;
      else if (this.state === 'waiting') m = L('等你允許');
      else if (this.state === 'denied') m = L('已拒絕');
      else if (this.state === 'stopped') m = L('已停止');
      this.meta.innerHTML = '';
      if (m && typeof m === 'object') this.meta.appendChild(m); else this.meta.textContent = m;
    }
    summary() {
      const n = this.name, f = (k) => this.field(k);
      if (this.broken) return { verb: n, target: L('內容無法顯示') };
      const codeT = (s) => { const c = el('code', 'tgt', clip(firstLine(s), 120)); c.title = s; return c; };
      const p = (k) => { const v = f(k); return v ? pathEl(v) : null; };
      switch (n) {
        case 'Bash': {
          const cmd = f('command');
          return { verb: L('執行'), target: cmd ? codeT(cmd) : L('指令…'), meta: this.tur && this.tur.interrupted ? L('已中斷') : '' };
        }
        case 'BashOutput': return { verb: L('查看背景指令輸出'), target: '' };
        case 'KillShell': case 'KillBash': return { verb: L('停止背景指令'), target: '' };
        case 'Read': {
          const off = this.input.offset, lim = this.input.limit;
          let meta = '';
          if (lim) meta = L`第 ${off || 1}–${(off || 1) + lim - 1} 行`;
          else if (off) meta = L`第 ${off} 行起`;
          if (this.tur && this.tur.type === 'image') meta = L('圖片');
          return { verb: L('讀取'), target: p('file_path') || L('檔案…'), meta };
        }
        case 'Write': {
          const c = f('content');
          const isNew = this.tur ? this.tur.type === 'create' : null;
          const ln = this.inputDone ? lines(c) : (this.partial.match(/\\n/g) || []).length;
          return { verb: isNew === false ? L('覆寫') : isNew ? L('建立') : L('寫入'), target: p('file_path') || L('檔案…'), meta: ln ? L`${ln} 行${this.inputDone ? '' : '…'}` : '' };
        }
        case 'Edit': case 'MultiEdit': {
          let meta = '';
          if (this.inputDone || this.tur) {
            const { add, del } = countHunks(this.hunks());
            meta = this.diffMeta(add, del);
          }
          return { verb: L('編輯'), target: p('file_path') || L('檔案…'), meta };
        }
        case 'NotebookEdit': return { verb: L('編輯筆記本'), target: p('notebook_path') };
        case 'ApplyPatch': {
          const cs = this.input.changes || [];
          return { verb: L('修改檔案'), target: cs.length === 1 ? pathEl(cs[0].path || '') : '', meta: cs.length > 1 ? L`${cs.length} 個檔案` : '' };
        }
        case 'Glob': return { verb: L('找檔案'), target: f('pattern') ? codeT(f('pattern')) : '', meta: this.countMeta(L('個檔案')) };
        case 'Grep': return { verb: L('搜尋'), target: f('pattern') ? codeT(f('pattern')) : '', meta: f('path') ? L('於 ') + shortPath(f('path')) : this.countMeta(L('筆')) };
        case 'LS': return { verb: L('列出'), target: p('path') };
        case 'WebFetch': { const u = f('url') || ''; return { verb: L('讀取網頁'), target: el('span', 'tgt', clip(u.replace(/^https?:\/\//, ''), 80)) }; }
        case 'WebSearch': return { verb: L('搜尋網路'), target: f('query') ? L`「${clip(f('query'), 80)}」` : '' };
        case 'TodoWrite': {
          const t = Array.isArray(this.input.todos) ? this.input.todos : [];      // 模型偶爾把清單給成字串
          const done = t.filter((x) => x && x.status === 'completed').length;
          return { verb: L('待辦清單'), target: '', meta: t.length ? L`完成 ${done}/${t.length}` : '' };
        }
        case 'Task': case 'Agent': return this.taskSummary();
        case 'AskUserQuestion': return { verb: L('提問'), target: '' };
        case 'ExitPlanMode': return { verb: L('計畫'), target: '', meta: '' };
        case 'EnterPlanMode': return { verb: L('進入規劃模式'), target: '' };
        case 'Skill': return { verb: L('使用技能'), target: f('skill') ? codeT(f('skill')) : '' };
        case 'ToolSearch': return { verb: L('載入工具'), target: f('query') ? codeT(f('query')) : '' };
        case 'SendMessage': return { verb: L('傳訊息給'), target: agentLabel(f('to') || f('recipient')) };
        case 'TaskStop': return { verb: L('停止子代理'), target: '' };
        default: {
          const mm = n.match(/^mcp__(.+?)__(.+)$/);
          const firstStr = Object.values(this.input).find((v) => typeof v === 'string' && v.length < 200);
          if (mm) return { verb: mm[2].replace(/_/g, ' '), target: firstStr ? el('span', 'tgt muted', clip(firstStr, 80)) : '', meta: mm[1].replace(/^claude_ai_/, '').replace(/_/g, ' ') };
          return { verb: n, target: firstStr ? el('span', 'tgt muted', clip(firstLine(firstStr), 80)) : '' };
        }
      }
    }
    diffMeta(add, del) {
      const m = el('span', 'dm');
      m.append(el('span', 'dm-add', '+' + add), el('span', 'dm-del', '−' + del));
      return m;
    }
    countMeta(unit) {
      if (!this.result || this.isError) return '';
      if (this.tur && typeof this.tur.numFiles === 'number') return `${this.tur.numFiles} ${unit}`;     // unit 由呼叫端用 L('…') 包好
      return '';
    }
    taskSummary() {
      const d = this.field('description') || '';
      const type = this.field('subagent_type');
      let meta = '';
      if (this.state === 'running' && this.lastStep) {
        const s = this.lastStep.name === 'Bash' && this.lastStep.input && !this.lastStep.broken ? commandGist(this.lastStep) : this.lastStep.summary();
        const t = s.target && s.target.nodeType ? s.target.textContent : (s.target || '');
        meta = clip(`${s.verb} ${t}`.trim(), 60);
      } else if (this.tur && this.tur.totalToolUseCount != null) {
        meta = L`${this.tur.totalToolUseCount} 個步驟 · ${(this.tur.totalDurationMs / 1000).toFixed(1)} 秒`;
      } else if (this.steps) meta = L`${this.steps} 個步驟`;
      return { verb: type && type !== 'general-purpose' ? L`子代理（${type}）` : L('子代理'), target: d ? el('span', 'tgt', d) : '', meta };
    }
    hunks() {
      if (this._hunks && this._hunksFrom === this.tur) return this._hunks;
      let h;
      if (this.tur && Array.isArray(this.tur.structuredPatch) && this.tur.structuredPatch.length) h = hunksFromPatch(this.tur.structuredPatch);
      else if (this.name === 'MultiEdit' && Array.isArray(this.input.edits)) h = this.input.edits.flatMap((e) => hunksFromStrings(e.old_string, e.new_string));
      else h = hunksFromStrings(this.input.old_string, this.input.new_string);
      this._hunks = h; this._hunksFrom = this.tur;
      this._absLines = !!(this.tur && this.tur.structuredPatch && this.tur.structuredPatch.length);
      return h;
    }
    toggle() {
      this.userToggled = true;
      this.el.classList.remove('auto');
      if (this.kind === 'task') {
        this.open = !this.open;
        this.body.hidden = !this.open;
        this.el.classList.toggle('open', this.open);
        if (this.agents) this.agents.refresh();
        return;
      }
      this.open = !this.open;
      if (this.open) this.buildBody(false);
      else if (this.body) this.body.hidden = true;
      this.el.classList.toggle('open', this.open);
    }
    buildBody(force) {
      if (this.kind === 'task') return;
      if (this.body && !force) { this.body.hidden = false; return; }
      const b = el('div', 'tool-b');
      this.fillBody(b);
      if (this.body) this.body.replaceWith(b); else this.el.appendChild(b);
      this.body = b;
      b.hidden = !this.open;
      this.el.classList.toggle('open', this.open);
    }
    fillBody(b) {
      const r = this.result;
      // 參數還在串流：先用已經收到的部分畫（指令、檔名、內容）
      const inp = this.inputDone ? this.input : Object.fromEntries(['command', 'file_path', 'content', 'description', 'pattern', 'path'].map((k) => [k, this.field(k)]).filter(([, v]) => v !== undefined));
      const errBox = () => { if (r && this.isError) b.appendChild(preEl(r.text, 'err')); };
      switch (this.broken ? '' : this.name) {      // 畫不出來的走最後的一般畫法：原始參數＋結果
        case 'Bash': {
          const cmd = el('div', 'cmd');
          cmd.appendChild(el('span', 'prompt', '$'));
          const ct = cmd.appendChild(el('span', 'cmd-t'));
          highlightTo(ct, inp.command || '', 'bash');
          b.appendChild(cmd);
          if (inp.description) b.appendChild(el('div', 'note', inp.description));
          if (r) {
            if (this.isError) errBox();
            else {
              const out = this.tur && typeof this.tur === 'object' ? (this.tur.stdout || '') : r.text;
              const er = this.tur && typeof this.tur === 'object' ? (this.tur.stderr || '') : '';
              if (out) b.appendChild(preEl(out));
              if (er) b.appendChild(preEl(er, 'stderr'));
              if (!out && !er) b.appendChild(el('div', 'note', L('（沒有輸出）')));
              if (r.images.length) b.appendChild(imagesEl(r.images));
              if (this.exitCode !== null && this.exitCode !== undefined) b.appendChild(el('div', 'note', L`結束碼 ${this.exitCode}`));
            }
          }
          return;
        }
        case 'Read': {
          if (!r) return;
          if (this.isError) return errBox();
          if (r.images.length) { b.appendChild(imagesEl(r.images)); return; }
          if (this.tur && this.tur.type === 'image' && this.tur.file && this.tur.file.base64) {
            b.appendChild(imagesEl([`data:${this.tur.file.type || 'image/png'};base64,${this.tur.file.base64}`])); return;
          }
          const content = this.tur && this.tur.file && typeof this.tur.file.content === 'string' ? this.tur.file.content : (stripLineNumbers(r.text) ?? r.text);
          b.appendChild(codeEl(content, langFromPath(inp.file_path)));
          return;
        }
        case 'Write': {
          if (r && this.isError) errBox();
          if (this.tur && this.tur.type === 'update' && this.tur.structuredPatch && this.tur.structuredPatch.length) {
            b.appendChild(diffEl(hunksFromPatch(this.tur.structuredPatch), langFromPath(inp.file_path), true));
          } else if (inp.content != null) b.appendChild(codeEl(inp.content, langFromPath(inp.file_path), 300));
          return;
        }
        case 'Edit': case 'MultiEdit': {
          if (r && this.isError) errBox();
          const h = this.hunks();
          b.appendChild(diffEl(h, langFromPath(inp.file_path), this._absLines));
          return;
        }
        case 'ApplyPatch': {
          if (r && this.isError) errBox();
          if (Array.isArray(inp.changes)) changesEl(b, inp.changes, (h, lang) => diffEl(h, lang, false), (text, lang) => codeEl(text, lang));
          else b.appendChild(codeEl(JSON.stringify(inp, null, 2), 'json', 200));      // 以前的紀錄只有檔名
          return;
        }
        case 'TodoWrite': {
          const ul = b.appendChild(el('ul', 'todos'));
          for (const t of Array.isArray(inp.todos) ? inp.todos.filter((x) => x) : []) {
            const li = ul.appendChild(el('li', 'todo ' + (t.status || 'pending')));
            li.appendChild(el('span', 'tb'));
            li.appendChild(el('span', 'tt', t.status === 'in_progress' && t.activeForm ? t.activeForm : t.content));
          }
          return;
        }
        case 'ExitPlanMode': {
          const d = b.appendChild(el('div', 'md plan'));
          setMarkdown(d, inp.plan || '');
          if (r && this.isError) errBox();
          return;
        }
        default: {
          const keys = Object.keys(inp);
          if (keys.length) {
            const det = b.appendChild(el('details', 'args'));
            det.appendChild(el('summary', '', L('參數')));
            det.appendChild(codeEl(JSON.stringify(inp, null, 2), 'json', 200));
            if (keys.length <= 3 && JSON.stringify(inp).length < 300) det.open = true;
          }
          if (r) {
            if (this.isError) errBox();
            else {
              const js = jsonPretty(r.text);
              if (js) b.appendChild(codeEl(js, 'json'));
              else if (r.text) b.appendChild(preEl(r.text));
              if (r.images.length) b.appendChild(imagesEl(r.images));
              if (!r.text && !r.images.length) b.appendChild(el('div', 'note', L('（沒有輸出）')));
            }
          }
        }
      }
    }
    // Task 卡片內容
    refreshTask() {
      const prompt = this.input.prompt;
      if (prompt && !this.promptEl.childNodes.length) {
        this.promptEl.appendChild(el('div', 'task-pl', L('交代的工作')));
        const t = this.promptEl.appendChild(el('div', 'task-pt'));
        t.textContent = prompt;
        t.addEventListener('click', () => t.classList.toggle('full'));
      }
      if (this.result) {
        let txt = '';
        if (this.tur && Array.isArray(this.tur.content)) txt = this.tur.content.filter((x) => x.type === 'text').map((x) => x.text).join('\n\n');
        if (!txt) txt = this.result.text.replace(/^\[Subagent hand-back\][\s\S]*?\n\n/, '');
        if (this.isError) { this.finalEl.innerHTML = ''; this.finalEl.appendChild(preEl(txt, 'err')); }
        else if (txt) { this.finalEl.classList.add('has'); setMarkdown(this.finalEl, txt); }
      }
    }
  }

  // ───────────────────────── 選擇題（AskUserQuestion） ─────────────────────────
  class AskCard {
    constructor(ctx, toolId, input) {
      this.toolId = toolId;
      this.input = input || {};
      this.ctx = ctx;
      this.reqId = null;
      this.pending = false;
      this.answers = null;
      this.el = ctx.breakParent().appendChild(el('div', 'ask'));   // 選擇題不收進步驟組
      try { this.render(); } catch (e) { this.el.remove(); throw e; }
    }
    setInput(input) {
      if (this.pending) return;      // 使用者正在回答：題目不能換掉
      const was = this.input;
      this.input = input || {};
      try { this.draw(); this.broken = false; } catch (e) {
        if (!S.historyMode && askMissing(was)) { this.render(); return; }      // 還沒有過能用的題目：留最基本的一列
        this.input = was;
        this.render();
        throw e;
      }
    }
    // 回傳畫不畫得出來：畫不出來就不能停在沒有按鈕的卡，改由一般的核准卡問
    activate(reqId, input) {
      if (input) this.input = input;
      this.pending = true;
      this.render();
      if (this.broken) { this.pending = false; return false; }
      this.reqId = reqId;
      S.perms.set(reqId, this);
      announce([...this.el.querySelectorAll('.ask-t, .q-q')].map((e) => e.getAttribute('aria-label') || e.textContent).join(' '));      // 有數學式的念原文
      updateJump();
      refreshAgentGroups();
      return true;
    }
    render() {
      this.broken = false;
      try { this.draw(); } catch (e) {
        if (S.historyMode) throw e;
        console.error('選擇題畫不出來', e);
        this.broken = true;
        this.el.innerHTML = '';
        this.el.classList.remove('pending');
        this.el.append(el('div', 'ask-t', L`${S.agent} 的問題`), el('div', 'note', this.resolvedNote || L('內容無法顯示')));
      }
    }
    draw() {
      const qs = askMissing(this.input) ? [] : this.input.questions;      // 格式不對的不畫，不能讓整頁停在錯誤
      this.el.innerHTML = '';
      this.el.classList.toggle('pending', this.pending);
      this.el.classList.toggle('answered', !!this.answers);
      const head = this.el.appendChild(el('div', 'ask-t', this.answers ? L`${S.agent} 問了你` : this.pending ? L`${S.agent} 想問你` : L`${S.agent} 的問題`));
      if (!qs.length) { head.textContent = L('Claude 正在準備問題…'); return; }
      this.qs = qs.map(() => ({ sel: new Set(), other: '' }));
      qs.forEach((q, qi) => {
        const box = this.el.appendChild(el('div', 'q'));
        const qh = box.appendChild(el('div', 'q-h'));
        if (q.header) qh.appendChild(el('span', 'chip', q.header));
        setMathText(qh.appendChild(el('span', 'q-q')), q.question || '');
        if (q.multiSelect) qh.appendChild(el('span', 'q-hint', L('可複選')));
        const opts = box.appendChild(el('div', 'opts'));
        opts.setAttribute('role', q.multiSelect ? 'group' : 'radiogroup');
        const chosen = this.answers ? String(this.answers[q.question] ?? '') : null;
        const chosenSet = chosen != null ? new Set(splitChosen(chosen, (q.options || []).map((x) => x.label))) : null;
        const all = [...(q.options || []), { label: L('其他…'), other: true }];
        all.forEach((o, oi) => {
          const btn = opts.appendChild(el('button', 'opt' + (o.other ? ' other' : '')));
          btn.type = 'button';
          btn.setAttribute('role', q.multiSelect ? 'checkbox' : 'radio');
          btn.appendChild(el('span', 'mark' + (q.multiSelect ? ' sq' : '')));
          const tx = btn.appendChild(el('span', 'opt-tx'));
          setMathText(tx.appendChild(el('span', 'opt-l')), o.label);
          if (o.description) setMathText(tx.appendChild(el('span', 'opt-d')), o.description);
          if (chosenSet) {
            const on = o.other ? false : chosenSet.has(o.label);
            btn.classList.toggle('on', on);
            btn.disabled = true;
            if (o.other) {
              const known = new Set((q.options || []).map((x) => x.label));
              const extra = [...chosenSet].filter((x) => x && !known.has(x));
              if (extra.length) { btn.classList.add('on'); tx.querySelector('.opt-l').textContent = L('其他：') + extra.join('、'); } else btn.remove();
            }
            return;
          }
          if (!this.pending) { btn.disabled = true; if (o.other) btn.remove(); return; }
          btn.addEventListener('click', () => this.pick(qi, oi, !!o.other, btn));
        });
        if (this.pending) {
          const inp = box.appendChild(el('input', 'other-in'));
          inp.type = 'text';
          inp.placeholder = L('輸入你的答案（⌘ Enter 送出）');
          inp.hidden = true;
          inp.addEventListener('input', () => { this.qs[qi].other = inp.value; this.validate(); });
          // 只有 ⌘ Enter 送出：中文選字按的 Enter 在 WebKit 常常沒標 isComposing，單按 Enter 會誤送
          inp.addEventListener('keydown', (e) => {
            if (e.key !== 'Enter' || !e.metaKey || e.isComposing) return;
            e.preventDefault();
            if (!this.sendBtn.disabled) this.submit();
          });
        }
      });
      if (this.pending) {
        const f = this.el.appendChild(el('div', 'btns'));
        this.sendBtn = f.appendChild(el('button', 'primary', L('送出答案')));
        this.sendBtn.type = 'button';
        this.sendBtn.disabled = true;
        this.sendBtn.addEventListener('click', () => this.submit());
        const skip = f.appendChild(el('button', 'ghost', L('略過')));
        skip.type = 'button';
        skip.addEventListener('click', () => this.skip());
      } else if (this.resolvedNote) this.el.appendChild(el('div', 'note', this.resolvedNote));
    }
    pick(qi, oi, isOther, btn) {
      const q = this.input.questions[qi];
      const st = this.qs[qi];
      const box = btn.closest('.q');
      const btns = [...box.querySelectorAll('.opt')];
      const inp = box.querySelector('.other-in');
      if (q.multiSelect) {
        if (st.sel.has(oi)) st.sel.delete(oi); else st.sel.add(oi);
      } else st.sel = new Set([oi]);
      btns.forEach((b, i) => { b.classList.toggle('on', st.sel.has(i)); b.setAttribute('aria-checked', st.sel.has(i)); });
      const otherIdx = btns.length - 1;
      inp.hidden = !st.sel.has(otherIdx);
      if (!inp.hidden && isOther) inp.focus();
      this.validate();
    }
    collect() {
      const qs = this.input.questions || [];
      const answers = {};
      for (let i = 0; i < qs.length; i++) {
        const q = qs[i], st = this.qs[i];
        const n = (q.options || []).length;
        const picked = [...st.sel].sort((a, b) => a - b).map((k) => (k === n ? st.other.trim() : q.options[k].label)).filter(Boolean);
        if (!picked.length) return null;
        answers[q.question] = picked.join('、');
      }
      return answers;
    }
    validate() { if (this.sendBtn) this.sendBtn.disabled = !this.collect(); }
    submit() {
      const answers = this.collect();
      if (!answers || !this.pending) return;
      post({ type: 'answer', request_id: this.reqId, updatedInput: { ...this.input, answers } });
      this.pending = false;
      this.answers = answers;
      this.render();
      updateJump();
      refreshAgentGroups();
    }
    skip() {
      if (!this.pending) return;
      post({ type: 'permission', request_id: this.reqId, behavior: 'deny', message: '使用者略過了這個問題，請不要再問，照你的判斷繼續。' });
      this.pending = false;
      this.resolvedNote = L('已略過');
      this.render();
      updateJump();
      refreshAgentGroups();
    }
    resolved(note) {
      if (!this.pending) return;
      this.pending = false;
      this.resolvedNote = note || L('已處理');
      this.render();
      updateJump();
      refreshAgentGroups();
    }
    setResult(content, tur, isError) {
      if (tur && tur.answers) this.answers = tur.answers;
      else if (!isError) {
        const t = normResult(content).text;
        const ans = {};
        for (const m of t.matchAll(/"([^"]+)"="([^"]*)"/g)) ans[m[1]] = m[2];
        if (Object.keys(ans).length) this.answers = ans;
      }
      if (isError && !this.answers) this.resolvedNote = this.resolvedNote || L('沒有回答');
      this.pending = false;
      if (this.reqId) S.perms.delete(this.reqId);
      this.render();
      updateJump();
      refreshAgentGroups();
    }
  }

  // ───────────────────────── 權限卡片 ─────────────────────────
  const PERM_TITLE = {
    Bash: L('執行指令'), Write: L('寫入檔案'), Edit: L('編輯檔案'), MultiEdit: L('編輯檔案'), NotebookEdit: L('編輯筆記本'), Read: L('讀取檔案'),
    WebFetch: L('讀取網頁'), WebSearch: L('搜尋網路'), Glob: L('找檔案'), Grep: L('搜尋檔案內容'), Task: L('開子代理'), Agent: L('開子代理'), ExitPlanMode: L('照這個計畫開始做'),
    ApplyPatch: L('修改檔案'), Delete: L('刪除檔案'),
  };
  function suggestionText(sugs) {
    const parts = [];
    let persistent = false;
    for (const s of sugs || []) {
      if (s.destination && s.destination !== 'session') persistent = true;
      if (s.type === 'setMode') {
        parts.push({ acceptEdits: L('自動接受檔案編輯'), bypassPermissions: L('略過所有權限詢問'), plan: L('規劃模式'), default: L('一般模式') }[s.mode] || s.mode);
      } else if (s.type === 'addRules' || s.type === 'replaceRules') {
        for (const r of s.rules || []) parts.push(r.ruleContent ? `${r.toolName}(${r.ruleContent})` : r.toolName);
      } else if (s.type === 'addDirectories') parts.push(L('存取 ') + (s.directories || []).map(shortPath).join('、'));
    }
    return { text: parts.join('、'), persistent };
  }
  // 少了非看不可的東西就不能允許（只能拒絕）。原生端 ApprovalContent.check 用同一套條件，改一邊要改另一邊
  const askMissing = (input) => permMissing({ tool_name: 'AskUserQuestion', input });
  function permMissing(r) {
    if (!filled(r.tool_name) || !isObj(r.input) || r.codenv_no_allow === true) return true;
    const inp = r.input;
    const pair = (e) => isObj(e) && typeof e.old_string === 'string' && typeof e.new_string === 'string' && e.old_string !== e.new_string;
    switch (r.tool_name) {
      case 'Bash': return !filled(inp.command);
      case 'Read': case 'Delete': return !filled(inp.file_path);
      case 'WebFetch': return !filled(inp.url);
      case 'Write': return !filled(inp.file_path) || typeof inp.content !== 'string';
      case 'Edit': return !filled(inp.file_path) || !pair(inp);
      case 'MultiEdit': return !filled(inp.file_path) || !Array.isArray(inp.edits) || !inp.edits.length || !inp.edits.every(pair);
      case 'NotebookEdit': return !filled(inp.notebook_path) || (inp.edit_mode !== 'delete' && typeof inp.new_source !== 'string');
      case 'ApplyPatch': return !Array.isArray(inp.changes) || !inp.changes.length || inp.changes.some(changeMissing);
      case 'AskUserQuestion': return !Array.isArray(inp.questions) || !inp.questions.length ||
        !inp.questions.every((q) => isObj(q) && (q.options == null || (Array.isArray(q.options) && q.options.every(isObj))));
      default: return false;
    }
  }
  class PermCard {
    constructor(reqId, req) {
      this.reqId = reqId;
      this.req = req;
      this.pending = true;
      this.tool = S.tools.get(req.tool_use_id);
      this.ctx = this.tool && this.tool.ctx;      // 這是哪個子代理要的（tool 可能下一行就拿掉）
      if (this.tool instanceof AskCard) this.tool = null;      // 題目壞掉的選擇題也用這張卡
      const turn = S.ctxMain.getTurn();
      this.el = el('div', 'perm pending');
      // 權限卡片不收進步驟組：工具在組裡的話放在組的後面（組不會因此被切斷）
      const host = this.tool && (this.tool.group ? this.tool.group.el : this.tool.el);
      if (host && host.parentElement === turn) host.after(this.el);
      else turn.appendChild(this.el);
      if (this.tool) { this.tool.setState('waiting'); this.tool.refreshHead(); }
      this.render();
    }
    render() {
      const r = this.req, inp = isObj(r.input) ? r.input : {};
      this.el.innerHTML = '';
      const t = this.el.appendChild(el('div', 'perm-t'));
      t.appendChild(el('span', 'perm-ic', '!'));
      const ask = r.tool_name === 'AskUserQuestion';      // 畫得出來的選擇題不會走到這裡
      t.appendChild(el('span', '', ask ? L`${S.agent} 想問你` : L`要允許 ${S.agent} ${PERM_TITLE[r.tool_name] || L('使用 ') + (r.display_name || r.tool_name || L('不明工具'))}嗎？`));
      announce(t.lastChild.textContent + ' ' + [ask ? L('題目無法顯示，只能拒絕') : '', inp.command, inp.file_path, inp.notebook_path, inp.url].filter(filled).join(' '));
      const d = this.el.appendChild(el('div', 'perm-d'));
      const lang = langFromPath(inp.file_path);
      // 沒把內容全部畫出來就不能按允許：hidden＝還有幾處沒展開完、drawing＝還有幾批沒畫完、blind＝對方根本沒給內容
      const blind = permMissing(r);
      let hidden = 0, drawing = 0, broken = false, gate = () => {};
      const full = (onFull) => () => { hidden--; if (onFull) onFull(); gate(); };
      const draw = (h, lg, onFull) => {
        if (h.reduce((n, x) => n + x.lines.length, 0) > DIFF_MAX) hidden++;
        return diffEl(h, lg, false, DIFF_MAX, full(onFull));
      };
      const code = (text, lg, onFull) => {
        if (text.split('\n').length > DIFF_MAX) hidden++;
        return codeEl(text, lg, DIFF_MAX, full(onFull));
      };
      const json = () => {
        const text = JSON.stringify(r.input === undefined ? null : r.input, null, 2);
        if (text.split('\n').length > DIFF_MAX) hidden++;
        return preEl(text, 'json', DIFF_MAX, full());
      };
      const changes = (list) => { drawing++; changesEl(d, list, draw, code, () => { drawing--; gate(); }, () => { broken = true; gate(); }); };
      const missing = () => d.appendChild(el('div', 'note', L('對方沒有提供修改內容')));
      const file = (text, lg) => { if (typeof text === 'string') d.appendChild(code(text || L('（空的檔案）'), lg)); else missing(); };
      switch (r.tool_name) {
        case 'Bash': {
          const c = d.appendChild(el('div', 'cmd'));
          c.append(el('span', 'prompt', '$'), el('span', 'cmd-t', filled(inp.command) ? inp.command : L('（沒有給內容）')));
          if (inp.description) d.appendChild(el('div', 'note', inp.description));
          if (inp.dangerouslyDisableSandbox) d.appendChild(el('div', 'note perm-warn', L('這個指令要求不經過沙盒執行')));
          break;
        }
        case 'ApplyPatch': {
          if (!Array.isArray(inp.changes)) { d.appendChild(json()); break; }
          const n = (k) => inp.changes.filter((c) => isObj(c) && c.kind === k).length;
          d.appendChild(el('div', '', L`共 ${inp.changes.length} 個檔案：新增 ${n('add')}、修改 ${n('update')}、刪除 ${n('delete')}`));
          changes(inp.changes);
          break;
        }
        case 'Delete':
          changes([{ path: inp.file_path, kind: 'delete' }]);
          break;
        case 'Edit': case 'MultiEdit': {
          d.appendChild(el('div', 'perm-path')).appendChild(pathEl(inp.file_path));
          if (blind) { missing(); break; }      // 少一邊、或前後一樣（畫出來是空的）
          const edits = r.tool_name === 'MultiEdit' ? inp.edits : [inp];
          d.appendChild(draw(edits.flatMap((e) => hunksFromStrings(e.old_string, e.new_string)), lang));
          break;
        }
        case 'Write': {
          d.appendChild(el('div', 'perm-path')).appendChild(pathEl(inp.file_path));
          file(inp.content, lang);
          break;
        }
        case 'Read':
          d.appendChild(el('div', 'perm-path')).appendChild(pathEl(inp.file_path));
          break;
        case 'NotebookEdit':
          d.appendChild(el('div', 'perm-path')).appendChild(pathEl(inp.notebook_path));
          if (inp.edit_mode === 'delete') d.appendChild(el('div', 'note', L('刪除這一格')));
          else file(inp.new_source, inp.cell_type === 'markdown' ? 'markdown' : 'python');
          break;
        case 'WebFetch':
          d.appendChild(el('div', 'perm-path', filled(inp.url) ? inp.url : L('（沒有給內容）')));
          break;
        case 'ExitPlanMode':
          setMarkdown(d.appendChild(el('div', 'md plan')), inp.plan || '');
          break;
        default:
          d.appendChild(json());
      }
      if (r.description && r.tool_name !== 'Bash' && r.description !== shortPath(inp.file_path) && !String(inp.file_path || '').endsWith(r.description))
        d.appendChild(el('div', 'note', r.description));
      if (r.codenv_note) d.appendChild(el('div', 'note perm-warn', r.codenv_note));
      if (r.blocked_path) d.appendChild(el('div', 'note', L('碰到的路徑：') + shortPath(r.blocked_path)));
      if (!this.pending) {
        this.el.classList.remove('pending');
        this.el.classList.add('done', this.decision || 'other');
        const s = el('div', 'perm-res', this.note || L('已處理'));
        this.el.appendChild(s);
        d.hidden = true;
        t.addEventListener('click', () => { d.hidden = !d.hidden; });
        return;
      }
      const btns = this.el.appendChild(el('div', 'btns'));
      const allow = btns.appendChild(el('button', 'primary', L('允許')));
      allow.type = 'button';
      allow.addEventListener('click', () => this.decide('allow'));
      let all = null, why = null, told = false;
      gate = () => {
        const off = blind || broken || hidden > 0 || drawing > 0;
        this.shown = !off;
        allow.disabled = off;
        if (all) all.disabled = off;
        if (why) why.remove();
        why = off ? this.el.insertBefore(el('div', 'note perm-warn perm-gate', ask ? L('題目無法顯示，只能拒絕') : blind ? L('對方沒有提供完整內容，不能允許，只能拒絕') : broken ? L('有內容顯示不出來，不能允許，只能拒絕') : drawing > 0 ? L('內容還在顯示中，全部顯示完才能允許') : L('內容還沒全部顯示，按「顯示全部」看完才能允許')), btns) : null;
        if (broken && !told) { told = true; announce(why.textContent); }
      };
      const sugs = r.permission_suggestions || [];
      if (sugs.length) {
        const st = suggestionText(sugs);
        all = btns.appendChild(el('button', '', st.persistent ? L('以後都允許') : L('這段對話都允許')));
        all.type = 'button';
        all.title = st.text;
        all.addEventListener('click', () => this.decide('always'));
        if (st.text) this.el.insertBefore(el('div', 'perm-sug', (st.persistent ? L('「以後都允許」會記住：') : L('「這段對話都允許」會開啟：')) + st.text), btns);
      }
      const deny = btns.appendChild(el('button', 'danger', L('拒絕')));
      deny.type = 'button';
      deny.addEventListener('click', () => this.decide('deny'));
      gate();
    }
    decide(kind) {
      if (!this.pending) return;
      const r = this.req;
      if (kind === 'deny') {
        post({ type: 'permission', request_id: this.reqId, behavior: 'deny', message: '使用者拒絕了這個操作。' });
        this.finish('deny', L('已拒絕'));
        if (this.tool) { this.tool.denied = true; this.tool.setState('denied'); this.tool.refreshHead(); }
      } else {
        const m = { type: 'permission', request_id: this.reqId, behavior: 'allow', updatedInput: r.input || {}, shown: this.shown === true };
        if (kind === 'always') m.updatedPermissions = r.permission_suggestions || [];
        post(m);
        this.finish('allow', kind === 'always' ? (suggestionText(r.permission_suggestions).persistent ? L('已允許，以後都允許') : L('已允許，這段對話都允許')) : L('已允許'));
        if (this.tool && this.tool.state === 'waiting') { this.tool.setState('running'); this.tool.refreshHead(); }
      }
    }
    finish(decision, note) {
      // 處理完就收掉卡片；結果（允許後的執行結果／已拒絕）留在工具卡片上
      this.pending = false;
      this.decision = decision;
      this.note = note;
      this.el.remove();
      S.perms.delete(this.reqId);
      updateJump();
      refreshAgentGroups();
    }
    resolved(note) {
      if (!this.pending) return;
      if (this.tool && this.tool.state === 'waiting') { this.tool.setState(this.tool.result ? (this.tool.isError ? 'error' : 'done') : 'running'); this.tool.refreshHead(); }
      this.finish('other', note || L('已處理'));
    }
  }

  // ───────────────────────── 其他畫面元素 ─────────────────────────
  let petW = 0, petH = 0;
  function applyPet() {
    const st = document.documentElement.style;
    // 使用者：不要因為桌寵改變文字排版。所以底部不留空白，只讓「↓ 最新」按鈕往左讓開
    st.setProperty('--wb-pet-w', petW + 'px');
    st.setProperty('--wb-pet-h', '0px');
    if (S.following) stick();
  }
  addEventListener('resize', () => { if (petW) applyPet(); });
  function notice(text, cls) {
    const n = el('div', 'notice' + (cls ? ' ' + cls : ''), text);
    log.appendChild(n);
    announce(text);
    S.ctxMain.endTurn();
    return n;
  }
  function retryTemplate(text) {
    return String(text || '').replace(/\d+(?:\.\d+)?/g, '#');
  }
  function retryNotice(text) {
    text = String(text || '');
    const tpl = retryTemplate(text);
    const last = log.lastElementChild;
    if (last && last.classList.contains('retry-notice') && !last.dataset.retryClosed && last.dataset.retryTpl === tpl) {
      if (last.dataset.retryRaw === text) {
        const count = (Number(last.dataset.retryCount) || 1) + 1;
        last.dataset.retryCount = String(count);
        last.textContent = `${text}（×${count}）`;
      } else {
        last.dataset.retryRaw = text;
        last.dataset.retryCount = '1';
        last.textContent = text;
        announce(text);
      }
      S.ctxMain.endTurn();
      return last;
    }
    const n = notice(text, 'warn retry-notice');
    n.dataset.retryTpl = tpl;
    n.dataset.retryRaw = text;
    n.dataset.retryCount = '1';
    return n;
  }
  // 看板佇列提示是模型輸入的一部分，但畫面上獨立顯示，不切斷目前正在串流的回合。
  function queuedNotice(text, parent = log) {
    const n = el('div', 'notice queued-notice');
    n.appendChild(el('span', 'queued-notice-label', L('通知')));
    n.appendChild(document.createTextNode(' ' + String(text || '')));
    parent.appendChild(n);
    return n;
  }
  function automatedNotice(text, source, parent = log) {
    const n = el('div', 'notice queued-notice auto-notice');
    n.appendChild(el('span', 'queued-notice-label', L('通知・' + String(source || '自動送出'))));
    n.appendChild(document.createTextNode(' ' + String(text || '')));
    parent.appendChild(n);
    return n;
  }
  function smallNote(ctx, text, cls) {
    if (ctx.main) announce(text);
    return ctx.breakParent().appendChild(el('div', 'line-note' + (cls ? ' ' + cls : ''), text));
  }
  function userBubble(text, images, opts = {}) {
    if (!opts.queued) S.ctxMain.endTurn();
    const t = el('section', 'turn user' + (opts.queued ? ' queued' : ''));
    const b = t.appendChild(el('div', 'bubble' + (opts.cmd ? ' cmd' : '')));
    if (images && images.length) b.appendChild(imagesEl(images));
    if (opts.bang) b.appendChild(el('div', 'bang-badge', L`附 ${opts.bang} 個指令結果`));
    // 換模型時程式附的那行（前面對話的紀錄檔）是給模型看的，重開時從紀錄讀回來也不顯示
    const parsed = Q.parse(text);
    text = parsed.text;
    t.dataset.qid = opts.qid || Q.fallbackID('user', text);
    if (opts.time) t.dataset.time = opts.time;
    const refs = opts.quotes || parsed.quotes;
    if (refs.length) {
      const labels = b.appendChild(el('div', 'quote-labels'));
      for (const q of refs) {
        const label = labels.appendChild(el('button', 'quote-label', quoteLabel(q)));
        label.type = 'button';
        label.setAttribute('aria-label', L('跳至引用訊息') + ' ' + quoteLabel(q));
        label.addEventListener('click', () => jumpQuote(q.qid));
      }
    }
    if (text) {
      const tx = b.appendChild(el('div', 'bubble-t'));
      tx.textContent = text;
      if (text.length > 900 || lines(text) > 14) {
        tx.classList.add('clamp');
        const more = b.appendChild(el('button', 'more', L('展開全部')));
        more.type = 'button';
        more.addEventListener('click', () => { const c = tx.classList.toggle('clamp'); more.textContent = c ? L('展開全部') : L('收起'); });
      }
    }
    const foot = t.appendChild(el('div', 'user-actions'));
    if (text) {
      const copy = foot.appendChild(el('button', 'turn-copy icon-btn'));
      copy.type = 'button';
      copy.innerHTML = COPY_ICON;
      copy.setAttribute('aria-label', L('複製'));
      copy.title = L('複製');
    }
    addQuoteButton(t, foot);
    (opts.queued ? queueBox : log).appendChild(t);
    return t;
  }

  // ───────────────────────── ! 指令卡片（docs/bang-command-spec.md）─────────────────────────
  // 使用者在輸入框打「! 指令」：Swift 直接跑，卡片即時往下長（stderr 淡紅色）；結束後顯示結束碼和花的時間
  const BANG_LEAD_RE = /^(?:\s*<bash-input>[\s\S]*?<\/bash-input>\s*(?:<bash-stdout>[\s\S]*?<\/bash-stdout>)?\s*(?:<bash-stderr>[\s\S]*?<\/bash-stderr>)?[ \t]*(?:（這個指令[^\n]*）)?)+/;
  const BANG_SHOW = 200;            // 卡片預設只顯示最後 200 行，「展開全部」看完整的
  const bangCards = new Map();
  const BANG_NEEDS_TTY = /(password|passphrase)\s*:|Username for |a terminal is required|no tty|Permission denied \(publickey|could not read (Username|Password)/i;
  function bangCard(rec) {
    if (bangCards.has(rec.id)) return bangCards.get(rec.id).el;
    S.ctxMain.endTurn();
    const t = el('section', 'turn bang');
    if (rec && rec.id) t.dataset.bid = String(rec.id);
    const head = t.appendChild(el('div', 'bang-head'));
    head.appendChild(el('span', 'bang-prompt', '$'));
    head.appendChild(el('code', 'bang-cmd', rec.cmd));
    const stop = head.appendChild(el('button', 'bang-stop', L('停止')));
    stop.type = 'button';
    stop.addEventListener('click', () => post({ type: 'bangStop', id: rec.id }));
    const out = t.appendChild(el('pre', 'bang-out'));
    const more = t.appendChild(el('button', 'more bang-more', L('展開全部')));
    more.type = 'button';
    more.hidden = true;
    const foot = t.appendChild(el('div', 'bang-foot'));
    const c = { id: rec.id, el: t, out, more, foot, stop, expanded: false, raf: 0,
      segs: (rec.segs || []).map((s) => ({ e: !!s.e, t: String(s.t) })),
      status: rec.status || 'running', code: rec.code == null ? null : rec.code, secs: rec.secs || 0, truncated: !!rec.truncated };
    more.addEventListener('click', () => { c.expanded = !c.expanded; bangRender(c); });
    bangCards.set(rec.id, c);
    log.appendChild(t);
    bangRender(c);
    bangFoot(c);
    return t;
  }
  function bangRender(c) {
    let nl = 0;
    for (const s of c.segs) for (let i = s.t.indexOf('\n'); i >= 0; i = s.t.indexOf('\n', i + 1)) nl++;
    const hide = !c.expanded && nl > BANG_SHOW ? nl - BANG_SHOW : 0;   // 前面要藏幾行
    c.out.textContent = '';
    let skip = hide;
    for (const s of c.segs) {
      let text = s.t;
      if (skip > 0) {
        let cut = 0;
        while (skip > 0) { const j = text.indexOf('\n', cut); if (j < 0) { cut = text.length; break; } cut = j + 1; skip--; }
        text = text.slice(cut);
      }
      if (!text) continue;
      const sp = document.createElement('span');
      if (s.e) sp.className = 'err';
      sp.textContent = text;
      c.out.appendChild(sp);
    }
    c.out.hidden = c.segs.length === 0;
    c.more.hidden = nl <= BANG_SHOW;
    c.more.textContent = c.expanded ? L('收起') : L`展開全部（${nl} 行）`;
  }
  function bangFoot(c) {
    const running = c.status === 'running';
    c.stop.hidden = !running;
    c.el.classList.toggle('running', running);
    c.foot.textContent = '';
    const bad = !running && (c.status !== 'done' || (c.code != null && c.code !== 0));
    c.foot.classList.toggle('bad', bad);
    const parts = [];
    if (running) parts.push(L('執行中…'));
    else if (c.status === 'stopped') parts.push(L('已停止'));
    else if (c.status === 'timeout') parts.push(L('逾時'));
    else if (c.status === 'interrupted') parts.push(L('執行到一半 codenv 被關掉'));
    else parts.push(L`結束碼 ${c.code == null ? '—' : c.code}`);
    if (!running && c.secs) parts.push(fmtDur(c.secs * 1000));
    if (c.truncated) parts.push(L('輸出太長，後面截掉了'));
    c.foot.appendChild(document.createTextNode(parts.join(' · ')));
    if (!running && bad && BANG_NEEDS_TTY.test(c.segs.map((s) => s.t).join(''))) {
      c.foot.appendChild(el('div', 'bang-hint', L('需要輸入的指令請到終端機格子跑')));
    }
  }
  function bangHistoryTurn(r) { if (r && r.rec) bangCard(r.rec); }
  // 排隊中的泡泡：本機模型會在工具批次間消化插話佇列。
  function queueNote(t, uuid, now) {
    let n = t.querySelector('.queued-note');
    if (!n) n = t.appendChild(el('div', 'queued-note'));
    n.innerHTML = '';
    if (now) {
      n.textContent = S.agent === '本機模型'
        ? L('插話中…（目前工具回合結束後、下次呼叫模型前送出）')
        : L`插話中…（${S.agent} 停下目前這一步就讀）`;
      return;
    }
    const label = S.agent === '本機模型'
      ? L('排隊中：本機模型完成目前一批工具後會讀到 · ')
      : L`排隊中：${S.agent} 做完這一步就會讀到 · `;
    n.appendChild(document.createTextNode(label));
    const a = n.appendChild(el('button', 'queued-now', L('馬上插話（⌃ Enter）')));
    a.type = 'button';
    a.addEventListener('click', () => { queueNote(t, uuid, true); post({ type: 'sendNow', uuid }); });
  }
  function takeQueued(t) {
    S.ctxMain.endTurn();
    t.classList.remove('queued');
    const n = t.querySelector('.queued-note');
    if (n) n.remove();
    const qid = t.dataset.qid;
    if (qid) {
      const notice = [...document.querySelectorAll('.notice.queued-notice')].find((item) => item.dataset.qid === qid);
      if (notice) log.appendChild(notice);
    }
    log.appendChild(t);
  }
  function formatReplyTime(ts, nowDate = new Date()) {
    if (typeof ts !== 'string' || !ts.trim()) return null;
    const d = new Date(ts);
    if (!Number.isFinite(d.getTime())) return null;
    const hour = d.getHours();
    const minute = String(d.getMinutes()).padStart(2, '0');
    const hour12 = hour % 12 === 0 ? 12 : hour % 12;
    const clock = `${hour12}:${minute}`;
    let timePart;
    if (hour <= 4) timePart = L`凌晨 ${clock}`;
    else if (hour <= 11) timePart = L`早上 ${clock}`;
    else if (hour === 12) timePart = L`中午 ${clock}`;
    else if (hour <= 17) timePart = L`下午 ${clock}`;
    else timePart = L`晚上 ${clock}`;
    const y = d.getFullYear(), m = d.getMonth() + 1, day = d.getDate();
    if (y === nowDate.getFullYear() && m === nowDate.getMonth() + 1 && day === nowDate.getDate()) return timePart;
    if (y !== nowDate.getFullYear()) return `${y}/${m}/${day} ${timePart}`;
    return `${m}/${day} ${timePart}`;
  }
  function resolveReplyTime(o) {
    if (!o || typeof o !== 'object') return null;
    if (typeof o.replyTimeLabel === 'string' && o.replyTimeLabel) return o.replyTimeLabel;
    if (o.timestamp) return formatReplyTime(o.timestamp);
    return null;
  }
  function turnFooter(o) {
    const turn = S.ctxMain.turn;
    const stopped = S.interrupted;
    const isErr = o.is_error && !(stopped && (o.subtype === 'error_during_execution' || !o.subtype));
    const parts = [];
    if (!stopped && !isErr) parts.push(L('完成'));
    if (o.duration_ms) parts.push(fmtDur(o.duration_ms));
    const timeLabel = resolveReplyTime(o);
    if (timeLabel) {
      parts.push(timeLabel);
      if (turn) turn.dataset.time = timeLabel;
    }
    // 不顯示 total_cost_usd：訂閱登入時那只是「換算成 API 價格」的估計，不會真的收費，顯示出來容易誤會
    if (isErr) {
      const msg = o.result || (Array.isArray(o.errors) && o.errors.join('；')) || ({ error_max_turns: L('達到回合上限'), error_during_execution: L('執行中發生錯誤'), error_max_budget_usd: L('達到花費上限') }[o.subtype]) || L('發生錯誤');
      const n = (turn || log).appendChild(el('div', 'turn-foot err'));
      n.appendChild(el('span', 'turn-foot-meta', msg + (parts.length ? ' · ' + parts.join(' · ') : '')));
      announce(msg);
    } else if (turn) {
      const foot = turn.appendChild(el('div', 'turn-foot'));
      if (parts.length) foot.appendChild(el('span', 'turn-foot-meta', parts.join(' · ')));
    }
  }
  const selectedQuotes = new Map();
  let quoteTray = null, pendingQuoteJump = null;
  const quoteLabel = (q) => (q.role === 'user' ? L('我') : L('AI')) + ' · ' + (q.preview ?? Q.preview(q.text));
  function orderedQuotes() {
    return Q.ordered(selectedQuotes.values(), [...document.querySelectorAll('.turn[data-qid]')].map((t) => t.dataset.qid));
  }
  function renderQuotes(notify = true, source = 'sync') {
    if (!quoteTray) {
      quoteTray = document.body.appendChild(el('div', 'quote-tray'));
      quoteTray.setAttribute('aria-label', L('已引用的訊息'));
    }
    const items = orderedQuotes();
    quoteTray.replaceChildren();
    quoteTray.hidden = !items.length;
    document.documentElement.style.setProperty('--quote-height', items.length ? '48px' : '0px');
    for (const q of items) {
      const chip = quoteTray.appendChild(el('button', 'quote-chip', quoteLabel(q) + ' ×'));
      chip.type = 'button';
      chip.setAttribute('aria-label', L('移除引用') + ' ' + quoteLabel(q));
      chip.addEventListener('click', () => { selectedQuotes.delete(q.qid); renderQuotes(true, 'chip-remove'); });
    }
    for (const t of document.querySelectorAll('.turn[data-qid]')) {
      const on = selectedQuotes.has(t.dataset.qid);
      t.classList.toggle('quoted', on);
      const b = t.querySelector('.quote-toggle');
      if (b) b.setAttribute('aria-pressed', String(on));
    }
    if (notify) post({ type: 'quotes', source, items: items.map(({ qid, role, text }) => ({ qid, role, text })) });
  }
  function addQuoteButton(turn, foot) {
    if (foot.querySelector('.quote-toggle')) return;
    if (!turn.dataset.qid) turn.dataset.qid = Q.fallbackID('assistant', turnTexts(turn).join('\n\n'));
    const b = el('button', 'quote-toggle icon-btn');
    b.innerHTML = QUOTE_ICON;
    b.type = 'button';
    b.title = L('引用');
    b.setAttribute('aria-label', L('引用'));
    b.setAttribute('aria-pressed', String(selectedQuotes.has(turn.dataset.qid)));
    // assistant footer 有複製鍵時，引用鍵緊接其後；狀態文字保留在兩鍵之後。
    const copy = foot.querySelector('.turn-copy');
    foot.insertBefore(b, copy ? copy.nextSibling : null);
    turn.classList.toggle('quoted', selectedQuotes.has(turn.dataset.qid));
    b.addEventListener('click', () => {
      const qid = turn.dataset.qid;
      if (selectedQuotes.has(qid)) selectedQuotes.delete(qid);
      else {
        const user = turn.classList.contains('user');
        const text = user ? (turn.querySelector('.bubble-t')?.textContent || '') : turnTexts(turn).join('\n\n');
        selectedQuotes.set(qid, { qid, role: user ? 'user' : 'assistant', text });
      }
      renderQuotes(true, 'user-click');
    });
  }
  function jumpQuote(qid) {
    pendingQuoteJump = { qid, tries: 0 };
    S.following = false;
    S.magnet = false;
    continueQuoteJump();
  }
  function continueQuoteJump() {
    const request = pendingQuoteJump;
    if (!request) return;
    const turns = [...document.querySelectorAll('.turn[data-qid]')];
    const target = turns.find((t) => t.dataset.qid === request.qid) || turns.find((t) => t._ids && t._ids.includes(request.qid));
    if (target) {
      pendingQuoteJump = null;
      showAround(target);
      target.scrollIntoView({ block: 'center' });
      target.classList.add('quote-flash');
      setTimeout(() => target.classList.remove('quote-flash'), 1800);
    } else if (!S.hasOlder || request.tries >= 5) pendingQuoteJump = null;
    else if (!S.loadingOlder) {
      request.tries++;
      S.loadingOlder = true;
      post({ type: 'loadOlder' });
    }
  }

  // 一輪回覆結束：最下面放「複製」，複製這輪 Claude 說的所有文字（原文 Markdown，不含工具和思考）
  function turnTexts(turn) {
    return [...turn.querySelectorAll(':scope > .md')].map((m) => (m._tb ? m._tb.raw : m.textContent).trim()).filter(Boolean);
  }
  function addTurnCopy(turn, replyTime = null) {
    if (turn.querySelector(':scope > .turn-foot .turn-copy') || !turnTexts(turn).length) return;
    let foot = [...turn.querySelectorAll(':scope > .turn-foot')].pop();
    if (!foot) foot = turn.appendChild(el('div', 'turn-foot'));
    const b = el('button', 'turn-copy icon-btn');
    b.type = 'button';
    b.innerHTML = COPY_ICON;
    b.setAttribute('aria-label', L('複製'));
    b.title = L('複製這段回覆的全部文字');
    foot.insertBefore(b, foot.firstChild);
    addQuoteButton(turn, foot);
    if (replyTime && !foot.querySelector('.turn-foot-meta')) {
      foot.appendChild(el('span', 'turn-foot-meta', replyTime));
    }
  }
  const fmtDur = (ms) => {
    const s = ms / 1000;
    const r = Math.round(s);      // 先進位再拆分秒：119.6 秒是 2 分 0 秒，不是 1 分 60 秒
    if (r < 60) return L`${s.toFixed(s < 10 ? 1 : 0)} 秒`;
    return L`${Math.floor(r / 60)} 分 ${r % 60} 秒`;
  };

  // ───────────────────────── 事件處理 ─────────────────────────
  function blockForStart(ctx, msgId, index, cb, live) {
    const m = ctx.msg(msgId);
    // 網頁剛重載時，紀錄檔可能已含完整答案，而同一則的串流事件仍在佇列裡。
    // 已完成訊息的串流只是重播；保留歷史畫面，不再建立第二份文字或工具卡。
    if (live && m.completedFromHistory) { m.ignoredIndices.add(index); return null; }
    let b;
    if (cb.type === 'text') b = new TextBlock(ctx.breakParent(), live);
    else if (cb.type === 'thinking' || cb.type === 'redacted_thinking') {
      const isRedacted = cb.type === 'redacted_thinking';
      const initText = isRedacted ? '' : (cb.thinking || '');
      const hasText = !isRedacted && /\S/.test(initText);
      const parent = hasText ? ctx.breakParent() : ctx.stepParent();
      b = new ThinkBlock(ctx, parent, { live: true, inline: hasText, redacted: isRedacted });
      b._streamed = true;
      if (!hasText) ctx.addStep(b);
      if (initText) b.append(initText);
    }
    else if (cb.type === 'tool_use' || cb.type === 'server_tool_use' || cb.type === 'mcp_tool_use') b = makeTool(ctx, cb.id, cb.name, cb.input && Object.keys(cb.input).length ? cb.input : null);
    else return null;
    m.blocks.push(b);
    m.byIndex.set(index, b);
    return b;
  }
  function makeTool(ctx, id, name, input) {
    if (id && S.tools.has(id)) return S.tools.get(id);
    let card;
    if (name === 'AskUserQuestion') { card = new AskCard(ctx, id, input); card.type = 'tool_use'; card.id = id; }
    else { card = new ToolCard(ctx, id, name, input); card.type = 'tool_use'; if (input) try { card.setInput(input); } catch (e) { card.discard(); throw e; } }
    if (id) S.tools.set(id, card);      // 先登記再通知上層：上層那行就算畫錯，後面的結果和核准還是接得上
    if (card instanceof ToolCard && ctx.onStep) ctx.onStep(card);
    if (!S.historyMode && S.orphans.has(id)) adoptOrphans();
    return card;
  }

  // assistant 事件：一個（或多個）完整區塊 → 取代串流中暫畫的內容
  function onAssistant(o, live) {
    const ctx = ctxFor(o);
    const msg = o.message || {};
    if (ctx.main && !ctx.quoteID) {
      ctx.quoteID = msg.id || o.uuid || Q.fallbackID('assistant', JSON.stringify(msg));
      if (ctx.turn) ctx.turn.dataset.qid = ctx.quoteID;
    }
    if (ctx.main) {
      const rt = resolveReplyTime(o);
      if (rt) {
        if (!live) ctx.replyTime = rt;
        ctx.turnTime = rt;
        if (ctx.turn) ctx.turn.dataset.time = rt;
      }
    }
    const m = ctx.msg(msg.id);
    if (!live && msg.stop_reason) m.completedFromHistory = true;
    const content = msg.content || [], drawn = m.blocks.length;
    eachRecord('assistant', Array.from(content, (blk, ci) => [blk, ci]), ([blk, ci]) => {      // 壞的那塊跳過，後面的照常
      if (!blk) return;
      if (blk.type === 'tool_use' || blk.type === 'server_tool_use' || blk.type === 'mcp_tool_use') {
        const existing = S.tools.get(blk.id);
        if (existing) { existing.setInput(blk.input); if (!m.blocks.includes(existing)) m.blocks.push(existing); return; }
        const card = makeTool(ctx, blk.id, blk.name, blk.input);
        m.blocks.push(card);
        return;
      }
      if (blk.type === 'text') {
        let b = m.blocks.find((x) => x.type === 'text' && !x.final);
        if (!b) {
          if (m.blocks.some((x) => x.type === 'text' && x.raw === blk.text)) return; // 重複送來
          if (!blk.text || !blk.text.trim()) return;
          b = new TextBlock(ctx.breakParent(), false);
          b.lazy = !live;
          m.blocks.push(b);
        }
        b.setFull(blk.text, true);
        return;
      }
      if (blk.type === 'thinking' || blk.type === 'redacted_thinking') {
        const isRedacted = blk.type === 'redacted_thinking';
        const txt = isRedacted ? '' : (blk.thinking || '');
        const hasText = !isRedacted && /\S/.test(txt);
        let b = m.blocks.find((x) => x.type === 'thinking' && !x.final);
        if (!b && live) {
          const byIdx = m.byIndex.get(ci);
          if (byIdx && byIdx.type === 'thinking' && byIdx._streamed && !byIdx._ackedByAssistant && byIdx.redacted === isRedacted) {
            b = byIdx;
          } else {
            b = m.blocks.find((x) =>
              x.type === 'thinking' && x._streamed && !x._ackedByAssistant && x.redacted === isRedacted
              && (isRedacted || !txt || !x.text || x.text === txt || txt.startsWith(x.text) || x.text.startsWith(txt))
            );
          }
        }
        if (!b && hasText && m.blocks.some((x) => x.type === 'thinking' && x.text === txt)) return;
        if (!b) {
          if (!live && !hasText) return; // 舊對話裡空白的思考（含 redacted_thinking）就不畫
          const parent = hasText ? ctx.breakParent() : ctx.stepParent();
          b = new ThinkBlock(ctx, parent, { live: false, inline: hasText, redacted: isRedacted });
          if (!hasText) ctx.addStep(b);
          m.blocks.push(b);
        } else {
          b._ackedByAssistant = true;
        }
        b.setFull(txt, o.thinking_duration_ms);
        return;
      }
      if (/_tool_result$/.test(blk.type) && blk.tool_use_id) {
        const card = S.tools.get(blk.tool_use_id);
        const args = [blk.content && blk.content.type ? JSON.stringify(blk.content) : blk.content, null, !!(blk.content && blk.content.error_code)];
        if (card) card.setResult(...args); else S.stray.set(blk.tool_use_id, args);
      }
    });
    if (ctx.main && m.blocks.length > drawn) turnStarted();
  }

  function onStream(o) {
    const e = o.event || {};
    const ctx = ctxFor(o);
    const msgId = o.api_message_id || (e.message && e.message.id) || ctx.curMsg;
    switch (e.type) {
      case 'message_start':
        ctx.curMsg = (e.message && e.message.id) || msgId;
        if (ctx.main && !ctx.quoteID && ctx.curMsg) {
          ctx.quoteID = ctx.curMsg;
          if (ctx.turn) ctx.turn.dataset.qid = ctx.quoteID;
        }
        break;
      case 'content_block_start':
        blockForStart(ctx, msgId, e.index, e.content_block || {}, true);
        break;
      case 'content_block_delta': {
        const m = ctx.msg(msgId);
        if (m.ignoredIndices.has(e.index)) break;
        const b = m.byIndex.get(e.index);
        const d = e.delta || {};
        if (!b) {
          // 某些重播或不完整串流可能沒有對應的 start。可推斷的文字／思考區塊
          // 嘗試建立；已完成歷史訊息會由 blockForStart 回傳 null，並略過整個 index。
          const cb = d.type === 'text_delta' ? { type: 'text' } : d.type === 'thinking_delta' ? { type: 'thinking' } : null;
          if (!cb) { m.ignoredIndices.add(e.index); break; }
          const nb = blockForStart(ctx, msgId, e.index, cb, true);
          if (!nb) { m.ignoredIndices.add(e.index); break; }
          if (d.type === 'text_delta' && nb.type === 'text') nb.append(d.text || '');
          else if (d.type === 'thinking_delta' && nb.type === 'thinking') nb.append(d.thinking || '');
          else m.ignoredIndices.add(e.index);
          break;
        }
        if (d.type === 'text_delta' && b.type === 'text') b.append(d.text || '');
        else if (d.type === 'thinking_delta' && b.type === 'thinking') b.append(d.thinking || '');
        else if (d.type === 'input_json_delta' && b.setPartialJson) b.setPartialJson(d.partial_json || '');
        break;
      }
      case 'content_block_stop': {
        const b = ctx.msg(msgId).byIndex.get(e.index);
        if (b && b.type === 'text') b.finish();
        else if (b && b.type === 'thinking') b.finish(null, S.interrupted);
        break;
      }
      case 'message_stop': {
        const m = ctx.msg(msgId);
        for (const b of m.blocks) { if (b.type === 'text') b.finish(); else if (b.type === 'thinking') b.finish(null, S.interrupted); }
        break;
      }
    }
  }

  const INTERRUPT_RE = /^\[Request interrupted by user(?: for tool use)?\]/;
  function onUser(o, live) {
    const ctx = ctxFor(o);
    const c = o.message && o.message.content;
    const tur = o.tool_use_result !== undefined ? o.tool_use_result : o.toolUseResult;
    const time = live ? null : resolveReplyTime(o);
    if (typeof c === 'string') { if (!live) { if (userText(c, [], o.uuid || Q.fallbackID('user', JSON.stringify(c)), time)) turnStarted(); } else if (INTERRUPT_RE.test(c)) stoppedNote(); return; }
    if (!Array.isArray(c)) return;
    const texts = [], images = [];
    const results = c.filter((b) => b && b.type === 'tool_result');
    for (const b of c) {
      if (!b) continue;
      if (b.type === 'text') texts.push(b.text || '');
      else if (b.type === 'image' && b.source) images.push(b.source.type === 'base64' ? `data:${b.source.media_type};base64,${b.source.data}` : b.source.url);
    }
    eachRecord('user', results, (r) => {
      const card = S.tools.get(r.tool_use_id);
      const myTur = results.length === 1 ? tur : null;
      if (card) {
        card.setResult(r.content, myTur, r.is_error);
        for (const p of S.perms.values()) if (p.pending && p.req && p.req.tool_use_id === r.tool_use_id) p.resolved(r.is_error ? L('已處理') : L('已允許'));
      } else S.stray.set(r.tool_use_id, [r.content, myTur, r.is_error]);
    });
    if (o.parent_tool_use_id) return; // 子代理收到的交代內容，Task 卡片已經有了
    if (live) {
      if (texts.some((t) => INTERRUPT_RE.test(t))) stoppedNote();
      return;
    }
    if (!results.length && (texts.length || images.length)) { if (userText(texts.join('\n'), images, o.uuid || Q.fallbackID('user', JSON.stringify(c)), time)) turnStarted(); }
    else if (texts.some((t) => INTERRUPT_RE.test(t))) stoppedNote();
  }
  // 紀錄裡，主對話真的畫出了新內容（被略過的系統紀錄不算）：中斷之後又有新的一輪，那次中斷不算到接下來這輪。往上補載的是以前的事，不管
  function turnStarted() { if (S.historyMode && !S.hadBefore) S.interrupted = false; }
  function stoppedNote() {
    const had = S.hadBefore;      // 往上補載的舊紀錄：只管這頁自己的，現在正在跑的、等你處理的都不動
    if (!S.historyMode || S.bulk) S.interrupted = true;      // 補載、同步進來的中斷不是現在這一輪：記了會讓這輪真的出錯也不顯示。整頁載入的，後面又有新的一輪就會清掉（turnStarted）
    for (const card of S.tools.values()) if (!(had && had.has(card)) && card.setState && (card.state === 'running' || card.state === 'waiting')) { card.setState('stopped'); card.refreshHead(); }
    if (!had && !S.bulk) endAllSubs('stopped');      // 整頁載入的最後會一起收尾
    if (!had) for (const p of S.perms.values()) if (p.pending) p.resolved(L('已停止'));
    smallNote(S.ctxMain, L('已停止'), 'stopped');
  }
  function taskNote(raw, inner) {
    const tag = (n) => ((inner.match(new RegExp('<' + n + '>([\\s\\S]*?)</' + n + '>')) || [])[1] || '').trim();
    const summary = tag('summary'), status = tag('status');
    const text = !summary ? L('背景工作通知')
      : (!status || status === 'completed') ? L`背景工作完成：${summary}` : L`背景工作結束（${status}）：${summary}`;
    const n = notice(clip(text, 200), 'task');
    n.title = raw.length > 2000 ? raw.slice(0, 2000) + '…' : raw;
  }
  // 舊對話裡的使用者文字：過濾系統插入的東西。有畫出東西才回傳 true（中斷、略過的不算）
  function userText(text, images, qid, time) {
    let t = String(text || '');
    if (INTERRUPT_RE.test(t.trim())) { stoppedNote(); return false; }
    if (/^<(local-command-caveat|system-reminder)>/.test(t.trim())) return false;
    let drew = false;
    // Claude Code 自動送來的背景工作通知（不是使用者打的）：畫成一行灰色小字，原文放在滑鼠停留提示；後面接著使用者自己打的字就照常顯示
    for (let m; (m = t.match(/^\s*<task-notification>([\s\S]*?)<\/task-notification>\s*/));) {
      taskNote(m[0].trim(), m[1]);
      drew = true;
      t = t.slice(m[0].length);
    }
    // 引擎紀錄保存的是實際輸入全文；把 codenv 佇列通知從使用者泡泡拆回獨立淡色提示。
    t = t.replace(/⟦codenv-notice:([0-9a-f-]{36}):begin⟧\n([\s\S]*?)\n⟦codenv-notice:\1:end⟧\n\n?/g, (_all, _id, body) => {
      queuedNotice(body);
      drew = true;
      return '';
    });
    t = t.replace(/⟦codenv-auto-notice:([0-9a-f-]{36}):([A-Za-z0-9+/=]*):begin⟧\n([\s\S]*?)\n⟦codenv-auto-notice:\1:end⟧/g, (_all, _id, encoded, body) => {
      let source = '自動送出';
      try { source = decodeURIComponent(escape(atob(encoded))); } catch (_) {}
      automatedNotice(body, source);
      drew = true;
      return '';
    });
    if (!t.trim() && !(images && images.length)) return drew;
    const cmd = t.match(/<command-name>([^<]*)<\/command-name>/);
    // codenv 改聊天室名字時幫 Claude 送的 /rename（ChatSession.syncName）：不當成使用者打的字顯示，它的回應也不顯示
    if (cmd && /^\/?rename$/.test(cmd[1].trim())) return drew;
    if (cmd) {
      const args = (t.match(/<command-args>([\s\S]*?)<\/command-args>/) || [])[1] || '';
      userBubble(`${cmd[1].startsWith('/') ? '' : '/'}${cmd[1]} ${args}`.trim(), images, { cmd: true, qid, time });
      return true;
    }
    const out = t.match(/<local-command-stdout>([\s\S]*?)<\/local-command-stdout>/);
    if (out && /^Session renamed to:/.test(out[1].trim())) return drew;
    if (out) { const s = stripAnsi(out[1]).trim(); if (s) notice(clip(s, 300)); return drew || !!s; }
    // 使用者一般訊息前面附的指令結果（codenv 的 ! 指令，Bang.swift）：卡片已經顯示過，不重複，旁邊標「附 N 個指令結果」
    const lead = t.match(BANG_LEAD_RE);
    if (lead) {
      const rest = t.slice(lead[0].length).trim();
      if (rest) { userBubble(rest, images, { qid, time, bang: (lead[0].match(/<bash-input>/g) || []).length }); return true; }
    }
    const bash = t.match(/<bash-input>([\s\S]*?)<\/bash-input>/);
    if (bash) { userBubble('! ' + bash[1], images, { cmd: true, qid, time }); return true; }
    if (/<bash-(stdout|stderr)>/.test(t)) return drew;
    t = t.replace(/<system-reminder>[\s\S]*?<\/system-reminder>/g, '').trim();
    if (!t && !(images && images.length)) return drew;
    userBubble(t, images, { qid, time });
    return true;
  }

  function renderBgLine() {
    if (!bgLine) return;
    const n = S.bgCount || 0;
    bgLine.hidden = !(n > 0 && !S.busy);
    if (n > 0) bgLine.textContent = L`背景工作 ${n} 件進行中`;
    alignBgLine();
  }
  // 背景工作那行接在子代理卡（組）後面時，靠近並對齊它（chat.css .bg-line.after-agents／.near）。只看對話最後幾個元素，而且那行看得到時才看
  const pendingCard = '.perm.pending, .ask.pending';
  function alignBgLine() {
    if (!bgLine || bgLine.hidden) return;
    const all = bgLine.parentElement.querySelector(':scope > .log');      // 往上補載時 log 會暫時換成別的容器
    let n = all.lastElementChild, near = true;
    bgTail.disconnect();
    bgTail.observe(all, { childList: true });
    if (n && n.matches('.turn.assistant')) {
      bgTail.observe(n, { childList: true });
      let c = n.lastElementChild;
      while (c && c.matches(pendingCard)) { c = c.previousElementSibling; near = false; }
      n = c || n.previousElementSibling;      // 空的、或只有等你處理的卡片：看前一個
    }
    const g = n && n._agents;
    bgLine.classList.toggle('after-agents', !!g);
    bgLine.classList.toggle('near', !!g && near);
    bgLine.classList.toggle('many', !!g && g.cards.length > 1);
  }
  const bgTail = new MutationObserver(alignBgLine);

  function onSystem(o) {
    switch (o.subtype) {
      case 'init':
        if (o.cwd) { S.cwd = o.cwd; guessHome(o.cwd); }
        // 權限卡、選擇題寫「Claude」的地方換成實際在跑的模型（Gemini 經 agy、ChatGPT 經 codex）
        if (o.model && !S.agentOverride) { const m = String(o.model).toLowerCase(); S.agent = m.startsWith('gemini') ? 'agy' : /^(gpt|o\d)/.test(m) ? 'Codex' : m.startsWith('copilot') ? 'Copilot' : m.startsWith('local-') ? '本機模型' : m.startsWith('apple') ? 'Apple 模型' : 'Claude'; }
        break;
      case 'permission_denied': {
        const card = S.tools.get(o.tool_use_id);
        if (card && card.setState) { card.denied = true; card.setState('denied'); card.refreshHead(); }
        else smallNote(ctxFor(o), L`沒有權限：${o.tool_name || ''}`, 'warn');
        break;
      }
      case 'thinking_tokens': {
        const m = S.ctxMain.msg();
        const b = [...m.blocks].reverse().find((x) => x.type === 'thinking' && !x.final);
        if (b) b.tokens(o.estimated_tokens);
        break;
      }
      case 'compact_boundary':
        if (S.compactingEl) { S.compactingEl.remove(); S.compactingEl = null; }
        notice(L('對話已壓縮（較早的內容整理成摘要）')); break;
      // 壓縮中（Claude 自己壓、或本機模型請 Claude 整理）／本機模型的自動壓縮沒成功
      // 「整理中」那行做完就收掉（status 換成別的、或 compact_boundary 到了）
      case 'status':
        if (S.compactingEl) { S.compactingEl.remove(); S.compactingEl = null; }
        if (o.status === 'compacting') S.compactingEl = notice(L('整理前面的對話…（上下文太長，先壓縮成摘要）'));
        else if (o.status === 'compact_failed') notice(o.message || L('自動壓縮沒成功，照原樣繼續'), 'warn');
        else if (o.status === 'tool_calls_truncated') notice(o.message || L('模型輸出被長度上限截斷，工具沒有執行。'), 'warn');
        break;
      case 'background_tasks_changed':
        for (const t of Array.isArray(o.tasks) ? o.tasks : []) if (t) learnAgent(t.task_id, t.description, t.tool_use_id);
        {
          const alive = new Set((Array.isArray(o.tasks) ? o.tasks : []).filter(Boolean).flatMap((t) => [t.tool_use_id, S.agentTool.get(t.task_id)]));
          for (const c of bgCards()) if (c.state === 'running' && !alive.has(c.id) && [...S.agentTool.values()].includes(c.id)) endSub(c, 'done');   // 認得編號、又不在清單裡＝已經結束
        }
        wb.setBackgroundCount((Array.isArray(o.tasks) ? o.tasks : []).filter((t) => t && t.ambient !== true).length);
        break;
      case 'api_retry': retryNotice(o.message || L`伺服器忙，稍後重試（${o.attempt || '?'} 次）…`); break;
      case 'task_started': case 'task_progress': learnAgent(o.task_id, o.description, o.tool_use_id); break;
      case 'task_notification': {
        const pid = o.tool_use_id || S.agentTool.get(o.task_id);
        const card = S.orphans.get(pid) || S.tools.get(pid);
        if (card && card.bg) { endSub(card, o.status === 'completed' ? 'done' : o.status === 'failed' ? 'error' : 'stopped', o.summary, true); break; }
        if (card && card.kind === 'task' && !card.result && o.summary) {
          card.finalEl.classList.add('has');
          setMarkdown(card.finalEl, o.summary);
          card.setState(o.status === 'completed' ? 'done' : o.status === 'failed' ? 'error' : card.state);
          card.refreshHead();
        }
        break;
      }
    }
  }
  function guessHome(p) { const m = String(p).match(/^\/Users\/[^/]+/); if (m) S.home = m[0]; }

  function handle(o, live) {
    if (!o || typeof o !== 'object') return;
    switch (o.type) {
      case 'stream_event': onStream(o); break;
      case 'assistant': onAssistant(o, live); break;
      case 'user': onUser(o, live); break;
      case 'system': onSystem(o); break;
      case 'control_request': onControl(o); break;
      case 'result': onResult(o); break;
      default: break;
    }
  }
  function onControl(o) {
    const req = o.request || {};
    if (req.subtype !== 'can_use_tool') return;
    if (S.perms.has(o.request_id)) return;
    if (req.tool_name === 'AskUserQuestion') {
      let card = S.tools.get(req.tool_use_id);
      if (!(card instanceof AskCard)) { card = new AskCard(S.ctxMain, req.tool_use_id, req.input); if (req.tool_use_id) S.tools.set(req.tool_use_id, card); }
      if (!permMissing(req)) {      // 沒有題目的畫不成選擇題：用一般的卡，至少能拒絕
        if (!card.el.parentNode || card.el.closest('.tool-b')) S.ctxMain.getTurn().appendChild(card.el);   // 子代理問的：卡片可能收著，要你回答的一定放在主聊天看得到的地方
        if (card.activate(o.request_id, req.input)) return;
      }
      req.codenv_no_allow = true;      // 題目沒畫出來，不能按允許
      card.el.remove();      // 只留核准卡這一張；選擇題還登記著，後來的內容和結果只更新它，不會再冒出第二張
    }
    S.perms.set(o.request_id, new PermCard(o.request_id, req));
    updateJump();
    refreshAgentGroups();
  }
  function onResult(o) {
    for (const ctx of [S.ctxMain]) for (const m of ctx.msgs.values()) for (const b of m.blocks) { if (b.type === 'text' && !b.final) b.finish(); else if (b.type === 'thinking' && !b.final) b.finish(null, S.interrupted); }
    S.ctxMain.closeGroup(true);   // 這一輪結束：最後一組也收起
    settleGroups();
    turnFooter(o);
    S.ctxMain.endTurn();
    const last = log.lastElementChild;
    if (last && last.classList.contains('retry-notice')) last.dataset.retryClosed = '1';
    S.interrupted = false;
    if (S.agent === 'agy') return; // 等各則 user_input 回送再移動泡泡
    // 還在排隊的：這一輪結束後 Claude 接著就讀，照順序移進對話。
    // 上一輪移進來的到這裡已經跑完一輪＝確定讀到了；這輪移進來的先記著，程序在讀之前就結束的話標「沒送到」
    unconfirmed.clear();
    for (const [u, t] of queued) { takeQueued(t); unconfirmed.set(u, t); }
    queued.clear();
    flushTimeline('update');
  }
  // 一筆一筆來（紀錄、同一筆裡的區塊、收尾時的卡片）：壞的那筆跳過、記一行，其餘照常。整批中斷的話，已經建好的卡片會留在表裡卻不在畫面上
  function eachRecord(where, records, draw) {
    for (const r of records || []) {
      try { draw(r); } catch (e) { console.error(where + '：跳過畫不出來的一筆', r && r.type, e); }
    }
  }
  // 排隊的訊息還沒被讀，程序就結束了 → 原本當成已送出、刪不掉；改成標「沒送到」＋刪除
  function markLost(t) {
    t.classList.add('lost');
    const n = t.appendChild(el('div', 'queued-note'));
    n.appendChild(document.createTextNode(L('沒送到：結束前沒有讀到這則 · ')));
    const b = n.appendChild(el('button', 'queued-now', L('刪除')));
    b.type = 'button';
    b.addEventListener('click', () => { t.remove(); flushTimeline('update'); });
  }

  // ───────────────────────── 對外介面（Swift 呼叫） ─────────────────────────
  function hexToRgb(h) {
    const m = String(h || '').trim().match(/^#?([0-9a-f]{6})$/i);
    if (!m) return null;
    const n = parseInt(m[1], 16);
    return [(n >> 16) & 255, (n >> 8) & 255, n & 255];
  }
  const lum = (rgb) => { const f = (c) => { c /= 255; return c <= 0.03928 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4); }; return 0.2126 * f(rgb[0]) + 0.7152 * f(rgb[1]) + 0.0722 * f(rgb[2]); };

  function applyExtractedFonts(list) {
    const id = 'wb-extracted-fonts';
    const aliases = { ui: null, mono: null };
    const rules = [];
    if (Array.isArray(list)) {
      for (const group of list) {
        if (!group || typeof group !== 'object') continue;
        const family = String(group.family || '').replace(/[^A-Za-z0-9_-]/g, '');
        const role = group.role === 'ui' ? 'ui' : group.role === 'mono' ? 'mono' : null;
        const faces = Array.isArray(group.faces) ? group.faces : [];
        if (!family || !role || !faces.length) continue;
        let added = 0;
        for (const face of faces) {
          if (!face || typeof face !== 'object') continue;
          const url = String(face.url || '');
          if (!/^codenv-font:\/\/font\/[0-9a-f]{24}\.ttf$/.test(url)) continue;
          const w = Math.max(100, Math.min(900, Math.round(+face.weight || 400)));
          const style = face.style === 'italic' ? 'italic' : 'normal';
          rules.push(`@font-face{font-family:"${family}";src:url("${url}");font-weight:${w};font-style:${style};}`);
          added++;
        }
        if (added > 0) aliases[role] = family;
      }
    }
    const existing = document.getElementById(id);
    if (!rules.length) {
      if (existing) existing.remove();
      return aliases;
    }
    const css = rules.join('\n');
    const styleEl = existing || document.head.appendChild(Object.assign(document.createElement('style'), { id }));
    if (styleEl.textContent !== css) styleEl.textContent = css;
    return aliases;
  }

  let busyTimer = null;
  const wb = {
    pathsChecked,
    setLocale(table) {
      LOCALE = table || {};
      document.title = L('對話');
    },
    setShowThinking(on) {
      document.documentElement.classList.toggle('hide-thinking', !on);
      if (S.following) stick();
      updateJump();
    },
    setTheme(t) {
      t = t || {};
      const st = document.documentElement.style;
      const extracted = applyExtractedFonts(t.extractedFonts);
      if (t.bg) st.setProperty('--bg', t.bg);
      if (t.fg) st.setProperty('--fg', t.fg);
      const ansi = Array.isArray(t.ansi) ? t.ansi : [];
      const names = ['black', 'red', 'green', 'yellow', 'blue', 'magenta', 'cyan', 'white'];
      ansi.forEach((c, i) => { if (c) st.setProperty('--ansi-' + (i < 8 ? names[i] : 'br-' + names[i - 8]), c); });
      const accent = ansi[4] || ansi[12];
      if (accent) {
        st.setProperty('--accent', accent);
        const rgb = hexToRgb(accent);
        if (rgb) st.setProperty('--on-accent', lum(rgb) > 0.28 ? '#0b0d10' : '#ffffff');
      }
      if (t.monoFont) {
        const monoName = String(t.monoFont).replace(/["\\]/g, '');
        const monoLead = extracted.mono ? `"${extracted.mono}", "${monoName}"` : `"${monoName}"`;
        st.setProperty('--mono', `${monoLead}, ui-monospace, "SF Mono", Menlo, monospace`);
      }
      if (t.monoSize) st.setProperty('--mono-size', Math.max(10, Math.min(20, +t.monoSize)) + 'px');
      // 聊天字型可跟終端機或介面設定走；沒設定時回到 CSS 的系統字型。
      if (t.bodyFont) {
        const bodyName = String(t.bodyFont).replace(/["\\]/g, '');
        const bodyLead = extracted.ui ? `"${extracted.ui}", "${bodyName}"` : `"${bodyName}"`;
        st.setProperty('--sans', `${bodyLead}, -apple-system, "PingFang TC", sans-serif`);
        st.setProperty('--body-size', (+t.bodySize || 15).toFixed(2) + 'px');
        st.setProperty('--body-weight', String(t.bodyWeight || 400));
        st.setProperty('--mono-size', ((+t.bodySize || 15) * 0.9).toFixed(2) + 'px');
      } else {
        st.removeProperty('--body-size');
        st.removeProperty('--body-weight');
        if (t.interfaceFont) {
          const uiName = String(t.interfaceFont).replace(/["\\]/g, '');
          const uiLead = extracted.ui ? `"${extracted.ui}", "${uiName}"` : `"${uiName}"`;
          st.setProperty('--sans', `${uiLead}, -apple-system, "PingFang TC", sans-serif`);
        } else {
          st.removeProperty('--sans');
        }
      }
      let dark = t.dark;
      if (dark == null && t.bg) { const rgb = hexToRgb(t.bg); dark = rgb ? lum(rgb) < 0.3 : true; }
      document.documentElement.dataset.theme = dark ? 'dark' : 'light';
      st.colorScheme = dark ? 'dark' : 'light';
      if (typeof t.showThinking === 'boolean') {
        wb.setShowThinking(t.showThinking);
      }
      if (t.contentWidth === 0) {
        st.setProperty('--wb-max-w', 'none');
      } else if (typeof t.contentWidth === 'number' && Number.isFinite(t.contentWidth) && t.contentWidth > 0) {
        st.setProperty('--wb-max-w', Math.round(Math.max(640, Math.min(1600, t.contentWidth))) + 'px');
      } else {
        st.removeProperty('--wb-max-w');
      }
      if (S.following) stick();
      updateJump();
    },
    history(records) {
      resetState();
      const prevHl = S.historyMode;
      S.historyMode = true;
      S.bulk = true;   // 整批載入：組直接收起，不做動畫、不量位置
      try {
        eachRecord('history', records, (r) => {
          if (r && r.type === 'wbDivider') { S.ctxMain.endTurn(); notice(r.text, 'divider'); return; }   // 換過模型：各家紀錄接起來的分隔線
          if (r && r.type === 'wbBang') { bangHistoryTurn(r); return; }                                   // 用 ! 跑過的指令（Swift 依時間插進來）
          if (!r || (r.type !== 'user' && r.type !== 'assistant')) return;
          if (r.isMeta || r.isSidechain || r.isVisibleInTranscriptOnly) return;
          if (r.cwd && !S.cwd) { S.cwd = r.cwd; guessHome(r.cwd); }
          if (r.isCompactSummary) { notice(L('（較早的對話已壓縮成摘要）')); return; }
          handle(r, false);
        });
        // 舊對話沒結果的工具：不要一直轉圈
        eachRecord('history 收尾', S.tools.values(), (c) => { if (c.state === 'running' && c.setState) { c.setState('stopped'); c.refreshHead(); } });
        endAllSubs('stopped');
        S.ctxMain.endTurn();
      } finally {
        S.historyMode = prevHl;
        S.bulk = false;
      }
      S.following = true;
      pack();
      raf(stick);
      flushTimeline('replace');
    },
    // 同步顯示（對話在別處進行）：把紀錄檔新長出來的記錄接在後面，不清空畫面
    historyAppend(records) {
      const prevHl = S.historyMode;
      S.historyMode = true;
      S.batch++;   // 這一批新長出來的組直接收起；之前就在畫面上的組照常（可動畫、補捲動位置）
      try {
        eachRecord('historyAppend', records, (r) => {
          if (!r || (r.type !== 'user' && r.type !== 'assistant')) return;
          if (r.isMeta || r.isSidechain || r.isVisibleInTranscriptOnly) return;
          if (r.cwd && !S.cwd) { S.cwd = r.cwd; guessHome(r.cwd); }
          if (r.isCompactSummary) { notice(L('（較早的對話已壓縮成摘要）')); return; }
          handle(r, false);
        });
      } finally {
        S.batch++;
        S.historyMode = prevHl;
      }
      stick();
      packNew();
      flushTimeline('append');
    },
    event(o) {
      if (typeof o === 'string') { try { o = JSON.parse(o); } catch (_) { return; } }
      try { handle(o, true); } catch (e) { console.error('wb.event', e, o); }
      packNew();
    },
    clearQuotes() { selectedQuotes.clear(); renderQuotes(); },
    restoreQuotes(items) {
      selectedQuotes.clear();
      for (const q of items || []) selectedQuotes.set(q.qid, q);
      renderQuotes();
    },
    localUser(m) {
      m = m || {};
      const time = (typeof m.time === 'string' && m.time)
        ? m.time
        : (formatReplyTime(m.timestamp || new Date().toISOString()) || '');
      const noticeParent = m.queued ? queueBox : log;
      if (m.notice && m.uuid) {
        const n = queuedNotice(String(m.notice), noticeParent);
        n.dataset.qid = m.uuid;
      }
      if (m.queued && m.uuid) {
        const t = userBubble(m.text || '', m.images || [], { queued: true, bang: m.bang, qid: m.uuid, quotes: m.quotes, time });
        queued.set(m.uuid, t);
        queueNote(t, m.uuid, !!m.now);
        S.lastLocal = { uuid: m.uuid, el: t };
      } else {
        S.interrupted = false;
        S.lastLocal = { uuid: m.uuid, el: userBubble(m.text || '', m.images || [], { bang: m.bang, qid: m.uuid, quotes: m.quotes, time }) };
      }
      // 送出＝扣上卡扣：之後 Claude 的思考、回覆一直貼在最新一行，直到使用者自己往上捲
      S.pinnedActive = null;
      S.holdUnfollow = null;
      S.magnet = true;
      S.following = true;
      S.jumping = false;
      S.userScrollAt = 0;
      stick();
      updateJump();
      flushTimeline('append');
    },
    localAutomatedNotice(m) {
      m = m || {};
      const parent = m.queued ? queueBox : log;
      if (m.notice && m.uuid) {
        const notice = queuedNotice(String(m.notice), parent);
        notice.dataset.qid = m.uuid;
      }
      const n = automatedNotice(m.text || '', m.automatedSource, parent);
      if (m.uuid) {
        n.dataset.qid = m.uuid;
        if (m.queued) { queued.set(m.uuid, n); queueNote(n, m.uuid, !!m.now); }
      }
      if (!m.queued) S.interrupted = false;      // 跟使用者送出的一樣：新的一輪開始
      S.lastLocal = { uuid: m.uuid, el: n };
      S.magnet = true;
      stick();
    },
    // 這則其實沒送出去（程序開不起來、寫不進去）：把剛畫的泡泡收回來；字會放回輸入框，不然重送會出現兩個泡泡
    unsend(uuid) {
      const l = S.lastLocal;
      const target = [...document.querySelectorAll('.turn.user')].find((t) => t.dataset.qid === uuid);
      if (l && l.uuid === uuid) S.lastLocal = null;
      queued.delete(uuid);
      unconfirmed.delete(uuid);
      if (target) target.remove();
      for (const n of document.querySelectorAll('.notice.queued-notice')) if (n.dataset.qid === uuid) n.remove();
      flushTimeline('update');
    },
    // Claude 讀進了這則（回送）：從排隊區移進對話
    // ! 指令：開始（卡片出現）、輸出一段、結束（最後完整的資料）
    bangStart(rec) { bangCard(Object.assign({ status: 'running', segs: [] }, rec)); S.pinnedActive = null; S.holdUnfollow = null; S.magnet = true; S.following = true; stick(); },
    bangOut(id, text, isErr) {
      const c = bangCards.get(id);
      if (!c) return;
      const last = c.segs[c.segs.length - 1];
      if (last && last.e === !!isErr) last.t += text; else c.segs.push({ e: !!isErr, t: String(text) });
      if (!c.raf) c.raf = raf(() => { c.raf = 0; bangRender(c); stick(); });
    },
    bangEnd(rec) {
      const c = bangCards.get(rec.id);
      if (!c) { bangCard(rec); return; }
      c.status = rec.status; c.code = rec.code == null ? null : rec.code; c.secs = rec.secs || 0; c.truncated = !!rec.truncated;
      if (Array.isArray(rec.segs)) c.segs = rec.segs.map((s) => ({ e: !!s.e, t: String(s.t) }));
      bangRender(c);
      bangFoot(c);
      stick();
    },
    userTaken(uuid) {
      S.interrupted = false;   // 讀進了新的訊息：新的一輪開始
      unconfirmed.delete(uuid);
      const t = queued.get(uuid);
      if (!t) return;
      queued.delete(uuid);
      takeQueued(t);
      stick();
      flushTimeline('update');
    },
    // 這一輪結束：還在排隊的照順序移進對話（Claude 接著就會讀）
    // 輸入框是空的按 ⌃ Enter：排隊中的訊息全部馬上插話（跟按每則的「馬上插話」一樣）
    agySteerFailed() {
      if (S.agent === 'agy') {
        for (const [uuid, t] of queued) queueNote(t, uuid, false);
      }
    },
    sendQueuedNow() {
      for (const [uuid, t] of queued) {
        queueNote(t, uuid, true); post({ type: 'sendNow', uuid });
        if (S.agent === 'agy') break; // 重開一次就會帶上整個佇列
      }
      return queued.size;
    },
    // 程序結束：還沒被讀進去的（排隊中的、剛移進對話還沒確認的）都沒送到
    flushQueued() {
      endAllSubs('stopped');
      if (!queued.size && !unconfirmed.size) return;
      for (const t of queued.values()) { takeQueued(t); markLost(t); }
      for (const t of unconfirmed.values()) markLost(t);
      queued.clear();
      unconfirmed.clear();
      stick();
      flushTimeline('update');
    },
    permissionResolved(id, note) {
      const p = S.perms.get(id);
      if (p) p.resolved(note);
    },
    resolveAllPermissions(note) {
      for (const p of S.perms.values()) if (p.resolved) p.resolved(note);
    },
    // 背景工作 N 件進行中（0＝不顯示）；處理中（正在處理）時不顯示，兩行不混用
    setBackgroundCount(n) {
      S.bgCount = Math.max(0, n | 0);
      if (!S.bgCount) endAllSubs('done');   // 已經沒有背景工作（含程序結束後清空）
      renderBgLine();
    },
    setBusy(b) {
      S.busy = !!b;
      typing.hidden = !S.busy;
      renderBgLine();
      const typingTitle = typing.querySelector('.typing-t');
      if (typingTitle) typingTitle.textContent = `${S.agent} 正在處理`;
      clearInterval(busyTimer);
      clearInterval(followGuard);
      if (S.busy) {
        if (S.following && !S.jumping) S.magnet = true;   // 不管這輪是誰開始的（別處傳來的訊息也算），本來在底就扣上
        let logged = false;
        followGuard = setInterval(() => {
          if (!S.following || S.jumping || distFromBottom() <= 2) return;
          if (!logged) { logged = true; scrollLog('補貼底（照理該在底卻不在）'); }
          stick();
        }, 200);
        S.busySince = Date.now();
        const s = typing.querySelector('.typing-s');
        s.textContent = '';
        busyTimer = setInterval(() => {
          const sec = Math.floor((Date.now() - S.busySince) / 1000);
          s.textContent = sec >= 3 ? fmtDur(sec * 1000).replace(/\.0 /, ' ') : '';
        }, 1000);
      } else {
        // 停下來時還在轉圈的思考收起來
        for (const m of S.ctxMain.msgs.values()) for (const b of m.blocks) if (b.type === 'thinking' && !b.final) b.finish(null, true);
        S.ctxMain.closeGroup(true);
        settleGroups();
      }
      stick();
    },
    setAgent(name) {
      S.agent = String(name || 'Claude');
      S.agentOverride = true;
      const typingTitle = typing.querySelector('.typing-t');
      if (typingTitle) typingTitle.textContent = `${S.agent} 正在處理`;
    },
    notice(text) { notice(String(text || '')); stick(); },
    mcpUnlock() { for (const b of log.querySelectorAll('.mcp-card button')) b.disabled = false; },
    mcpPanel(d) {
      d = d || {};
      for (const old of log.querySelectorAll('.mcp-card')) old.remove();
      S.ctxMain.endTurn();
      const statusLabel = (st) => {
        switch (st) {
          case 'connected': return L('已連線');
          case 'failed': return L('連線失敗');
          case 'needs-auth': return L('需要登入');
          case 'pending': return L('連線中');
          case 'disabled': return L('已停用');
          default: return String(st || '');
        }
      };
      const card = el('div', 'mcp-card');
      card.appendChild(el('div', 'mcp-head', L('MCP 伺服器')));
      if (d.note) card.appendChild(el('div', 'mcp-note', String(d.note)));
      const servers = Array.isArray(d.servers) ? d.servers : [];
      if (!servers.length) {
        card.appendChild(el('div', 'mcp-empty', L('目前沒有設定 MCP 伺服器')));
      } else {
        const list = card.appendChild(el('div', 'mcp-list'));
        let hasDynamic = false;
        for (const s of servers) {
          if (!s || typeof s !== 'object') continue;
          const name = String(s.name || '');
          const st = String(s.status || '');
          const scope = s.scope ? String(s.scope) : '';
          if (scope === 'dynamic') hasDynamic = true;
          const row = list.appendChild(el('div', 'mcp-row'));
          const main = row.appendChild(el('div', 'mcp-row-main'));
          main.appendChild(el('span', 'mcp-name', name));
          const stCls = ['connected', 'failed', 'needs-auth', 'pending', 'disabled'].includes(st) ? ' st-' + st : '';
          main.appendChild(el('span', 'mcp-status' + stCls, statusLabel(st)));
          if (scope !== 'dynamic') {
            const btn = main.appendChild(el('button', 'mcp-btn', st === 'disabled' ? L('啟用') : L('重新連線')));
            btn.type = 'button';
            btn.addEventListener('click', () => {
              btn.disabled = true;
              post({ type: 'mcpReconnect', name });
            });
          }
          if (s.error) row.appendChild(el('div', 'mcp-err', String(s.error)));
        }
        if (hasDynamic) {
          const foot = card.appendChild(el('div', 'btns mcp-foot'));
          const restartBtn = foot.appendChild(el('button', '', L('重啟這一格的 Claude')));
          restartBtn.type = 'button';
          restartBtn.addEventListener('click', () => {
            restartBtn.disabled = true;
            post({ type: 'mcpRestart' });
          });
        }
      }
      log.appendChild(card);
      stick();
    },
    // 右下角桌寵空位：最底下留高度、「↓ 最新」讓開寬度（0 0＝沒有空位）
    // 程式碼顏色（設定頁）：{keyword, type, function, string, number, attr, comment} → #RRGGBB；null＝照 iTerm 的 ANSI 顏色
    setCodeColors(map) {
      const st = document.documentElement.style;
      for (const k of ['keyword', 'type', 'function', 'string', 'number', 'attr', 'comment']) {
        if (map && map[k]) st.setProperty('--code-' + k, map[k]); else st.removeProperty('--code-' + k);
      }
      if (map) document.documentElement.dataset.codeCustom = '1'; else delete document.documentElement.dataset.codeCustom;
    },
    // 右下角桌寵空位的大小（只用來讓「↓ 最新」按鈕讓開）
    setPetInset(w, h) {
      petW = Math.max(0, w | 0); petH = Math.max(0, h | 0);
      applyPet();
    },
    // 放在最上面的提示（例如「前面還有 N 則沒載入」）
    noticeTop(text) { const n = el('div', 'notice', String(text || '')); log.insertBefore(n, log.firstChild); },
    // 往上捲載入更早的：先排在看不見的暫存區，排好整塊插到最上面，捲動位置補回同樣的高度（畫面不跳）
    // more＝再更早還有沒有；沒有了就把頂端的提示拿掉
    historyPrepend(records, more) {
      const box = el('div'), place = holdPlace(), use = holdUse();
      const saveLog = log, saveCtx = S.ctxMain, prevHl = S.historyMode, prevFollow = S.following;
      const had = S.hadBefore = new Set([...S.tools.values(), ...S.orphans.values()]);   // 補載前就有的（可能正在跑）不動
      log = box; S.ctxMain = new Ctx(box, true); S.historyMode = true; S.following = false;
      let tail = null, open = null;
      try {
        eachRecord('historyPrepend', records, (r) => {
          if (r && r.type === 'wbDivider') { S.ctxMain.endTurn(); notice(r.text, 'divider'); return; }
          if (r && r.type === 'wbBang') { bangHistoryTurn(r); return; }
          if (!r || (r.type !== 'user' && r.type !== 'assistant')) return;
          if (r.isMeta || r.isSidechain || r.isVisibleInTranscriptOnly) return;
          if (r.isCompactSummary) { notice(L('（較早的對話已壓縮成摘要）')); return; }
          handle(r, false);
        });
        tail = S.ctxMain.here();
        open = S.ctxMain.group;
        S.ctxMain.endTurn();
        // 結果在比較新的那頁（已經載過、當時還沒有這張卡）
        eachRecord('historyPrepend 結果', [...S.stray], ([id, args]) => { const c = S.tools.get(id); if (c && !had.has(c)) { S.stray.delete(id); c.setResult(...args); } });
        // 還是沒有結果的：不要一直轉圈
        eachRecord('historyPrepend 收尾', S.tools.values(), (c) => { if (c.state === 'running' && c.setState && !had.has(c)) { c.setState('stopped'); c.refreshHead(); } });
        eachRecord('historyPrepend 收尾', S.orphans.values(), (c) => { if (c.state === 'running' && !had.has(c)) endSub(c, 'stopped'); });   // 這頁補的子代理卡也一樣；真的還在跑的，下一個即時輸出會讓它再轉
      } finally {
        log = saveLog; S.ctxMain = saveCtx; S.historyMode = prevHl; S.following = prevFollow; S.hadBefore = null;
        finishOlder();
        S.loadingOlder = false;      // 這頁出錯也要能再載入
        const n = log.querySelector('.notice.more-top');
        if (n) n.textContent = L('往上捲可以載入更早的訊息');
      }
      adoptOrphans();
      const items = logItems().filter((n) => !n.matches('.more-top'));
      let [top1, top2] = items;
      if (top1) showAround(top1);      // 可能要接上內容：先還原，前後高度才量得準
      const old = log.querySelector('.notice.more-top');
      if (old) old.remove();
      // 舊頁結尾的回覆還沒完：頁尾先拿掉，後面的才接得上。新頁開頭是補的子代理卡的話，它其實也在這一則裡
      if (tail !== box.lastElementChild) tail = null;
      const foot = tail && tail.querySelector(':scope > .turn-foot');
      if (foot) foot.remove();
      const olderGroup = agentGroupAt(box, 'last'), newerGroup = agentGroupAt(log, 'first');
      if (olderGroup && newerGroup) newerGroup.takeBefore(olderGroup);
      if (tail && top1 && top1._agents && top1._past) {
        if (top2 && top2._past) { top2.prepend(top1); top1 = top2; }
        // 後面接的不是回覆：這一則到補的卡為止。後面沒東西（對話最尾端）就不搬：接著來的子代理還要進同一組
        else if (items.slice(1).some((n) => !blank(n))) { tail.append(top1); top1 = null; }
      }
      if (tail && top1 && top1._past && !top1._agents) {
        const bulk = S.bulk;
        S.bulk = true;      // 位置下面一起補，步驟組不要自己再補一次、也不做動畫
        try { joinTurn(tail, open, top1); } finally { S.bulk = bulk; }
      } else if (foot) tail.appendChild(foot);
      const made = wrap([...box.children]);
      const first = log.firstChild;
      while (box.firstChild) log.insertBefore(box.firstChild, first);
      dropEmptySegs();
      S.hasOlder = !!more;
      if (more) wb.moreAbove(true);
      const moved = place();
      use();
      if (S.holdUnfollow) S.holdUnfollow.scrollTop += moved;
      if (S.pinnedActive) S.pinnedActive.scrollTop += moved;
      settle(made);
      renderQuotes();
      continueQuoteJump();
      if (!moved && !S.following && sc().scrollTop <= 2) maybeLoadOlder();      // 整頁都併進收著的那組：還停在頂端，再往上捲也不會有捲動事件
      flushTimeline('prepend');
    },
    // 最上面放「往上捲載入更早的訊息」，捲到頂端附近就跟 App 要
    scrollEdge(top) {
      if (!top) { jumpToBottom(); return; }
      S.pinnedActive = null;
      S.holdUnfollow = null;
      release('⌘ ↑');
      S.following = false;
      S.jumping = false;
      const s = sc();
      if (s.scrollTop <= 2 && S.hasOlder && !S.loadingOlder) {
        S.loadingOlder = true;
        const n = log.querySelector('.notice.more-top');
        if (n) n.textContent = L('載入更早的訊息…');
        post({ type: 'loadOlder' });
      } else s.scrollTop = 0;
      S.lastScrollTop = s.scrollTop;
      updateJump();
      reportTimelineActive();
    },
    setKeepAll(on) { keepAll = !!on; segUpdate([...segs]); },
    setTimelineReporting(on) {
      const next = !!on;
      if (next === timelineReporting) {
        if (next && (timelineDirty || !lastTimelineSig)) flushTimeline(timelinePendingChange || 'replace');
        return;
      }
      timelineReporting = next;
      if (!next) {
        // 還沒送出的更新要記成 dirty，重開時補送
        if (timelineTimer) timelineDirty = true;
        clearTimeout(timelineTimer);
        timelineTimer = null;
        clearTimeout(timelineActiveTimer);
        timelineActiveTimer = null;
        return;
      }
      if (timelineDirty || !lastTimelineSig) {
        flushTimeline(timelinePendingChange || 'replace');
      } else {
        reportTimelineActive();
      }
    },
    scrollToTurn(id) {
      const targetId = String(id || '');
      if (!targetId) return false;
      const turns = timelineTurns();
      if (!turns.length) return false;
      const idx = turns.findIndex((t) => (t.dataset.tlid || t.dataset.qid || '') === targetId || t.dataset.qid === targetId);
      if (idx < 0) return false;
      const target = turns[idx];
      if (idx === turns.length - 1) {
        jumpToBottom();
        return true;
      }
      clearTimeout(jumpToBottom.t);
      const jumpAt = Date.now();
      const seq = ++timelineJumpSeq;
      S.following = false;
      S.magnet = false;
      S.jumping = false;
      S.userScrollAt = jumpAt;
      S.suppressAutoOlderUntil = jumpAt + 500;
      const apply = () => {
        if (!target.isConnected) return;
        showAround(target);
        const s = sc();
        const r = turnRect(target, idx, s);
        const maxTop = Math.max(0, s.scrollHeight - s.clientHeight);
        const nextTop = Math.max(0, Math.min(maxTop, Math.round(s.scrollTop + r.top - 30)));
        S.holdUnfollow = { scrollTop: nextTop };
        s.scrollTop = nextTop;
        S.lastScrollTop = s.scrollTop;
        const tid = target.dataset.tlid || target.dataset.qid || targetId;
        const clampedAtBottom = distFromBottom() < 6;
        S.holdUnfollow = clampedAtBottom ? { scrollTop: s.scrollTop } : null;
        S.pinnedActive = clampedAtBottom ? { id: tid, scrollTop: s.scrollTop } : null;
        updateJump();
        reportTimelineActive();
      };
      apply();
      raf(() => {
        if (seq !== timelineJumpSeq || S.following || S.jumping || S.magnet || S.userScrollAt !== jumpAt) return;
        apply();
      });
      target.classList.remove('quote-flash');
      if (typeof target.offsetWidth === 'number') void target.offsetWidth;
      target.classList.add('quote-flash');
      clearTimeout(target._qfTimer);
      target._qfTimer = setTimeout(() => target.classList.remove('quote-flash'), 1800);
      return true;
    },
    moreAbove(silent = false) {
      if (!log.querySelector('.notice.more-top')) {
        const n = el('div', 'notice more-top', L('往上捲可以載入更早的訊息'));
        log.insertBefore(n, log.firstChild);
      }
      S.hasOlder = true;
      if (!silent) flushTimeline('update');
    },
    noMoreAbove() { const n = log.querySelector('.notice.more-top'); if (n) n.remove(); S.hasOlder = false; S.loadingOlder = false; continueQuoteJump(); flushTimeline('update'); },
    // 卸載網頁前抓取閱讀位置：目前畫面最上面那則訊息的識別與偏移，以及是否貼在最底
    scrollAnchor() {
      const s = sc();
      const turns = logTurns();
      const bottom = (S.following && Math.abs(s.scrollTop - S.lastScrollTop) <= 2) || (!S.holdUnfollow && distFromBottom() < 6);
      if (!turns.length) return { bottom: true, qid: '', index: -1, fromEnd: 0, offset: 0 };
      let idx = firstBelow(turns, 0, s);
      if (idx < 0) idx = turns.length - 1;
      const t = turns[idx];
      const qid = turnId(t);
      const offset = Math.round(turnRect(t, idx, s).top);
      let fromEnd = 0;
      if (qid) {
        for (let i = turns.length - 1; i > idx; i--) if (turnId(turns[i]) === qid) fromEnd++;
      }
      // tail＝從最後一則倒數第幾則：沒有識別的訊息靠它，重建時只載入最後一段也對得上（從頭數會對到別則；agy Argon 11/6）
      return { bottom, qid, index: idx, tail: turns.length - 1 - idx, fromEnd, offset };
    },
    // 重建歷史後還原閱讀位置：原本貼底或目標訊息不在載入範圍內就貼底，否則捲回該則訊息＋偏移並關閉自動貼底
    restoreAnchor(a) {
      if (!a || typeof a !== 'object' || (a.bottom ?? a.atBottom ?? a.following)) {
        S.pinnedActive = null;
        S.holdUnfollow = null;
        S.following = true;
        S.jumping = false;
        stick();
        raf(stick);
        updateJump();
        reportTimelineActive();
        return true;
      }
      const turns = logTurns();
      const qid = a.qid ?? a.id ?? '';
      let target = null, idx = -1;
      if (qid) {
        const hits = [];
        turns.forEach((t, i) => { if (turnId(t) === qid) hits.push({ t, i }); });
        if (hits.length) {
          const pick = typeof a.fromEnd === 'number' && hits.length - 1 - a.fromEnd >= 0
            ? hits[hits.length - 1 - a.fromEnd]
            : hits[0];
          target = pick.t;
          idx = pick.i;
        }
      } else if (Number.isInteger(a.tail) && a.tail >= 0) {
        const i = turns.length - 1 - a.tail;
        if (i >= 0) { target = turns[i]; idx = i; }
      } else if (typeof a.index === 'number' && a.index >= 0 && a.index < turns.length) {
        target = turns[a.index];
        idx = a.index;
      }
      if (!target) {
        S.pinnedActive = null;
        S.holdUnfollow = null;
        S.following = true;
        S.jumping = false;
        stick();
        raf(stick);
        updateJump();
        reportTimelineActive();
        return false;
      }
      const rawOffset = a.offset ?? a.top ?? 0;
      const offset = typeof rawOffset === 'number' && Number.isFinite(rawOffset) ? rawOffset : 0;
      S.pinnedActive = null;
      S.holdUnfollow = null;
      S.following = false;
      S.magnet = false;
      S.jumping = false;
      const apply = () => {
        if (!target.isConnected) return;
        showAround(target);
        const s = sc();
        const r = turnRect(target, idx, s);
        const maxTop = Math.max(0, s.scrollHeight - s.clientHeight);
        s.scrollTop = Math.max(0, Math.min(maxTop, Math.round(s.scrollTop + (r.top - offset))));
        S.lastScrollTop = s.scrollTop;
        updateJump();
        reportTimelineActive();
      };
      apply();
      raf(() => {
        if (S.following || S.jumping || S.magnet || userScrolled()) return;
        apply();
      });
      return true;
    },
    // 網頁端補充：清空畫面（換對話時用）
    clear() { resetState(); flushTimeline('replace'); },
  };
  const logTurns = () => logItems().filter((c) => c.classList && c.classList.contains('turn'));
  const turnId = (t) => t.dataset.qid || (t.dataset.bid ? 'bang:' + t.dataset.bid : '');
  // 第一則底邊在 y 以下的。整段都在上面的看段就好，不必一則一則量
  function firstBelow(turns, y, s) {
    let above = null;
    return turns.findIndex((t, i) => {
      const g = segOf(t);
      if (g) {
        if (g === above) return false;
        if (g.getBoundingClientRect().bottom <= y) { above = g; return false; }
      }
      return turnRect(t, i, s).bottom > y;
    });
  }
  function turnRect(t, idx, s) {
    if (typeof t.getBoundingClientRect === 'function') return t.getBoundingClientRect();
    const top = (typeof t.offsetTop === 'number' ? t.offsetTop : idx * 100) - s.scrollTop;
    const height = typeof t.offsetHeight === 'number' ? t.offsetHeight : 100;
    return { top, bottom: top + height, height };
  }

  // ───────────────────────── 時間軸（回報目前可見回合與閱讀位置給右欄）─────────────────────────
  const TL_CODENV_QUOTE_RE = /〔codenv 引用〕[\s\S]*?〔codenv 引用結束〕/g;
  const TL_CODENV_BLOCK_RE = /(?:\n\n|^|\s)〔codenv (?:引用|換模型|聊天室名稱|程式碼區)〕[\s\S]*$/;
  const TL_CODENV_TAG_RE = /〔codenv[^〕]*〕/g;
  const TL_NOTICE_RE = /⟦codenv-(?:auto-)?notice:[^\n]*?:begin⟧[\s\S]*?⟦codenv-(?:auto-)?notice:[^\n]*?:end⟧/g;
  const TL_XML_BLOCK_RE = /<(bash-input|bash-stdout|bash-stderr|system-reminder|local-command-caveat|task-notification|command-name|command-args|local-command-stdout)>[\s\S]*?<\/\1>/g;
  const TL_XML_TAG_RE = /<\/?(?:bash-input|bash-stdout|bash-stderr|system-reminder|local-command-caveat|task-notification|command-name|command-args|local-command-stdout)>/g;
  const TL_GRAPHEME_SEGMENTER = (typeof Intl === 'object' && typeof Intl.Segmenter === 'function')
    ? new Intl.Segmenter('zh-Hant', { granularity: 'grapheme' })
    : null;
  let timelineSeq = 0;
  let timelineJumpSeq = 0;
  let timelineTimer = null;
  let timelineActiveTimer = null;
  let timelinePendingChange = null;
  let timelineReporting = true;
  let timelineDirty = false;
  let lastTimelineSig = '';
  let lastTimelineActiveId = null;

  function invalidateTimelineTurn(turn) {
    if (turn) turn._tlPreviewCache = null;
  }

  function mergeTimelineChange(prev, next) {
    if (!prev) return next || 'update';
    if (!next) return prev;
    if (prev === 'replace' || next === 'replace') return 'replace';
    if (prev === 'prepend' || next === 'prepend') return 'prepend';
    if (prev === 'append' || next === 'append') return 'append';
    return 'update';
  }

  function clipGraphemes(text, limit) {
    const value = String(text || '');
    if (!value || limit <= 0) return '';
    if (value.length <= limit) return value;
    // 先粗略截斷再做字素切割，避免對長訊息整段切字素（單一字素最長約十餘碼元，預留 16 倍已涵蓋複合 emoji）。
    const maxUnits = Math.max(limit * 16, 256);
    let sample = value;
    let coarseClipped = false;
    if (value.length > maxUnits) {
      let cut = maxUnits;
      const hi = value.charCodeAt(cut - 1);
      if (hi >= 0xd800 && hi <= 0xdbff) cut++;
      sample = value.slice(0, cut);
      coarseClipped = value.length > cut;
    }
    const keep = Math.max(0, limit - 1);
    if (TL_GRAPHEME_SEGMENTER) {
      let out = '';
      let count = 0;
      for (const seg of TL_GRAPHEME_SEGMENTER.segment(sample)) {
        count++;
        if (count <= keep) out += seg.segment;
        else if (count > limit) return out + '…';
      }
      return (coarseClipped && count >= limit) ? (out + '…') : value;
    }
    const chars = Array.from(sample);
    if (chars.length > limit || (coarseClipped && chars.length >= limit)) {
      return chars.slice(0, keep).join('') + '…';
    }
    return value;
  }

  function cleanTimelinePreview(raw, role, hasImages = false) {
    let s = String(raw || '');
    if (s.includes('〔') || s.includes('⟦') || s.includes('<')) {
      s = s.replace(TL_CODENV_QUOTE_RE, ' ');
      if (Q && typeof Q.parse === 'function') s = Q.parse(s).text;
      s = s.replace(TL_CODENV_BLOCK_RE, '');
      s = s.replace(TL_CODENV_TAG_RE, ' ');
      s = s.replace(TL_NOTICE_RE, ' ');
      s = s.replace(TL_XML_BLOCK_RE, ' ');
      s = s.replace(TL_XML_TAG_RE, ' ');
    }
    s = s.replace(/\s+/g, ' ').trim();
    if (!s) {
      if (role === 'assistant') return L('（執行工具）');
      if (hasImages) return L('（圖片）');
      return '';
    }
    return clipGraphemes(s, 40);
  }

  function timelineTurns() {
    const out = [];
    const collect = (items) => {
      for (const c of items) {
        if (c.classList && c.classList.contains('turn') && (c.classList.contains('user') || c.classList.contains('assistant'))) {
          out.push(c);
        }
      }
    };
    collect(logItems());
    collect(queueBox.children);
    return out;
  }

  function assignTimelineIds(turns) {
    const used = new Set();
    for (const t of turns) {
      const existing = t.dataset.tlid;
      if (existing && !used.has(existing)) { used.add(existing); continue; }
      const base = t.dataset.qid || '';
      let id = base && !used.has(base) ? base : '';
      if (!id) {
        do { id = (base ? base + '#' : 'tl-') + (++timelineSeq); } while (used.has(id));
      }
      t.dataset.tlid = id;
      used.add(id);
    }
  }

  function timelineTurnPreview(t, role) {
    const cached = t._tlPreviewCache;
    if (cached && cached.role === role && cached.locale === LOCALE) return cached.preview;
    let preview;
    if (role === 'user') {
      const bt = t.querySelector(':scope > .bubble > .bubble-t');
      const hasImages = !!t.querySelector('.imgs img');
      preview = cleanTimelinePreview(bt ? bt.textContent : '', 'user', hasImages);
      if (!preview) {
        const bb = t.querySelector('.bang-badge');
        if (bb) preview = clipGraphemes(bb.textContent.trim(), 40);
      }
    } else {
      preview = cleanTimelinePreview(turnTexts(t).join(' '), 'assistant', false);
    }
    t._tlPreviewCache = { role, locale: LOCALE, preview };
    return preview;
  }

  function computeActiveTurn(turns) {
    if (!turns.length) return '';
    const s = sc();
    if (S.pinnedActive) {
      if (Math.abs(s.scrollTop - S.pinnedActive.scrollTop) <= 4 && turns.some((t) => t.dataset.tlid === S.pinnedActive.id)) {
        return S.pinnedActive.id;
      }
      S.pinnedActive = null;
    }
    if ((S.jumping && S.following) || distFromBottom() < 6) {
      return turns[turns.length - 1].dataset.tlid || '';
    }
    const i = firstBelow(turns, 40, s);
    return turns[i < 0 ? turns.length - 1 : i].dataset.tlid || '';
  }

  function reportTimelineActive() {
    clearTimeout(timelineActiveTimer);
    timelineActiveTimer = null;
    if (!timelineReporting) return;
    const turns = timelineTurns();
    assignTimelineIds(turns);
    const activeId = computeActiveTurn(turns);
    if (activeId === lastTimelineActiveId) return;
    lastTimelineActiveId = activeId;
    post({ type: 'timelineActive', docId, activeId });
  }

  function scheduleTimelineActive() {
    if (!timelineReporting) return;
    if (timelineActiveTimer) return;
    timelineActiveTimer = setTimeout(reportTimelineActive, 50);
  }

  function flushTimeline(change) {
    clearTimeout(timelineTimer);
    timelineTimer = null;
    const resolvedChange = mergeTimelineChange(timelinePendingChange, change);
    if (!timelineReporting) {
      timelinePendingChange = resolvedChange;
      timelineDirty = true;
      return;
    }
    timelinePendingChange = null;
    timelineDirty = false;
    const turns = timelineTurns();
    assignTimelineIds(turns);
    const items = turns.map((t) => {
      const role = t.classList.contains('user') ? 'user' : 'assistant';
      return {
        id: t.dataset.tlid || '',
        role,
        preview: timelineTurnPreview(t, role),
        time: t.dataset.time || '',
      };
    });
    const hasMore = !!S.hasOlder;
    const activeId = computeActiveTurn(turns);
    const sig = JSON.stringify([hasMore, items]);
    if (sig === lastTimelineSig && resolvedChange !== 'replace') {
      if (activeId !== lastTimelineActiveId) {
        lastTimelineActiveId = activeId;
        post({ type: 'timelineActive', docId, activeId });
      }
      return;
    }
    lastTimelineSig = sig;
    lastTimelineActiveId = activeId;
    post({ type: 'timeline', docId, items, hasMore, activeId, change: resolvedChange });
  }

  function scheduleTimeline(change = 'update', immediate = false) {
    timelinePendingChange = mergeTimelineChange(timelinePendingChange, change);
    if (!timelineReporting) {
      timelineDirty = true;
      return;
    }
    if (immediate) { flushTimeline(timelinePendingChange); return; }
    if (timelineTimer) return;
    timelineTimer = setTimeout(() => flushTimeline(), 120);
  }

  function resetState() {
    selectedQuotes.clear();
    pendingQuoteJump = null;
    renderQuotes(false);
    log.innerHTML = '';
    segs.clear();
    segWatch.disconnect();
    unsettled = [];
    leftOver = false;
    live.replaceChildren();
    S.tools.clear();
    S.stray.clear();
    bangCards.clear();
    S.perms.clear();
    S.animating.clear();
    S.deferred.clear();
    S.openGroups.clear();
    S.orphans.clear();
    S.agentGroups.clear();
    S.ctxMain = new Ctx(log, true);
    S.interrupted = false;
    S.hasOlder = false;
    S.loadingOlder = false;
    S.pinnedActive = null;
    S.holdUnfollow = null;
    S.suppressAutoOlderUntil = 0;
    clearTimeout(timelineTimer);
    timelineTimer = null;
    clearTimeout(timelineActiveTimer);
    timelineActiveTimer = null;
    timelinePendingChange = null;
    timelineDirty = false;
    lastTimelineSig = '';
    lastTimelineActiveId = null;
    updateJump();
  }

  // ───────────────────────── 點擊：連結、路徑、複製、圖片 ─────────────────────────
  function copyText(text, btn) {
    const done = () => {
      if (!btn) return;
      // 圖示鈕：換成打勾一下；文字鈕：換成「已複製」
      if (btn.classList.contains('icon-btn')) { btn.classList.add('done'); setTimeout(() => btn.classList.remove('done'), 1200); return; }
      btn.textContent = L('已複製'); setTimeout(() => { btn.textContent = L('複製'); }, 1200);
    };
    if (navigator.clipboard && window.isSecureContext) { navigator.clipboard.writeText(text).then(done, () => fallback()); return; }
    fallback();
    function fallback() {
      const ta = document.body.appendChild(el('textarea'));
      ta.value = text; ta.style.position = 'fixed'; ta.style.opacity = '0';
      ta.select();
      try { document.execCommand('copy'); done(); } catch (_) {}
      ta.remove();
    }
  }
  document.addEventListener('click', (e) => {
    const tc = e.target.closest('.turn-copy');
    if (tc) {
      const t = tc.closest('.turn');
      if (t) {
        if (t.classList.contains('user')) {
          const bt = t.querySelector(':scope > .bubble > .bubble-t');
          if (bt) copyText(bt.textContent, tc);
        } else copyText(turnTexts(t).join('\n\n'), tc);
      }
      return;
    }
    const copy = e.target.closest('.copy');
    if (copy) { const c = copy.closest('.code').querySelector('pre'); copyText(c.textContent, copy); return; }
    const a = e.target.closest('a[href]');
    if (a) {
      e.preventDefault();
      const href = a.getAttribute('href');
      if (/^(https?|mailto):/i.test(href)) post({ type: 'openURL', url: href });
      else if (/^#/.test(href)) return;
      else post({ type: 'open', path: absPath(href) });
      return;
    }
    const p = e.target.closest('.path[data-path]');
    if (p) { e.preventDefault(); e.stopPropagation(); post({ type: 'open', path: absPath(p.dataset.path) }); return; }
    const pdfImg = e.target.closest('.md-pdf-img');
    if (pdfImg) {
      e.preventDefault();
      e.stopPropagation();
      const card = pdfImg.closest('.md-pdf');
      const path = card && card.dataset.path;
      if (path) post({ type: 'open', path: absPath(path) });
      return;
    }
    const img = e.target.closest('.imgs img, .md img:not(.md-pdf-img)');
    if (img) {
      lightbox.innerHTML = '';
      lightbox.appendChild(el('img')).src = img.src;
      lightbox.hidden = false;
    }
  });
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && !lightbox.hidden) { lightbox.hidden = true; lightbox.innerHTML = ''; } });

  // ───────────────────────── 啟動 ─────────────────────────
  function boot() {
    document.documentElement.classList.add('hide-thinking');
    buildSkeleton();
    initScroll();
    window.wb = wb;
    post({ type: 'ready', docId });
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot);
  else boot();
})();
