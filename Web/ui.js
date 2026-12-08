// Status UI (design 3.3): banners, toggles, stats, take-control confirm, and the string tables.
// English by default; zh-CN when navigator.language asks for Chinese. The string tables and
// bannersFor() are pure and tested under Node; class UI binds them to index.html.

export const STRINGS = {
  en: {
    'title': 'Keyhole',
    'status.connecting': 'Connecting…',
    'status.live': 'Connected',
    'status.reconnecting': 'Connection lost. Reconnecting…',
    'status.retry_in': 'Connection lost. Retrying in {s} s…',
    'status.too_many': 'Too many browsers are connected. Retrying in {s} s…',
    'status.ended': 'Session ended. Opening the sign-in page…',
    'status.version': 'This page is out of date. Reload it to continue.',
    'status.shutdown': 'Keyhole on the Mac has stopped. Waiting for it to come back…',

    'badge.h264': 'H.264',
    'badge.jpeg': 'JPEG',
    'badge.view_only': 'View only',
    'badge.controller': 'In control',
    'badge.viewer': 'Watching',

    'btn.fit': 'Fit',
    'btn.actual': '1:1',
    'btn.logout': 'Sign out',
    'btn.take': 'Take control',
    'btn.release': 'Release control',
    'btn.restore': 'Restore',
    'btn.reload': 'Reload',
    'btn.paste_local': 'Paste: this PC',
    'btn.paste_mac': 'Paste: the Mac',
    'btn.mode_background': 'Mode: background',
    'btn.mode_takeover': 'Mode: takeover',
    'btn.cancel': 'Cancel',

    'tip.fit': 'Scale the picture to fit this window',
    'tip.actual': 'One CSS pixel per Mac point',
    'tip.paste': 'Choose whose clipboard Ctrl/Cmd+V pastes',
    'tip.mode': 'Background keeps the Mac cursor still; takeover moves the real cursor',

    'placeholder.waiting': 'Waiting for the first picture…',
    'placeholder.noscript': 'Keyhole needs JavaScript to show the app.',

    'banner.cleartext': 'Unencrypted connection: anyone on this network path can watch and modify this session.',
    'banner.perm_capture': 'Screen permission needs re-approval on the Mac.',
    'banner.perm_input': 'Keyhole has no input permission on the Mac. You can only watch.',
    'banner.session_locked': 'The Mac is locked. Video and input are stopped.',
    'banner.session_off_console': 'The Mac has switched to another user. Video and input are stopped.',
    'banner.session_display_asleep': 'The Mac display is asleep. Input is off.',
    'banner.session_unavailable': 'The Mac is not available right now.',
    'banner.target_not_running': 'App is not running on the Mac.',
    'banner.target_hidden': 'App is hidden.',
    'banner.target_no_window': 'No visible window.',
    'banner.capture_starting': 'Starting the video…',
    'banner.capture_failed': 'Screen capture failed on the Mac. Keyhole keeps retrying.',
    'banner.input_view_only': 'This server is view only.',
    'banner.input_paused': 'Input is paused on the Mac.',
    'banner.input_no_permission': 'Input is off: Keyhole lacks the Accessibility permission on the Mac.',
    'banner.input_no_panel_guard': 'Input is off: the file-panel guard is unavailable for this app.',
    'banner.input_cleartext_view_only': 'View only: input is disabled on unencrypted connections.',
    'banner.not_controller': 'You are watching. Take control to send input.',
    'banner.masked': 'Part of the picture is hidden: a blocked window is open on the Mac.',
    'banner.jpeg_fallback': 'Video decoding failed in this browser; switched to JPEG.',

    'dialog.take_title': 'Take control?',
    'dialog.take_body': 'The browser that is in control now will be switched to watching.',

    'stats.fps': '{n} fps',
    'stats.kbps': '{n} kbit/s',
    'stats.mbps': '{n} Mbit/s',
    'stats.latency': '{n} ms',

    'note.policy_chord': 'That shortcut is not allowed.',
    'note.policy_key': 'That key is not allowed.',
    'note.outside_target': 'That point is outside the app.',
    'note.blocked_window': 'Input is blocked for this window. Press Esc to close it.',
    'note.right_click_off': 'Right click is turned off.',
    'note.not_controller': 'You are not in control.',
    'note.view_only': 'This server is view only.',
    'note.locked': 'The Mac is locked.',
    'note.no_permission': 'Keyhole has no input permission on the Mac.',
    'note.stale_geom': 'The window changed. Try again.',
    'note.local_user_active': 'Someone is using the Mac right now.',
    'note.busy': 'The Mac is busy right now.',
    'note.newline_removed': 'Line breaks and tabs were removed from the text.',
    'note.text_rejected': 'That text cannot be sent.',
    'note.drag_unsupported': 'Dragging is not supported for this app.',
    'note.side_effect': 'An input method was turned off because it disturbed the Mac.',
    'note.rate': 'Too fast: some input was dropped.',
    'note.input_overflow': 'Input queue is full: some input was dropped.',
    'note.secure_input': 'A password field on the Mac is blocking this.',
    'note.control_taken': 'Another browser took control.',
    'note.unknown': 'Input was not delivered ({why}).',
    'app.attention': 'New activity on the Mac.',

    'hint.copy_off': 'Copy and cut are turned off; the Mac clipboard is not shared.',
    'hint.right_click_off': 'Right click is turned off.',
    'hint.text_truncated': 'The text was too long and was cut.',
  },
  'zh-CN': {
    'title': 'Keyhole',
    'status.connecting': '正在连接…',
    'status.live': '已连接',
    'status.reconnecting': '连接已断开，正在重连…',
    'status.retry_in': '连接已断开，{s} 秒后重试…',
    'status.too_many': '连接的浏览器过多，{s} 秒后重试…',
    'status.ended': '会话已结束，正在打开登录页…',
    'status.version': '此页面版本过旧，请重新加载。',
    'status.shutdown': 'Mac 上的 Keyhole 已停止，等待其恢复…',

    'badge.h264': 'H.264',
    'badge.jpeg': 'JPEG',
    'badge.view_only': '仅查看',
    'badge.controller': '控制中',
    'badge.viewer': '观看中',

    'btn.fit': '适应窗口',
    'btn.actual': '1:1',
    'btn.logout': '退出登录',
    'btn.take': '接管控制',
    'btn.release': '放弃控制',
    'btn.restore': '恢复窗口',
    'btn.reload': '重新加载',
    'btn.paste_local': '粘贴：本机剪贴板',
    'btn.paste_mac': '粘贴：Mac 剪贴板',
    'btn.mode_background': '模式：后台',
    'btn.mode_takeover': '模式：接管',
    'btn.cancel': '取消',

    'tip.fit': '缩放画面以适应此窗口',
    'tip.actual': '每个 Mac 点对应一个 CSS 像素',
    'tip.paste': '选择 Ctrl/Cmd+V 粘贴哪一方的剪贴板',
    'tip.mode': '后台模式不移动 Mac 光标；接管模式会移动真实光标',

    'placeholder.waiting': '正在等待第一帧画面…',
    'placeholder.noscript': 'Keyhole 需要 JavaScript 才能显示应用。',

    'banner.cleartext': '连接未加密：此网络路径上的任何人都可以查看并篡改本次会话。',
    'banner.perm_capture': '需要在 Mac 上重新批准屏幕录制权限。',
    'banner.perm_input': 'Keyhole 在 Mac 上没有输入权限，只能观看。',
    'banner.session_locked': 'Mac 已锁定，画面和输入已停止。',
    'banner.session_off_console': 'Mac 已切换到其他用户，画面和输入已停止。',
    'banner.session_display_asleep': 'Mac 显示器已休眠，输入已关闭。',
    'banner.session_unavailable': 'Mac 目前不可用。',
    'banner.target_not_running': '应用未在 Mac 上运行。',
    'banner.target_hidden': '应用已隐藏。',
    'banner.target_no_window': '没有可见窗口。',
    'banner.capture_starting': '正在启动画面…',
    'banner.capture_failed': 'Mac 上的屏幕采集失败，Keyhole 会继续重试。',
    'banner.input_view_only': '此服务器仅允许查看。',
    'banner.input_paused': '输入已在 Mac 上暂停。',
    'banner.input_no_permission': '输入已关闭：Keyhole 在 Mac 上缺少辅助功能权限。',
    'banner.input_no_panel_guard': '输入已关闭：此应用无法启用文件面板保护。',
    'banner.input_cleartext_view_only': '仅查看：未加密连接下禁止输入。',
    'banner.not_controller': '你处于观看状态。取得控制权后才能发送输入。',
    'banner.masked': '部分画面已隐藏：Mac 上打开了被屏蔽的窗口。',
    'banner.jpeg_fallback': '此浏览器视频解码失败，已切换为 JPEG。',

    'dialog.take_title': '接管控制？',
    'dialog.take_body': '当前正在控制的浏览器将变为观看状态。',

    'stats.fps': '{n} 帧/秒',
    'stats.kbps': '{n} kbit/s',
    'stats.mbps': '{n} Mbit/s',
    'stats.latency': '{n} 毫秒',

    'note.policy_chord': '不允许使用该快捷键。',
    'note.policy_key': '不允许使用该按键。',
    'note.outside_target': '该位置不在应用窗口内。',
    'note.blocked_window': '此窗口已禁止输入，按 Esc 关闭它。',
    'note.right_click_off': '右键点击已关闭。',
    'note.not_controller': '你当前没有控制权。',
    'note.view_only': '此服务器仅允许查看。',
    'note.locked': 'Mac 已锁定。',
    'note.no_permission': 'Keyhole 在 Mac 上没有输入权限。',
    'note.stale_geom': '窗口已变化，请重试。',
    'note.local_user_active': '有人正在使用这台 Mac。',
    'note.busy': 'Mac 当前正忙。',
    'note.newline_removed': '文本中的换行和制表符已被移除。',
    'note.text_rejected': '该文本无法发送。',
    'note.drag_unsupported': '此应用不支持拖动。',
    'note.side_effect': '一种输入方式因干扰了 Mac 已被关闭。',
    'note.rate': '操作过快，部分输入已丢弃。',
    'note.input_overflow': '输入队列已满，部分输入已丢弃。',
    'note.secure_input': 'Mac 上的密码输入框阻止了此操作。',
    'note.control_taken': '另一个浏览器已接管控制。',
    'note.unknown': '输入未送达（{why}）。',
    'app.attention': 'Mac 上的应用有新动态。',

    'hint.copy_off': '复制和剪切已关闭，Mac 剪贴板不会共享。',
    'hint.right_click_off': '右键点击已关闭。',
    'hint.text_truncated': '文本过长，已被截断。',
  },
};

