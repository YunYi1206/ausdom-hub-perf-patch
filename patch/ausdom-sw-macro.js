/* 阿斯盾 G03 V2 Pro 软件宏补丁（宏功能重构）
 *
 * 背景：G03 V2 Pro 固件执行宏时只认键盘按键，宏里的鼠标按键（左键/右键/中键等）
 *       发不出去 → 官方板载“鼠标连点”类宏在硬件上无效。
 *
 * 方案：把宏搬到电脑端回放（软件宏）：
 *   1. 在驱动里给某个键绑宏时，不再让固件把该键当成“宏”，而是写成「组合键」：
 *      键位 0..5 → Ctrl+Alt+F5 .. Ctrl+Alt+F10（这组组合键系统/浏览器/游戏基本不占用）。
 *      同时把「键位 → 宏名」记进 localStorage(ASM_SW_MACRO_BINDS)。
 *   2. 本脚本每 8ms 用 GetAsyncKeyState 轮询这 6 个组合键，按下就在电脑端按宏内容回放：
 *      鼠标按键走 mouse_event（左/右/中/后退/前进），键盘按键走 keybd_event（扫描码表），
 *      延迟、启动方式（按住循环 / 任意键停 / 再按一次停 / 循环 N 次）都按宏里保存的 loop_number 执行。
 *   3. 宏内容始终从驱动的宏列表（localStorage）现取，所以在驱动里改宏内容后立即生效，不用重新绑定。
 *
 * 出错时静默降级，不影响驱动其他功能。
 */
