/* 阿斯盾驱动「性能设置」页补丁
 * 官方页面在设备配置读取失败时会整块空白。这里在空白位置画一个等价面板，
 * 直接通过 node-hid 走 CompX 协议读写鼠标，不依赖官方那套失效的数据链。
 * 出错时静默退出，不影响驱动其他功能。
 */
(function () {
  'use strict';
  if (window.__AUSDOM_PERF_PATCH__) return;
  window.__AUSDOM_PERF_PATCH__ = true;

  var VID = 0x3554;
  var CMD = { ONLINE: 0x03, BATTERY: 0x04, WRITE: 0x07, READ: 0x08, VERSION: 0x12 };
  var ADDR = {
    polling: 0x00, lod: 0x08, debounce: 0xa9, sleepTime: 0xad,
    motionSync: 0xab, angleSnap: 0xaf, ripple: 0xb1,
    movingOff: 0xb3, fireMode: 0xb5, fireTime: 0xb7, sensorMode: 0xb9
  };
  var POLLING_CODE = { 125: 0x08, 250: 0x04, 500: 0x02, 1000: 0x01, 2000: 0x10, 4000: 0x20, 8000: 0x40 };
  var POLLING_LIST = [125, 250, 500, 1000, 2000, 4000, 8000];

  var dev = null;
  var panel = null;
  var busy = false;
  var state = {
    online: false, battery: null, mv: null, firmware: '',
    polling: null, lod: null, debounce: null, motionSync: null, ripple: null, angleSnap: null,
    fireMode: null, fireTime: null, sleepTime: null, sensorMode: null, movingOff: null
  };

  var SENSOR_LIST = [[0, 'LP 低功耗'], [1, 'HP 高性能'], [2, 'Corded 有线']];
  var SLEEP_LIST = [[0, '永不休眠'], [1, '1 分钟'], [2, '2 分钟'], [3, '3 分钟'], [5, '5 分钟'], [6, '6 分钟'], [10, '10 分钟'], [15, '15 分钟'], [30, '30 分钟'], [60, '60 分钟']];

  var FIRE_TIME_LIST = [[1, '10 秒'], [3, '30 秒'], [6, '1 分钟'], [12, '2 分钟'], [18, '3 分钟'], [30, '5 分钟'], [60, '10 分钟'], [90, '15 分钟']];

  // ---------- HID 层 ----------
  function hid() {
    return require('node-hid');
  }

  function findPaths() {
    return hid().devices().filter(function (d) {
      return d.vendorId === VID && d.usagePage === 0xff02 && d.usage === 2;
    }).map(function (d) { return d.path; });
  }

  function openDevice() {
    if (dev) { try { dev.close(); } catch (e) { } dev = null; }
    var lib = hid();
    var paths = findPaths();
    if (!paths.length) return false;
    dev = null;
    for (var i = 0; i < paths.length; i++) {
      var cand = null;
      try { cand = new (lib.HID)(paths[i]); } catch (e) { continue; }
      dev = cand;
      var on = cmd(CMD.ONLINE, 0, 0, null, 1);
      if (on && on[6]) return true;
    }
    return !!dev; // 都无回应（多半是休眠），留给上层提示
  }

  function buildFrame(c, addr, len, payload) {
    var f = Buffer.alloc(17);
    f[0] = 0x08; f[1] = c; f[3] = (addr >> 8) & 0xff; f[4] = addr & 0xff; f[5] = len;
    if (payload) { for (var i = 0; i < payload.length; i++) f[6 + i] = payload[i]; }
    var s = 0;
    for (var k = 0; k < 16; k++) s += f[k];
    f[16] = (0x55 - s) & 0xff;
    return f;
  }

  function readOnce(ms) {
    try {
      if (typeof dev.readTimeout === 'function') return dev.readTimeout(ms);
      return dev.readSync();
    } catch (e) {
      return null;
    }
  }

  function cmd(c, addr, len, payload, tries) {
    tries = tries || 3;
    if (!dev) return null;
    for (var t = 0; t < tries; t++) {
      try { dev.write(buildFrame(c, addr, len, payload)); } catch (e) { return null; }
      var deadline = Date.now() + 450;
      while (Date.now() < deadline) {
        var r = readOnce(120);
        if (!r || !r.length) continue;
        var b = Buffer.from(r);
        var base = -1;
        // 带 report id(0x08) 的布局
        if (b.length >= 17 && b[0] === 0x08 && b[1] === c && ((b[3] << 8) | b[4]) === addr) base = 6;
        // hidapi 去掉 report id 的布局
        else if (b.length >= 16 && b[0] === c && ((b[2] << 8) | b[3]) === addr) base = 5;
        if (base > 0) {
          var norm = Buffer.alloc(17);
          norm[0] = 0x08; norm[1] = c;
          for (var i = 0; i < 10; i++) norm[6 + i] = b[base + i] || 0;
          return norm;
        }
      }
    }
    return null;
  }

  function readBytes(addr, n) {
    var out = [];
    while (n > 0) {
      var k = Math.min(10, n);
      var r = cmd(CMD.READ, addr, k, null, 2);
      if (!r) throw new Error('设备无回应，请把鼠标晃一下再试');
      for (var i = 0; i < k; i++) out.push(r[6 + i]);
      addr += k; n -= k;
    }
    return out;
  }

  function writeField(addr, values) {
    var sum = 0;
    for (var i = 0; i < values.length; i++) sum += values[i];
    var payload = values.concat([(0x55 - sum) & 0xff]);
    var r = cmd(CMD.WRITE, addr, payload.length, payload, 3);
    if (!r) throw new Error('写入无应答，请晃动鼠标后重试');
    var back = readBytes(addr, payload.length);
    for (var j = 0; j < payload.length; j++) {
      if (back[j] !== payload[j]) throw new Error('回读校验不一致');
    }
  }

  // ---------- 数据刷新 ----------
  function refresh() {
    if (busy) return;
    busy = true;
    if (panel) {
      var sc = panel.querySelector('#aup-status');
      if (sc) { sc.className = 'aup-status'; sc.textContent = '正在读取…'; }
    }
    try {
      if (!openDevice()) {
        state.online = false;
        renderState('未找到设备');
        return;
      }
      var on = cmd(CMD.ONLINE, 0, 0, null, 2);
      state.online = !!(on && on[6]);
      if (!state.online) {
        renderState('鼠标休眠中');
        return;
      }
      var bat = cmd(CMD.BATTERY, 0, 0, null, 1);
      if (bat && bat[6] <= 100) {
        state.battery = bat[6];
        state.mv = (bat[8] << 8) | bat[9];
      }
      try {
        var ver = cmd(CMD.VERSION, 0, 0, null, 1);
        if (ver) state.firmware = ver.slice(6, 14).toString('hex').toUpperCase();
      } catch (e) { }
      var p = readBytes(ADDR.polling, 1)[0];
      state.polling = { 0x08: 125, 0x04: 250, 0x02: 500, 0x01: 1000, 0x10: 2000, 0x20: 4000, 0x40: 8000 }[p] || null;
      state.lod = readBytes(ADDR.lod, 1)[0];
      state.debounce = readBytes(ADDR.debounce, 1)[0];
      state.motionSync = readBytes(ADDR.motionSync, 1)[0];
      state.ripple = readBytes(ADDR.ripple, 1)[0];
      state.angleSnap = readBytes(ADDR.angleSnap, 1)[0];
      state.fireMode = readBytes(ADDR.fireMode, 1)[0];
      state.fireTime = readBytes(ADDR.fireTime, 1)[0];
      state.sleepTime = readBytes(ADDR.sleepTime, 1)[0];
      state.sensorMode = readBytes(ADDR.sensorMode, 1)[0];
      state.movingOff = readBytes(ADDR.movingOff, 1)[0];
      renderState('');
    } catch (e) {
      renderState(e.message || '读取失败');
    } finally {
      busy = false;
      renderValues();
    }
  }

  // ---------- 界面 ----------
  var CSS = [
    '.aup-root{position:fixed;z-index:2147483000;overflow:auto;font-family:"Microsoft YaHei UI","PingFang SC",sans-serif;color:#e9eaec;background:#101014;}',
    '.aup-root *{box-sizing:border-box;}',
    '.aup-root .aup-head{display:flex;align-items:center;justify-content:space-between;margin-bottom:14px;}',
    '.aup-root .aup-title{font-size:13px;color:#8b8f98;letter-spacing:.5px;}',
    '.aup-root .aup-row{display:grid;grid-template-columns:1fr 1fr;gap:12px;}',
    '.aup-root .aup-card{background:#15171b;border:1px solid #23252b;border-radius:10px;padding:16px 18px;}',
    '.aup-root .aup-name{font-size:15px;font-weight:600;margin-bottom:4px;}',
    '.aup-root .aup-desc{font-size:12px;color:#797d86;line-height:1.6;margin-bottom:14px;}',
    '.aup-root select{width:100%;height:34px;background:#1c1e23;color:#e9eaec;border:1px solid #2c2f36;border-radius:7px;padding:0 10px;font-size:13px;font-family:inherit;outline:none;}',
    '.aup-root select:focus{border-color:#3f7ae0;}',
    '.aup-root .aup-switch{display:flex;align-items:center;justify-content:space-between;}',
    '.aup-root .aup-toggle{width:46px;height:24px;border-radius:12px;background:#2b2e35;border:none;position:relative;cursor:pointer;transition:background .15s;}',
    '.aup-root .aup-toggle.on{background:#2f6bd8;}',
    '.aup-root .aup-toggle i{position:absolute;top:3px;left:3px;width:18px;height:18px;border-radius:50%;background:#fff;transition:left .15s;}',
    '.aup-root .aup-toggle.on i{left:25px;}',
    '.aup-root .aup-foot{display:flex;align-items:center;gap:14px;margin-top:14px;font-size:12px;color:#797d86;}',
    '.aup-root .aup-status{color:#5fb87a;}',
    '.aup-root .aup-status.warn{color:#d19a3d;}',
    '.aup-root .aup-status.err{color:#d15b5b;}',
    '.aup-root button.aup-btn{height:30px;padding:0 14px;border-radius:7px;border:1px solid #2c2f36;background:#1c1e23;color:#c9ccd2;font-size:12px;cursor:pointer;font-family:inherit;}',
    '.aup-root button.aup-btn:hover{border-color:#3f7ae0;color:#fff;}',
    '.aup-root input[type=range]{-webkit-appearance:none;appearance:none;width:100%;height:6px;border-radius:3px;background:#2b2e35;outline:none;cursor:pointer;margin:12px 0 4px;}',
    '.aup-root input[type=range]::-webkit-slider-thumb{-webkit-appearance:none;width:16px;height:16px;border-radius:50%;background:#3f7ae0;border:2px solid #101014;cursor:pointer;}',
    '.aup-root input[type=range]:disabled{opacity:.45;cursor:default;}',
    '.aup-root input[type=color]{cursor:pointer;}',
    '.aup-root .aup-range{display:flex;align-items:center;gap:12px;}',
    '.aup-root .aup-range input{flex:1;min-width:0;}',
    '.aup-root .aup-range span{width:18px;text-align:right;font-size:13px;color:#c9ccd2;font-variant-numeric:tabular-nums;}',
    '.aup-root .aup-badge{display:inline-block;padding:2px 8px;border-radius:6px;background:#1c1e23;border:1px solid #2c2f36;font-size:11px;color:#9aa0aa;margin-right:6px;}',
    '.aup-root::-webkit-scrollbar{width:8px;}',
    '.aup-root::-webkit-scrollbar-thumb{background:#2c2f36;border-radius:4px;}',
    '.aup-root::-webkit-scrollbar-track{background:transparent;}'
  ].join('');

  function styleOnce() {
    if (document.getElementById('aup-style')) return;
    var s = document.createElement('style');
    s.id = 'aup-style';
    s.textContent = CSS;
    document.head.appendChild(s);
  }

  function card(name, desc, inner) {
    return '<div class="aup-card"><div class="aup-name">' + name + '</div><div class="aup-desc">' + desc + '</div>' + inner + '</div>';
  }

  var TIP = '鼠标休眠中：晃一下鼠标，再点右上角「重新读取」';

  function setEnabled(on) {
    if (!panel) return;
    ['#aup-polling', '#aup-sensor', '#aup-lod', '#aup-sleep', '#aup-debounce', '#aup-ms', '#aup-ripple', '#aup-angle', '#aup-fire', '#aup-firetime', '#aup-moving'].forEach(function (s) {
      var el = panel.querySelector(s);
      if (el) el.disabled = !on;
    });
    panel.style.opacity = '1';
    var wrap = panel.querySelectorAll('.aup-card');
    for (var i = 0; i < wrap.length; i++) wrap[i].style.opacity = on ? '1' : '.55';
  }

  function build() {
    styleOnce();
    var el = document.createElement('div');
    el.id = 'aup';
    el.className = 'aup-root';
    el.innerHTML = [
      '<div class="aup-head"><div class="aup-title">性能设置</div>',
      '<button class="aup-btn" id="aup-refresh">重新读取</button></div>',
      '<div class="aup-row">',
      card('轮询率', '设置鼠标与电脑的通信频率。回报率越高操控越跟手，但对 CPU 与无线环境要求也更高。',
        '<select id="aup-polling" disabled><option value="" disabled selected>未读取</option>' + POLLING_LIST.map(function (v) {
          return '<option value="' + v + '">' + v + ' Hz</option>';
        }).join('') + '</select>'),
      card('传感器模式', '无线时的功耗与响应档位。LP 最省电，HP 响应更快更耗电；回报告过 1000Hz 时设备会强制切到 Corded 有线模式。',
        '<select id="aup-sensor" disabled><option value="" disabled selected>未读取</option>' + SENSOR_LIST.map(function (p) {
          return '<option value="' + p[0] + '">' + p[1] + '</option>';
        }).join('') + '</select>'),
      card('LOD 静默高度', '鼠标离开桌面后仍能识别移动的高度，越低越利于抬鼠操作。',
        '<select id="aup-lod" disabled><option value="" disabled selected>未读取</option><option value="0">1 mm</option><option value="1">2 mm</option></select>'),
      card('休眠时间', '鼠标静止指定时间后进入休眠以降低功耗。有线时这项基本不起作用。',
        '<select id="aup-sleep" disabled><option value="" disabled selected>未读取</option>' + SLEEP_LIST.map(function (p) {
          return '<option value="' + p[0] + '">' + p[1] + '</option>';
        }).join('') + '</select>'),
      card('火力全开', '传感器进入最高性能模式：20000 FPS 采样、传感器 LED 高亮。开启后耗电和发热都会明显上升，按设定时间自动退出。',
        '<div class="aup-switch"><span class="aup-desc" style="margin:0">Sensor Boost</span><button class="aup-toggle" id="aup-fire" disabled><i></i></button></div>' +
        '<select id="aup-firetime" style="margin-top:12px" disabled><option value="" disabled selected>未读取</option>' + FIRE_TIME_LIST.map(function (p) {
          return '<option value="' + p[0] + '">持续 ' + p[1] + '</option>';
        }).join('') + '</select>'),
      card('移动时关灯', '鼠标移动时暂时熄灯，静止后恢复，适合想省电又不想彻底关灯效的情况。',
        '<div class="aup-switch"><span class="aup-desc" style="margin:0">Light Off While Moving</span><button class="aup-toggle" id="aup-moving" disabled><i></i></button></div>'),
      card('轨迹同步', '让传感器采样与回报节奏对齐，移动轨迹更连续。',
        '<div class="aup-switch"><span class="aup-desc" style="margin:0">Motion Sync</span><button class="aup-toggle" id="aup-ms" disabled><i></i></button></div>'),
      card('偏移修正', '开启后自动平滑小幅抖动，画面更稳，但会略微削弱原始手感。',
        '<div class="aup-switch"><span class="aup-desc" style="margin:0">Ripple Control</span><button class="aup-toggle" id="aup-ripple" disabled><i></i></button></div>'),
      card('角度吸附', '把接近水平的移动锁定为直线，适合画线与甩枪。',
        '<div class="aup-switch"><span class="aup-desc" style="margin:0">Angle Snap</span><button class="aup-toggle" id="aup-angle" disabled><i></i></button></div>'),
      card('按键去抖', '按键触发后的等待时间，数值越大越不容易连点，越小触发越干脆。',
        '<select id="aup-debounce" disabled><option value="" disabled selected>未读取</option>' + Array.from({ length: 16 }, function (_, i) {
          return '<option value="' + i + '">' + i + ' ms</option>';
        }).join('') + '</select>'),
      '</div>',
      '<div class="aup-foot"><span class="aup-status" id="aup-status">正在连接鼠标…</span>',
      '<span id="aup-info"></span></div>'
    ].join('');
    document.body.appendChild(el);
    panel = el;

    el.querySelector('#aup-refresh').addEventListener('click', function () { refresh(); });
    el.querySelector('#aup-polling').addEventListener('change', function (e) {
      apply('轮询率', ADDR.polling, [POLLING_CODE[+e.target.value]]);
    });
    el.querySelector('#aup-lod').addEventListener('change', function (e) {
      apply('LOD', ADDR.lod, [+e.target.value]);
    });
    el.querySelector('#aup-debounce').addEventListener('change', function (e) {
      apply('去抖', ADDR.debounce, [+e.target.value]);
    });
    el.querySelector('#aup-sensor').addEventListener('change', function (e) {
      apply('传感器模式', ADDR.sensorMode, [+e.target.value]);
    });
    el.querySelector('#aup-sleep').addEventListener('change', function (e) {
      apply('休眠时间', ADDR.sleepTime, [+e.target.value]);
    });
    bindToggle('#aup-ms', 'motionSync', ADDR.motionSync);
    bindToggle('#aup-ripple', 'ripple', ADDR.ripple);
    bindToggle('#aup-angle', 'angleSnap', ADDR.angleSnap);
    bindToggle('#aup-fire', 'fireMode', ADDR.fireMode);
    bindToggle('#aup-moving', 'movingOff', ADDR.movingOff);
    el.querySelector('#aup-firetime').addEventListener('change', function (e) {
      apply('火力全开时长', ADDR.fireTime, [+e.target.value]);
    });

    refresh();
  }

  function bindToggle(sel, key, addr) {
    panel.querySelector(sel).addEventListener('click', function () {
      var next = state[key] ? 0 : 1;
      apply(key, addr, [next]);
    });
  }

  function apply(label, addr, values) {
    var st = panel && panel.querySelector('#aup-status');
    try {
      if (!dev && !openDevice()) throw new Error('未找到设备');
      writeField(addr, values);
      if (st) { st.className = 'aup-status'; st.textContent = label + ' 已写入'; }
      setTimeout(refresh, 250);
    } catch (e) {
      if (st) { st.className = 'aup-status err'; st.textContent = e.message || '写入失败'; }
      renderValues();
    }
  }

  function renderState(msg) {
    if (!panel) return;
    var st = panel.querySelector('#aup-status');
    if (!st) return;
    if (msg) {
      st.className = 'aup-status ' + (msg.indexOf('休眠') >= 0 ? 'warn' : 'err');
      st.textContent = msg.indexOf('休眠') >= 0 ? TIP : msg;
      setEnabled(false);
    } else {
      st.className = 'aup-status';
      st.textContent = '已连接';
      setEnabled(true);
    }
    var info = panel.querySelector('#aup-info');
    if (info) {
      var bits = [];
      if (state.battery != null) bits.push('<span class="aup-badge">电量 ' + state.battery + '%</span>');
      if (state.mv) bits.push('<span class="aup-badge">' + state.mv + ' mV</span>');
      if (state.firmware) bits.push('<span class="aup-badge">固件 ' + state.firmware.slice(0, 8) + '</span>');
      info.innerHTML = bits.join('');
    }
  }

  function renderValues() {
    if (!panel) return;
    var p = panel.querySelector('#aup-polling');
    if (p && state.polling) p.value = String(state.polling);
    var l = panel.querySelector('#aup-lod');
    if (l && state.lod != null) l.value = String(state.lod ? 1 : 0);
    var d = panel.querySelector('#aup-debounce');
    if (d && state.debounce != null) d.value = String(state.debounce);
    var ft = panel.querySelector('#aup-firetime');
    if (ft && state.fireTime != null) ft.value = String(state.fireTime);
    var sn = panel.querySelector('#aup-sensor');
    if (sn && state.sensorMode != null) sn.value = String(state.sensorMode);
    var sl = panel.querySelector('#aup-sleep');
    if (sl && state.sleepTime != null) sl.value = String(state.sleepTime);
    [['#aup-ms', 'motionSync'], ['#aup-ripple', 'ripple'], ['#aup-angle', 'angleSnap'], ['#aup-fire', 'fireMode'], ['#aup-moving', 'movingOff']].forEach(function (pair) {
      var b = panel.querySelector(pair[0]);
      if (b) b.classList.toggle('on', !!state[pair[1]]);
    });
  }

  // ---------- 定位与挂载 ----------
  function findPerfTitle() {
    var nodes = document.querySelectorAll('#app h1, #app h2, #app h3, #app div, #app span');
    for (var i = 0; i < nodes.length; i++) {
      var el = nodes[i];
      if (el.children.length) continue;
      var t = (el.textContent || '').trim();
      if (t === '性能设置' || t === 'Performance') return el;
    }
    return null;
  }

  function hasCards(title) {
    var tr = title.getBoundingClientRect();
    var cards = document.querySelectorAll('#app .n-card');
    for (var i = 0; i < cards.length; i++) {
      var r = cards[i].getBoundingClientRect();
      if (r.top >= tr.top && r.width > 300 && r.height > 50 && r.height < window.innerHeight * 0.95) return true;
    }
    return false;
  }

  function mountIfNeeded() {
    var title = findPerfTitle();
    if (!title) {
      if (panel) { panel.remove(); panel = null; }
      return;
    }
    // 只处理鼠标设备页（有板载配置下拉），避免误伤键盘的性能设置页
    if (!panel && document.body.innerText.indexOf('板载配置') < 0) return;
    if (!panel && hasCards(title)) return; // 官方已渲染出卡片，保持原样
    var r = title.getBoundingClientRect();
    if (!panel) build();
    if (!panel) return;
    panel.style.display = 'block';
    panel.style.left = Math.round(r.left) + 'px';
    panel.style.top = Math.round(r.bottom + 18) + 'px';
    panel.style.width = Math.round(window.innerWidth - r.left - 40) + 'px';
    panel.style.height = Math.max(320, Math.round(window.innerHeight - r.bottom - 48)) + 'px';
  }

  function loop() {
    window.__aupTick = (window.__aupTick || 0) + 1;
    try {
      mountIfNeeded();
    } catch (e) {
      window.__aupLog = (window.__aupLog || []).concat([String(e && e.message)]);
      if (window.__aupLog.length > 40) window.__aupLog = window.__aupLog.slice(-40);
    }
  }

  window.addEventListener('resize', function () {
    if (panel) { try { mountIfNeeded(); } catch (e) { } }
  });

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', start);
  } else {
    start();
  }

  function start() {
    setInterval(loop, 900);
    try {
      var pending = null;
      var mo = new MutationObserver(function () {
        if (pending) return;
        pending = setTimeout(function () { pending = null; loop(); }, 120);
      });
      mo.observe(document.body, { childList: true, subtree: true });
    } catch (e) { }
  }
})();