// navigator.language / navigator.languages -> a key of STRINGS.
export function pickLocale(languages) {
  const list = Array.isArray(languages) ? languages : [languages];
  for (const l of list) {
    if (typeof l !== 'string' || !l) continue;
    const tag = l.toLowerCase();
    if (tag === 'zh' || tag.startsWith('zh-')) return 'zh-CN';
    if (tag === 'en' || tag.startsWith('en-')) return 'en';
  }
  return 'en';
}

export function translator(locale) {
  const table = STRINGS[locale] || STRINGS.en;
  return (key, params) => {
    let s = Object.hasOwn(table, key) ? table[key] : Object.hasOwn(STRINGS.en, key) ? STRINGS.en[key] : key;
    if (params) for (const [k, v] of Object.entries(params)) s = s.replaceAll(`{${k}}`, String(v));
    return s;
  };
}

// Whether this client may send input right now.
export function inputAllowed(hello, state, isController) {
  if (!hello || !state) return false;
  if (hello.caps && hello.caps.input === false) return false;
  return isController && state.input === 'on' && state.session === 'ok';
}

// Whether the server refuses input from everybody on this connection class.
export function serverViewOnly(hello, state) {
  if (hello && hello.caps && hello.caps.input === false) return true;
  return !!state && (state.input === 'view_only' || state.input === 'cleartext_view_only');
}