(function () {
  'use strict';
  if (window.__AUSDOM_SW_MACRO__) return;
  window.__AUSDOM_SW_MACRO__ = true;

  var TAG = '[swmacro]';
  var LOG = function () {
    try { console.log.apply(console, [TAG].concat(Array.prototype.slice.call(arguments))); } catch (e) {}
  };

  // ---------- 键位 → 固件触发的组合键 ----------
  // 顺序与固件键位索引一致：0 左键 1 右键 2 中键 3 侧键(后退) 4 侧键(前进) 5 DPI键
  var SLOTS = [
    { name: 'F5', vk: 0x74 },
    { name: 'F6', vk: 0x75 },
    { name: 'F7', vk: 0x76 },
    { name: 'F8', vk: 0x77 },
    { name: 'F9', vk: 0x78 },
    { name: 'F10', vk: 0x79 }
  ];
  var BIND_KEY = 'ASM_SW_MACRO_BINDS';

  // ---------- koffi / user32 ----------
  var GetAsyncKeyState, keybd_event, mouse_event;
  try {
    var koffi = require('koffi');
    var user32 = koffi.load('user32.dll');
    GetAsyncKeyState = user32.func('short __stdcall GetAsyncKeyState(int vKey)');
    keybd_event = user32.func('void __stdcall keybd_event(uint8_t bVk, uint8_t bScan, uint32_t dwFlags, uintptr_t dwExtraInfo)');
    mouse_event = user32.func('void __stdcall mouse_event(uint32_t dwFlags, uint32_t dx, uint32_t dy, uint32_t dwData, uintptr_t dwExtraInfo)');
  } catch (e) {
    console.warn(TAG, 'koffi 初始化失败，软件宏不可用：', e && e.message);
    return;
  }

  // ---------- 键盘用法(USB HID usage) → PS/2 扫描码 ----------
  // 值为 [扫描码, 是否扩展键(0xE0 前缀)]
  var SCAN = {
    0x04: [0x1E], 0x05: [0x30], 0x06: [0x2E], 0x07: [0x20], 0x08: [0x12], 0x09: [0x21],
    0x0A: [0x22], 0x0B: [0x23], 0x0C: [0x17], 0x0D: [0x24], 0x0E: [0x25], 0x0F: [0x26],
    0x10: [0x32], 0x11: [0x31], 0x12: [0x18], 0x13: [0x19], 0x14: [0x10], 0x15: [0x13],
    0x16: [0x1F], 0x17: [0x14], 0x18: [0x16], 0x19: [0x2F], 0x1A: [0x11], 0x1B: [0x2D],
    0x1C: [0x15], 0x1D: [0x2C],
    0x1E: [0x02], 0x1F: [0x03], 0x20: [0x04], 0x21: [0x05], 0x22: [0x06], 0x23: [0x07],
    0x24: [0x08], 0x25: [0x09], 0x26: [0x0A], 0x27: [0x0B],
    0x28: [0x1C], 0x29: [0x01], 0x2A: [0x0E], 0x2B: [0x0F], 0x2C: [0x39],
    0x2D: [0x0C], 0x2E: [0x0D], 0x2F: [0x1A], 0x30: [0x1B], 0x31: [0x2B],
    0x33: [0x27], 0x34: [0x28], 0x35: [0x29], 0x36: [0x33], 0x37: [0x34], 0x38: [0x35],
    0x39: [0x3A],
    0x3A: [0x3B], 0x3B: [0x3C], 0x3C: [0x3D], 0x3D: [0x3E], 0x3E: [0x3F], 0x3F: [0x40],
    0x40: [0x41], 0x41: [0x42], 0x42: [0x43], 0x43: [0x44], 0x44: [0x57], 0x45: [0x58],
    0x46: [0x37, 1], 0x47: [0x46], 0x49: [0x52, 1], 0x4A: [0x47, 1], 0x4B: [0x49, 1],
    0x4C: [0x53, 1], 0x4D: [0x4F, 1], 0x4E: [0x51, 1],
    0x4F: [0x4D, 1], 0x50: [0x4B, 1], 0x51: [0x50, 1], 0x52: [0x48, 1],
    0x53: [0x45], 0x54: [0x35, 1], 0x55: [0x37], 0x56: [0x4A], 0x57: [0x4E],
    0x58: [0x1C, 1],
    0x59: [0x4F], 0x5A: [0x50], 0x5B: [0x51], 0x5C: [0x4B], 0x5D: [0x4C], 0x5E: [0x4D],
    0x5F: [0x47], 0x60: [0x48], 0x61: [0x49], 0x62: [0x52], 0x63: [0x53],
    0x65: [0x5D, 1],
    0xE0: [0x1D], 0xE1: [0x2A], 0xE2: [0x38], 0xE3: [0x5B, 1],
    0xE4: [0x1D, 1], 0xE5: [0x36], 0xE6: [0x38, 1], 0xE7: [0x5C, 1]
  };

  var KVK = 0x0008, KUP = 0x0002, KEXT = 0x0001;
  var MLEFT_D = 0x0002, MLEFT_U = 0x0004, MRIGHT_D = 0x0008, MRIGHT_U = 0x0010;
  var MMID_D = 0x0020, MMID_U = 0x0040, MX_D = 0x0080, MX_U = 0x0100;

  // ---------- 存储 ----------
  function loadBinds() {
    try { return JSON.parse(localStorage.getItem(BIND_KEY) || '{}') || {}; } catch (e) { return {}; }
  }
  function saveBinds(b) {
    try { localStorage.setItem(BIND_KEY, JSON.stringify(b)); } catch (e) {}
  }
  function loadMacros() {
    var keys = ['JUXING_MOUSE_DEVICES', 'COMPX_MOUSE_DEVICES'];
    for (var i = 0; i < keys.length; i++) {
      try {
        var raw = localStorage.getItem(keys[i]);
        if (!raw) continue;
        var d = JSON.parse(raw);
        if (d && Array.isArray(d.macro) && d.macro.length) return d.macro;
      } catch (e) {}
    }
    return [];
  }
  function findMacro(name) {
    var list = loadMacros();
    for (var i = 0; i < list.length; i++) {
      if (list[i] && list[i].name === name) return list[i];
    }
    return null;
  }

  // ---------- 给打包页面的钩子 ----------
  // 绑定记录（localStorage ASM_SW_MACRO_BINDS，键位 → 值）约定：
  //   宏名字符串：最近一次是在「录制宏」列表点了某个宏绑上去的 → 标签显示宏名
  //   空字符串 ''：最近一次是在「特殊 → 组合键」点了保存并选择绑的组合键 → 标签显示「组合键」
  //   没有这个键位：没记录过（新设备/记录被清），连接设备时用固件里的宏名补一次
  // 绑宏时由补丁后的 re() 调用：记下 键位→宏名，并返回要写进固件的组合键数组
  window.__ASM_HOTKEY__ = function (keyIdx, macro) {
    var i = Number(keyIdx);
    if (!(i >= 0 && i < SLOTS.length) || !macro || !macro.name) return null;
    var b = loadBinds();
    b[i] = macro.name;
    saveBinds(b);
    return ['LCtrl', 'LAlt', SLOTS[i].name];
  };
  // 在「特殊 → 组合键」点「保存并选择」时由补丁后的保存函数调用（写固件成功后）：
  // 这个键最近一次手动绑的是普通组合键 → 清掉宏绑定（标成 ''），标签回到官方的「组合键」，
  // 按这个键也不再触发软件宏（哪怕组合键刚好也是 Ctrl+Alt+F5..F10）
  window.__ASM_SHORTCUT_SAVED__ = function (keyIdx) {
    var i = Number(keyIdx);
    if (!(i >= 0 && i < SLOTS.length)) return;
    var b = loadBinds();
    b[i] = '';
    saveBinds(b);
  };
  // 录制宏列表的 ✓ 用：最近一次手动绑的组合键，不显示宏的勾
  window.__ASM_MACRO_HIDDEN__ = function (keyIdx) {
    var i = Number(keyIdx);
    if (!(i >= 0 && i < SLOTS.length)) return false;
    return loadBinds()[i] === '';
  };
  // 固件里该键位当前的组合键，是否还是我们写进去的哨兵组合键「Ctrl+Alt+F5..F10」
  // shortCutKey[i].contexts：修饰键 {type:0,value}（1=Ctrl 2=Shift 4=Alt 8=Win），
  // 主键 {type:1,value}（在驱动的键表里 F5..F10 = 62..67）
  function isSentinelShortcut(i, sc) {
    try {
      if (!sc || sc.isMedia || !sc.contexts || sc.contexts.length !== 3) return false;
      var mods = [], mainCnt = 0, mainVal = -1;
      for (var k = 0; k < sc.contexts.length; k++) {
        var c = sc.contexts[k] || {};
        if (c.type === 0) mods.push(Number(c.value));
        else if (c.type === 1) { mainCnt++; mainVal = Number(c.value); }
      }
      mods.sort(function (x, y) { return x - y; });
      return mods.length === 2 && mods[0] === 1 && mods[1] === 4 && mainCnt === 1 && mainVal === 62 + i;
    } catch (e) { return false; }
  }
  // 键位标签用：最近一次是绑宏、且该键当前确实还是软件宏的哨兵组合键时才显示宏名；
  // 最近一次是在「组合键」面板手动保存的组合键（记录为 ''），或用户把它改成了别的组合键
  // （比如 Ctrl+Shift+Alt+Win+V），就不显示宏名，标签回到官方的「组合键」。
  // 注意：这里只读不改！绑宏时是「先写键功能、再写组合键」两次异步写入，中间会渲染一次，
  // 那一刻键功能已经是组合键、组合键数据还是旧的，如果在这里删绑定就会把刚写进去的宏绑定误删。
  // 第三个参数 fwMacro 是固件里该键位存的宏对象（macros[keyIdx]，name 即宏名）：
  // 本地绑定记录如果丢了（被旧版补丁误删），就用固件里的宏名把绑定补回来。
  window.__ASM_MACRO_LABEL__ = function (keyIdx, sc, fwMacro) {
    var i = Number(keyIdx);
    if (!(i >= 0 && i < SLOTS.length)) return null;
    var b = loadBinds();
    var raw = b[i];
    if (raw === '') return null; // 最近一次是手动保存的组合键 → 显示「组合键」
    var n = typeof raw === 'string' ? raw : '';
    if (sc !== undefined && sc !== null) {
      if (!isSentinelShortcut(i, sc)) return null;
      var fw = fwMacro && fwMacro.name ? String(fwMacro.name) : '';
      if (!n && fw) { b[i] = fw; saveBinds(b); n = fw; }
    }
    return n || null;
  };

  // ---------- 回放 ----------
  var running = {}; // slot -> go

  function sleep(ms) { return new Promise(function (r) { setTimeout(r, ms); }); }

  function sendKeyEvt(go, state, usage) {
    var m = SCAN[usage];
    if (!m) return;
    var down = state === 'down';
    if (down) go.keys[usage] = true; else delete go.keys[usage];
    var flags = KVK | (m[1] ? KEXT : 0) | (down ? 0 : KUP);
    try { keybd_event(0, m[0], flags, 0); } catch (e) {}
  }

  function sendMouseEvt(go, state, btn) {
    var down = state === 'down';
    var d, u, data = 0;
    if (btn === 1) { d = MLEFT_D; u = MLEFT_U; }
    else if (btn === 2) { d = MRIGHT_D; u = MRIGHT_U; }
    else if (btn === 4) { d = MMID_D; u = MMID_U; }
    else if (btn === 8) { d = MX_D; u = MX_U; data = 1; }
    else if (btn === 16) { d = MX_D; u = MX_U; data = 2; }
    else return;
    if (down) go.mouse[btn] = true; else delete go.mouse[btn];
    try { mouse_event(down ? d : u, 0, 0, data, 0); } catch (e) {}
  }

  function releaseAll(go) {
    var k, m;
    for (k in go.keys) { m = SCAN[k]; try { keybd_event(0, m[0], KVK | (m[1] ? KEXT : 0) | KUP, 0); } catch (e) {} }
    for (k in go.mouse) {
      var btn = Number(k);
      if (btn === 1) mouse_event(MLEFT_U, 0, 0, 0, 0);
      else if (btn === 2) mouse_event(MRIGHT_U, 0, 0, 0, 0);
      else if (btn === 4) mouse_event(MMID_U, 0, 0, 0, 0);
      else if (btn === 8) mouse_event(MX_U, 0, 0, 1, 0);
      else if (btn === 16) mouse_event(MX_U, 0, 0, 2, 0);
    }
    go.keys = {}; go.mouse = {};
  }

  function playSeq(list, go, reps, slot, cond) {
    (async function () {
      try {
        var times = 0;
        while (!go.stop) {
          for (var k = 0; k < list.length; k++) {
            if (go.stop) break;
            var it = list[k];
            if (!it) continue;
            if (it.type === 'mouse') {
              // 驱动里鼠标项的 id 才是真实按键：1 左键 2 右键 3 中键 4 后退 5 前进
              // （官方录制会把 buffer[1] 强制改成 4，buffer[0] 固定为 1，所以不能看 buffer[0]）
              var id = Number(it.id);
              var btn = id >= 1 && id <= 5 ? [1, 2, 4, 8, 16][id - 1] : (Number(it.buffer && it.buffer[0]) || 0);
              sendMouseEvt(go, it.state, btn);
            }
            else if (it.type === 'keyboard') sendKeyEvt(go, it.state, Number(it.buffer && it.buffer[0]) || 0);
            var d = Number(it.delay) || 0;
            if (d > 0) await sleep(d);
          }
          times++;
          if (reps > 0 && times >= reps) break;
          if (cond && cond()) break;
          await sleep(1);
        }
      } catch (e) {
        console.warn(TAG, '回放出错', e);
      } finally {
        releaseAll(go);
        if (slot != null && running[slot] === go) delete running[slot];
      }
    })();
  }

  function modDown() {
    var c = (GetAsyncKeyState(0xA2) & 0x8000) || (GetAsyncKeyState(0xA3) & 0x8000);
    if (!c) return false;
    var a = (GetAsyncKeyState(0xA4) & 0x8000) || (GetAsyncKeyState(0xA5) & 0x8000);
    return !!a;
  }
  function slotDown(i) {
    return !!(GetAsyncKeyState(SLOTS[i].vk) & 0x8000);
  }
  function anyOtherKeyDown() {
    for (var vk = 8; vk < 255; vk++) {
      if (vk === 0x11 || vk === 0x12 || vk === 0xA2 || vk === 0xA3 || vk === 0xA4 || vk === 0xA5) continue;
      if (vk >= 0x74 && vk <= 0x79) continue; // F5..F10 是触发组合键本身
      if (GetAsyncKeyState(vk) & 0x8000) return true;
    }
    return false;
  }

  function onPress(i) {
    var mname = loadBinds()[i];
    if (!mname) return;
    LOG('触发键位', i, '→ 宏', mname);

    if (running[i]) {
      // 正在跑：再按一次（或“循环到此键按下”模式的停止）→ 停
      running[i].stop = true;
      return;
    }
    var m = findMacro(mname);
    if (!m || !m.list || !m.list.length) { LOG('找不到宏内容：', mname); return; }

    var ln = Number(m.loop_number);
    var go = { stop: false, keys: {}, mouse: {} };
    running[i] = go;

    if (ln === 254) {
      // 按住循环
      playSeq(m.list, go, -1, i, function () { return !slotDown(i); });
    } else if (ln === 255) {
      // 循环到任意键按下
      playSeq(m.list, go, -1, i, function () { return anyOtherKeyDown(); });
    } else if (ln === 253) {
      // 循环到此键按下（开关式：再按一次停）
      playSeq(m.list, go, -1, i, function () { return go.stop; });
    } else {
      // 循环 N 次
      var n = Math.max(1, Math.min(250, ln || 1));
      playSeq(m.list, go, n, i, null);
    }
  }

  // ---------- 轮询 ----------
  var prev = [];
  for (var _i = 0; _i < SLOTS.length; _i++) prev.push(false);

  function tick() {
    try {
      var md = modDown();
      for (var i = 0; i < SLOTS.length; i++) {
        var d = md && slotDown(i);
        if (d && !prev[i]) onPress(i);
        prev[i] = d;
      }
    } catch (e) {}
    setTimeout(tick, 8);
  }
  setTimeout(tick, 500);

  // 调试/自检接口
  window.__ASM_SWMACRO_DEBUG__ = {
    binds: loadBinds,
    macros: loadMacros,
    play: function (name) {
      var m = findMacro(name);
      if (!m) return 'not found: ' + name;
      var go = { stop: false, keys: {}, mouse: {} };
      var ln = Number(m.loop_number);
      var reps = ln === 254 || ln === 255 || ln === 253 ? 1 : Math.max(1, Math.min(250, ln || 1));
      playSeq(m.list, go, reps, null, null);
      return m;
    }
  };
  LOG('软件宏已加载');
})();