// Banners for the current hello/state, most important first.
// Each entry: { id, key, level: 'info' | 'warn' | 'error', action?: 'restore' }.
export function bannersFor(hello, state, ctx = {}) {
  const out = [];
  if (hello && hello.conn === 'cleartext') out.push({ id: 'cleartext', key: 'banner.cleartext', level: 'warn' });
  if (ctx.jpegFallback) out.push({ id: 'jpeg_fallback', key: 'banner.jpeg_fallback', level: 'info' });
  if (!state) return out;
  const perm = state.perm || {};
  if (perm.capture === false) out.push({ id: 'perm', key: 'banner.perm_capture', level: 'error' });

  const sessionKeys = { locked: 'session_locked', off_console: 'session_off_console', display_asleep: 'session_display_asleep', unavailable: 'session_unavailable' };
  const sessionOk = state.session === 'ok';
  if (!sessionOk) out.push({ id: 'session', key: `banner.${sessionKeys[state.session] || 'session_unavailable'}`, level: 'warn' });

  const viewOnly = serverViewOnly(hello, state);
  if (state.target === 'not_running') {
    out.push({ id: 'target', key: 'banner.target_not_running', level: 'warn' });
  } else if (state.target === 'hidden' || state.target === 'no_window') {
    const b = { id: 'target', key: `banner.target_${state.target}`, level: 'warn' };
    if (ctx.isController && !viewOnly && perm.input !== false && sessionOk) b.action = 'restore';
    out.push(b);
  } else if (sessionOk && perm.capture !== false) {
    if (state.capture === 'failed') out.push({ id: 'capture', key: 'banner.capture_failed', level: 'error' });
    else if (state.capture === 'starting') out.push({ id: 'capture', key: 'banner.capture_starting', level: 'info' });
  }

  const inputKeys = {
    view_only: 'input_view_only', paused: 'input_paused', no_permission: 'input_no_permission',
    no_panel_guard: 'input_no_panel_guard', cleartext_view_only: 'input_cleartext_view_only',
  };
  if (Object.hasOwn(inputKeys, state.input)) out.push({ id: 'input', key: `banner.${inputKeys[state.input]}`, level: 'info' });
  else if (perm.input === false) out.push({ id: 'input', key: 'banner.perm_input', level: 'info' });
  else if (state.input === 'on' && !ctx.isController) out.push({ id: 'input', key: 'banner.not_controller', level: 'info' });

  if (ctx.masked) out.push({ id: 'masked', key: 'banner.masked', level: 'warn' });
  return out;
}

export function formatStats(t, { fps, kbps, latencyMs }) {
  const parts = [];
  if (Number.isFinite(fps)) parts.push(t('stats.fps', { n: Math.round(fps) }));
  if (Number.isFinite(kbps)) {
    parts.push(kbps >= 1000 ? t('stats.mbps', { n: (kbps / 1000).toFixed(1) }) : t('stats.kbps', { n: Math.round(kbps) }));
  }
  if (Number.isFinite(latencyMs) && latencyMs >= 0) parts.push(t('stats.latency', { n: Math.round(latencyMs) }));
  return parts.join(' · ');
}

const TOAST_MS = 4000;
const MAX_TOASTS = 3;

// Binds the tables above to the elements of index.html. All text goes in through textContent.
export class UI {
  constructor(doc, locale) {
    this.doc = doc;
    this.locale = locale;
    this.t = translator(locale);
    this.$ = (id) => doc.getElementById(id);
    this.banners = new Map(); // id -> element
    this.toasts = new Map(); // text -> { el, timer }
    this.handlers = {};
    this.localize();
  }

  localize() {
    const d = this.doc;
    d.documentElement.lang = this.locale;
    for (const el of d.querySelectorAll('[data-i18n]')) el.textContent = this.t(el.dataset.i18n);
    for (const el of d.querySelectorAll('[data-i18n-title]')) el.title = this.t(el.dataset.i18nTitle);
  }

  on(id, fn) {
    const el = this.$(id);
    if (el) el.addEventListener('click', fn);
  }
  // Named actions for buttons that live inside banners.
  onAction(name, fn) {
    this.handlers[name] = fn;
  }

  setConnection(state, params) {
    const el = this.$('status');
    el.dataset.state = state === 'live' ? 'live' : state === 'connecting' ? 'connecting' : 'down';
    const key = { live: 'status.live', connecting: 'status.connecting', reconnecting: 'status.reconnecting',
                  retry: 'status.retry_in', too_many: 'status.too_many', ended: 'status.ended',
                  version: 'status.version', shutdown: 'status.shutdown' }[state] || 'status.connecting';
    this.$('status-text').textContent = this.t(key, params);
    this.$('btn-reload').hidden = state !== 'version';
  }

  setTarget(name) {
    this.$('target-name').textContent = name || '';
    this.doc.title = name ? `${name} · ${this.t('title')}` : this.t('title');
  }

  setCodec(codec) {
    const el = this.$('badge-codec');
    el.hidden = !codec;
    if (codec) el.textContent = this.t(`badge.${codec}`);
  }

  // role: 'view_only' | 'controller' | 'viewer' | null
  setRole(role) {
    const el = this.$('badge-role');
    el.hidden = !role;
    if (role) {
      el.textContent = this.t(`badge.${role}`);
      el.dataset.role = role;
    }
  }

  // control: 'take' | 'release' | null
  setControlButton(control) {
    const el = this.$('btn-control');
    el.hidden = !control;
    if (control) {
      el.textContent = this.t(`btn.${control}`);
      el.dataset.action = control;
    }
  }
  setPasteButton(mode) {
    const el = this.$('btn-paste');
    el.hidden = !mode;
    if (mode) el.textContent = this.t(mode === 'mac' ? 'btn.paste_mac' : 'btn.paste_local');
  }
  setModeButton(mode) {
    const el = this.$('btn-mode');
    el.hidden = !mode;
    if (mode) el.textContent = this.t(mode === 'takeover' ? 'btn.mode_takeover' : 'btn.mode_background');
  }

  setStats(values) {
    this.$('stats').textContent = values ? formatStats(this.t, values) : '';
  }

  setPlaceholder(visible) {
    this.$('placeholder').hidden = !visible;
  }

  // Replaces the visible banners with `list` (from bannersFor), keeping elements that stay.
  setBanners(list) {
    const host = this.$('banners');
    const keep = new Set(list.map((b) => b.id));
    for (const [id, el] of this.banners) {
      if (!keep.has(id)) {
        el.remove();
        this.banners.delete(id);
      }
    }
    for (const b of list) {
      let el = this.banners.get(b.id);
      const sig = `${b.key}|${b.level}|${b.action || ''}`;
      if (el && el.dataset.sig === sig) {
        host.appendChild(el); // keeps the order of `list`
        continue;
      }
      if (el) el.remove();
      el = this.doc.createElement('div');
      el.className = `banner ${b.level}`;
      el.dataset.sig = sig;
      el.dataset.banner = b.id;
      el.setAttribute('role', b.level === 'info' ? 'status' : 'alert');
      const span = this.doc.createElement('span');
      span.textContent = this.t(b.key);
      el.appendChild(span);
      if (b.action) {
        const btn = this.doc.createElement('button');
        btn.type = 'button';
        btn.textContent = this.t(`btn.${b.action}`);
        const name = b.action;
        btn.addEventListener('click', () => this.handlers[name] && this.handlers[name]());
        el.appendChild(btn);
      }
      host.appendChild(el);
      this.banners.set(b.id, el);
    }
  }

  toast(text) {
    const host = this.$('toasts');
    const old = this.toasts.get(text);
    if (old) {
      clearTimeout(old.timer);
      old.timer = setTimeout(() => this.dropToast(text), TOAST_MS);
      return;
    }
    while (this.toasts.size >= MAX_TOASTS) this.dropToast(this.toasts.keys().next().value);
    const el = this.doc.createElement('div');
    el.className = 'toast';
    el.setAttribute('role', 'status');
    el.textContent = text;
    host.appendChild(el);
    this.toasts.set(text, { el, timer: setTimeout(() => this.dropToast(text), TOAST_MS) });
  }
  dropToast(text) {
    const x = this.toasts.get(text);
    if (!x) return;
    clearTimeout(x.timer);
    x.el.remove();
    this.toasts.delete(text);
  }

  // A server `note`: why the last input was not delivered.
  note(m) {
    const key = `note.${m.why}`;
    this.toast(Object.hasOwn(STRINGS.en, key) ? this.t(key) : this.t('note.unknown', { why: m.why }));
  }
  hint(name) {
    this.toast(this.t(`hint.${name}`));
  }

  // "Take control?" Resolves true when the user confirms.
  confirmTake() {
    const dlg = this.$('dlg-take');
    if (!dlg || typeof dlg.showModal !== 'function') {
      return Promise.resolve(this.doc.defaultView.confirm(`${this.t('dialog.take_title')}\n${this.t('dialog.take_body')}`));
    }
    return new Promise((resolve) => {
      const done = () => {
        dlg.removeEventListener('close', done);
        resolve(dlg.returnValue === 'take');
      };
      dlg.addEventListener('close', done);
      dlg.returnValue = '';
      dlg.showModal();
    });
  }
}
