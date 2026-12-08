// Status UI (design 3.3): banners, toggles, stats, take-control confirm, and the string tables.
// English by default; zh-CN when navigator.language asks for Chinese. The string tables and
// bannersFor() are pure and tested under Node; class UI binds them to index.html.

export const STRINGS = {
  en: {
    'title': 'Keyhole',
    'status.connecting': 'Connecting…',
    'btn.windows': 'Preview windows',
    'preview.pointerOn': 'Enable clicks and scrolling',
    'preview.pointerOff': 'Disable clicks and scrolling',
    'badge.pointer': 'Clicks and scrolling',
    'preview.item': 'Window {n} · {w} × {h}',
    'preview.empty': 'No eligible application windows are available.',
    'preview.ended': 'Preview ended. Open it again from the main window.',
    'status.live': 'Connected',
    'status.waiting': 'Connected · waiting for video',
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
    'btn.match_window': 'Match Mac window',
    'btn.restore_size': 'Restore Mac size',
    'btn.window_follow': 'Follow local size',
    'btn.window_unfollow': 'Stop following and restore',
    'tip.window_follow': 'Resize this Mac window when you resize the viewer. A local edit on the Mac stops following.',
    'tip.window_size': 'Resize the Mac app’s main window once to fit this view, or restore its previous size.',
    'note.window_size_unavailable': 'The Mac window could not be resized. It may have changed or may have a fixed size.',
    'btn.actual': '1:1',
    'btn.pip': 'Picture-in-picture',
    'tip.pip': 'Watch this app in a floating window',
    'hint.pip_failed': 'The browser could not open picture-in-picture.',
    'quality.label': 'Quality',
    'quality.tip': 'Changes the shared stream for all viewers. The Mac controls the maximum resolution and frame rate.',
    'quality.host': 'Host default',
    'quality.saver': 'Save bandwidth',
    'quality.detail': 'Prefer detail',
    'quality.custom': 'Custom',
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
    'placeholder.disconnected': 'Video disconnected',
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
    'stats.rtt': 'Round trip {n} ms',
    'stats.latency': 'Capture to draw ≈{n} ms',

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
    'note.side_effect': 'The Mac reported an input restriction. See Input status for details.',
    'note.background_profile_off': 'The target app’s Mac input configuration disables this background action.',
    'note.background_focus_changed': 'The foreground app changed on the Mac. This background input is paused. See Input status.',
    'note.takeover_not_front': 'The target app was not confirmed in front. This takeover action was refused.',
    'note.takeover_restore_failed': 'Keyhole could not restore the previous Mac app. Takeover is disabled for this service run.',
    'input.limits': 'Input status',
    'input.recovery': 'Recovery options',
    'input.close': 'Close',
    'input.pointer': 'mouse clicks and dragging',
    'input.wheel': 'scrolling',
    'input.key': 'keys and shortcuts',
    'input.text': 'text entry',
    'input.mode': 'takeover',
    'input.legacy_pointer': 'mouse input, including scrolling',
    'input.separator': ', ',
    'input.profile': 'This app’s Mac configuration disables background delivery for {types}.',
    'input.quarantine': 'The Mac service previously paused background delivery for {types} after a foreground change. Restart this app’s Keyhole service on the Mac to reset the protection.',
    'input.alternative': 'For mouse clicks or scrolling, the controller can explicitly select Takeover while the Mac is idle.',
    'input.takeover_off': 'Takeover is disabled because restoring the previous Mac app failed. Restart the app’s Keyhole service on the Mac to reset it.',
    'input.legacy': 'The Mac service previously reported a restriction for {types}. This server did not provide the cause or say whether it is still active.',
    'input.notice_focus': 'The foreground app changed on the Mac. Background delivery for {types} is paused.',
    'input.notice_profile': 'The Mac configuration for this app disables background delivery for {types}.',
    'note.rate': 'Too fast: some input was dropped.',
    'note.input_overflow': 'Input queue is full: some input was dropped.',
    'note.secure_input': 'A password field on the Mac is blocking this.',
    'note.control_taken': 'Another browser took control.',
    'note.unknown': 'Input was not delivered ({why}).',
    'app.attention': 'New activity on the Mac.',

    'hint.copy_off': 'Copy and cut are turned off; the Mac clipboard is not shared.',
    'hint.right_click_off': 'Right click is turned off.',
    'hint.text_truncated': 'The text was too long and was cut.',

    'btn.close': 'Close',

    'note.clip_concealed': 'What was copied on the Mac is marked private; it is not shared.',
    'note.clip_denied': 'macOS does not let Keyhole read the Mac clipboard.',
    'note.clip_too_large': 'What was copied on the Mac is too large to share.',
    'note.clip_unreadable': 'Keyhole could not read what was copied on the Mac.',
    'note.clip_refused': 'Those files may not be shared.',
    'note.clip_unsupported': 'What was copied on the Mac cannot be shared.',
    'note.clip_rate': 'Too many copies in a short time; this one was not shared.',
    'note.bad_upload': 'The upload is no longer on the Mac. Send it again.',
    'note.bad_image': 'The Mac could not read that image.',
    'note.paste_busy': 'The Mac clipboard is busy. Try again.',

    'clip_copied': 'Copied from the Mac.',
    'clip_copy': 'Copy',
    'clip_copy_image': 'Copy image',
    'clip_save': 'Save',
    'clip_text': 'Text was copied on the Mac.',
    'clip_image': 'An image was copied on the Mac ({size}).',
    'clip_files': 'Files copied on the Mac:',
    'clip_skipped': 'Not offered: {n} more.',
    'clip_expired': 'That copy from the Mac is no longer available.',
    'clip_failed': 'This browser did not allow the copy. Try again.',
    'clip_used': 'Each link works once. If no file was saved, copy it again on the Mac.',

    'up_drop': 'Drop files here to send them to the Mac',
    'up_sending': 'Sending {n} of {m} to the Mac… {p}%',
    'up_pasting': 'Pasting on the Mac…',
    'up_cancel': 'Cancel',
    'up_done': 'Pasted on the Mac.',
    'up_failed': 'Sending failed: {n} of {m} sent.',
    'up_too_large': 'Not sent: {n} larger than {max}.',
    'up_empty': 'Not sent: {n} empty.',
    'up_too_many': 'Only the first {n} files are sent.',
    'up_dir': 'Folders cannot be sent.',
    'up_off': 'File transfer is off on this Mac.',
    'up_not_controller': 'You are not in control; nothing was sent.',
    'up_input_off': 'Input is off right now; nothing was sent.',
    'up_no_answer': 'No answer from the Mac.',
    'up_err_too_large': 'The file is larger than this Mac accepts.',
    'up_err_quota': 'The Mac has no room for more uploads.',
  },
  'zh-CN': {
    'title': 'Keyhole',
    'status.connecting': '正在连接…',
    'btn.windows': '独立窗口预览',
    'preview.pointerOn': '启用点击和滚动',
    'preview.pointerOff': '关闭点击和滚动',
    'badge.pointer': '点击和滚动',
    'preview.item': '窗口 {n} · {w} × {h}',
    'preview.empty': '当前没有可独立预览的应用窗口。',
    'preview.ended': '预览已结束，可从主窗口重新打开。',
    'status.live': '已连接',
    'status.waiting': '已连接，等待画面',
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
    'btn.match_window': '匹配 Mac 窗口',
    'btn.restore_size': '还原 Mac 窗口尺寸',
    'btn.window_follow': '跟随本地大小',
    'btn.window_unfollow': '停止跟随并还原',
    'tip.window_follow': '拖动本地窗口边缘时同步调整 Mac 原窗口。在 Mac 手动调整原窗口会停止跟随。',
    'tip.window_size': '将 Mac 应用主窗口调整到当前视图大小一次，或还原之前的尺寸。',
    'note.window_size_unavailable': '无法调整 Mac 窗口。窗口可能已变化或尺寸固定。',
    'btn.actual': '1:1',
    'btn.pip': '画中画',
    'tip.pip': '在悬浮小窗中观看这个应用',
    'hint.pip_failed': '浏览器未能打开画中画。',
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
    'quality.label': '画质',
    'quality.tip': '调整所有观看者共享的画面。最高分辨率和帧率由 Mac 决定。',
    'quality.host': '主机默认',
    'quality.saver': '节省流量',
    'quality.detail': '优先细节',
    'quality.custom': '自定义',
    'tip.paste': '选择 Ctrl/Cmd+V 粘贴哪一方的剪贴板',
    'tip.mode': '后台模式不移动 Mac 光标；接管模式会移动真实光标',

    'placeholder.waiting': '正在等待第一帧画面…',
    'placeholder.disconnected': '画面已断开',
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
    'stats.rtt': '连接往返 {n} 毫秒',
    'stats.latency': '采集到绘制 ≈{n} 毫秒',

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
    'note.side_effect': 'Mac 服务报告了一项输入限制。可在工具栏的「输入状态」查看。',
    'note.background_profile_off': 'Mac 上这个应用的配置未启用这类后台输入。',
    'note.background_focus_changed': 'Mac 前台应用发生了变化，服务已暂停这类后台输入。可在「输入状态」查看。',
    'note.takeover_not_front': '未能确认目标应用在 Mac 前台，这一次接管操作未送出。',
    'note.takeover_restore_failed': '未能还原 Mac 原先的前台应用，本次服务运行已停用接管。',
    'input.limits': '输入状态',
    'input.recovery': '查看恢复方法',
    'input.close': '关闭',
    'input.pointer': '鼠标点击和拖动',
    'input.wheel': '滚动',
    'input.key': '按键和快捷键',
    'input.text': '文字输入',
    'input.mode': '接管',
    'input.legacy_pointer': '鼠标操作（包括滚动）',
    'input.separator': '、',
    'input.profile': 'Mac 上这个应用的配置未启用{types}的后台投递。',
    'input.quarantine': 'Mac 服务此前检测到前台应用切换，已暂停{types}的后台投递。重启 Mac 上这个应用对应的 Keyhole 服务可清除这次暂停。',
    'input.alternative': '需要点击或滚动时，控制者也可以在 Mac 空闲时主动切到接管模式。',
    'input.takeover_off': '服务此前未能还原 Mac 原先的前台应用，本次运行已停用接管。重启 Mac 上这个应用对应的 Keyhole 服务可恢复。',
    'input.legacy': 'Mac 服务此前报告过输入限制，涉及{types}。这个服务版本没有提供原因，也没有说明限制是否仍在生效。',
    'input.notice_focus': 'Mac 前台应用发生了变化，已暂停{types}的后台投递。',
    'input.notice_profile': 'Mac 上这个应用的配置未启用{types}的后台投递。',
    'note.rate': '操作过快，部分输入已丢弃。',
    'note.input_overflow': '输入队列已满，部分输入已丢弃。',
    'note.secure_input': 'Mac 上的密码输入框阻止了此操作。',
    'note.control_taken': '另一个浏览器已接管控制。',
    'note.unknown': '输入未送达（{why}）。',
    'app.attention': 'Mac 上的应用有新动态。',

    'hint.copy_off': '复制和剪切已关闭，Mac 剪贴板不会共享。',
    'hint.right_click_off': '右键点击已关闭。',
    'hint.text_truncated': '文本过长，已被截断。',

    'btn.close': '关闭',

    'note.clip_concealed': 'Mac 上复制的内容被标记为私密，不会共享。',
    'note.clip_denied': 'macOS 不允许 Keyhole 读取 Mac 剪贴板。',
    'note.clip_too_large': 'Mac 上复制的内容过大，无法共享。',
    'note.clip_unreadable': 'Keyhole 无法读取 Mac 上复制的内容。',
    'note.clip_refused': '这些文件不允许共享。',
    'note.clip_unsupported': 'Mac 上复制的内容无法共享。',
    'note.clip_rate': '短时间内复制次数过多，本次内容未共享。',
    'note.bad_upload': '上传的文件已不在 Mac 上，请重新发送。',
    'note.bad_image': 'Mac 无法读取该图片。',
    'note.paste_busy': 'Mac 剪贴板正忙，请重试。',

    'clip_copied': '已从 Mac 复制。',
    'clip_copy': '复制',
    'clip_copy_image': '复制图片',
    'clip_save': '保存',
    'clip_text': 'Mac 上复制了文本。',
    'clip_image': 'Mac 上复制了一张图片（{size}）。',
    'clip_files': 'Mac 上复制的文件：',
    'clip_skipped': '另有 {n} 项未提供。',
    'clip_expired': '来自 Mac 的这次复制已失效。',
    'clip_failed': '浏览器未允许复制，请重试。',
    'clip_used': '每个链接只能使用一次。如果文件没有保存下来，请在 Mac 上重新复制。',

    'up_drop': '将文件拖放到此处以发送到 Mac',
    'up_sending': '正在发送到 Mac：第 {n} 个，共 {m} 个… {p}%',
    'up_pasting': '正在 Mac 上粘贴…',
    'up_cancel': '取消',
    'up_done': '已在 Mac 上粘贴。',
    'up_failed': '发送失败：已发送 {n} 个，共 {m} 个。',
    'up_too_large': '未发送：{n} 个文件超过 {max}。',
    'up_empty': '未发送：{n} 个空文件。',
    'up_too_many': '只发送前 {n} 个文件。',
    'up_dir': '无法发送文件夹。',
    'up_off': '这台 Mac 未开启文件传输。',
    'up_not_controller': '你当前没有控制权，未发送任何内容。',
    'up_input_off': '输入当前已关闭，未发送任何内容。',
    'up_no_answer': 'Mac 没有应答。',
    'up_err_too_large': '文件超过了这台 Mac 接受的大小。',
    'up_err_quota': 'Mac 上已没有空间存放更多上传文件。',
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
const TARGET_CURSORS = new Set(['text', 'pointer', 'crosshair', 'grab', 'grabbing', 'ew-resize', 'ns-resize', 'not-allowed']);

export function targetCursor(state, controlling) {
  return controlling && state?.session === 'ok' && state.capture === 'running' && state.mode === 'takeover' &&
    state.input === 'on' && TARGET_CURSORS.has(state.cursor) ? state.cursor : '';
}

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

export function formatStats(t, { fps, kbps, rttMs, latencyMs }) {
  const parts = [];
  if (Number.isFinite(fps)) parts.push(t('stats.fps', { n: Math.round(fps) }));
  if (Number.isFinite(kbps)) {
    parts.push(kbps >= 1000 ? t('stats.mbps', { n: (kbps / 1000).toFixed(1) }) : t('stats.kbps', { n: Math.round(kbps) }));
  }
  if (Number.isFinite(rttMs) && rttMs >= 0) parts.push(t('stats.rtt', { n: Math.round(rttMs) }));
  if (Number.isFinite(latencyMs) && latencyMs >= 0) parts.push(t('stats.latency', { n: Math.round(latencyMs) }));
  return parts.join(' · ');
}

export function describeInputLimits(t, state, legacyKinds, takeoverAvailable) {
  const off = state?.backgroundInputOff || {};
  const kinds = ['pointer', 'wheel', 'key', 'text'];
  const lines = [];
  for (const [reason, message] of [['background_focus_changed', 'input.quarantine'], ['background_profile_off', 'input.profile']]) {
    const names = kinds.filter(k => off[k] === reason).map(k => t('input.' + k));
    if (names.length) lines.push(t(message, { types: names.join(t('input.separator')) }));
  }
  if (state?.takeoverOff === 'takeover_restore_failed') lines.push(t('input.takeover_off'));
  else if (takeoverAvailable && state?.mode === 'background' && (off.pointer || off.wheel)) lines.push(t('input.alternative'));
  if (!lines.length && legacyKinds?.size) {
    const names = [...legacyKinds].map(k => t(k === 'pointer' ? 'input.legacy_pointer' : 'input.' + k));
    lines.push(t('input.legacy', { types: names.join(t('input.separator')) }));
  }
  return lines;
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
    this.cards = new Map(); // slot -> element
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
    el.dataset.state = state === 'live' ? 'live' : state === 'connecting' || state === 'waiting' ? 'connecting' : 'down';
    const key = { live: 'status.live', waiting: 'status.waiting', connecting: 'status.connecting', reconnecting: 'status.reconnecting',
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

  setQuality(preset) {
    const control = this.$('quality-control');
    control.hidden = !['host', 'saver', 'detail', 'custom'].includes(preset);
    if (!control.hidden) this.$('quality').value = preset;
  }

  setWindowSize(matched, drawable, followAvailable, following, stopping) {
    const el = this.$('btn-window-size');
    el.hidden = typeof matched !== 'boolean' || following;
    el.disabled = !matched && !drawable;
    if (!el.hidden) el.textContent = this.t(matched ? 'btn.restore_size' : 'btn.match_window');
    const follow = this.$('btn-window-follow');
    follow.hidden = !followAvailable || (matched && !following);
    follow.disabled = stopping || (!following && !drawable);
    follow.textContent = this.t(following ? 'btn.window_unfollow' : 'btn.window_follow');
    follow.setAttribute('aria-pressed', String(following));
  }

  setStats(values) {
    this.$('stats').textContent = values ? formatStats(this.t, values) : '';
  }

  setInputLimits(state, legacyKinds, takeoverAvailable) {
    const lines = describeInputLimits(this.t, state, legacyKinds, takeoverAvailable);
    this.$('btn-input-limits').hidden = !lines.length;
    this.$('input-limits-description').textContent = lines.join('\n\n');
    if (!lines.length && this.$('dlg-input-limits').open) this.$('dlg-input-limits').close();
  }

  clearTransientToasts() {
    for (const text of this.toasts.keys()) this.dropToast(text);
  }

  setPlaceholder(visible, key = 'placeholder.waiting') {
    const el = this.$('placeholder');
    if (visible) el.textContent = this.t(key);
    el.hidden = !visible;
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

  toast(text, offerInputStatus = false) {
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
    if (offerInputStatus && !this.$('btn-input-limits').hidden) {
      const button = this.doc.createElement('button');
      button.type = 'button';
      button.textContent = this.t('input.recovery');
      button.addEventListener('click', () => {
        this.dropToast(text);
        const status = this.$('btn-input-limits');
        if (!status.hidden) status.click();
      });
      el.append(' ', button);
    }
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

  // A toast that stays until it is replaced or closed, one per slot ('upload', 'clip'), for
  // transfers (docs/transfer.md T5.5, T6.1). spec: { text, progress?: 0..1, rows?: [{ name, detail,
  // href, download, once }], note?, usedNote?, actions?: [{ id, label, onClick } | { id, label, href,
  // download, once }], onClose? }. A link marked `once` is a single-use download and is marked used
  // after its click; `usedNote` is shown from then on. The page cannot tell whether the browser (or
  // an embedding host that refuses downloads) saved the file, so the note says what to do if not.
  // The link stays clickable: a download the server refused as busy (429, two already running)
  // left its token valid, and the page cannot tell that case apart either.
  // Names and texts go in through textContent and setAttribute; nothing is rendered.
  card(slot, spec) {
    this.dropCard(slot);
    const d = this.doc;
    const el = d.createElement('div');
    el.className = 'toast card';
    el.dataset.card = slot;
    el.setAttribute('role', 'status');
    if (spec.progress !== undefined) el.setAttribute('aria-live', 'off'); // not announced per percent

    const head = d.createElement('div');
    head.className = 'card-head';
    const text = d.createElement('span');
    text.className = 'card-text';
    text.id = `card-text-${slot}`;
    text.textContent = spec.text || '';
    head.appendChild(text);
    if (spec.onClose) {
      const close = d.createElement('button');
      close.type = 'button';
      close.className = 'card-close';
      close.textContent = '\u00d7';
      close.setAttribute('aria-label', this.t('btn.close'));
      close.title = this.t('btn.close');
      close.addEventListener('click', () => {
        spec.onClose();
        if (this.cards.get(slot) === el) this.dropCard(slot);
      });
      head.appendChild(close);
    }
    el.appendChild(head);

    let bar = null;
    if (spec.progress !== undefined) {
      bar = d.createElement('progress');
      bar.className = 'card-progress';
      bar.setAttribute('aria-labelledby', text.id); // "Sending 1 of 2…" names the bar
      bar.max = 1;
      bar.value = spec.progress;
      el.appendChild(bar);
    }
    let usedNote = null; // created at the first use of a `once` link, placed before the actions
    const link = (o, className) => {
      const a = d.createElement('a');
      a.className = className;
      a.textContent = o.label !== undefined ? o.label : o.name;
      a.setAttribute('href', o.href);
      a.setAttribute('download', o.download || '');
      if (o.once) {
        // After the click has started the download: the token behind the link is, in all
        // likelihood, used up.
        a.addEventListener('click', () => setTimeout(() => {
          a.classList.add('used');
          if (spec.usedNote && !usedNote) {
            usedNote = d.createElement('p');
            usedNote.className = 'card-note card-used';
            usedNote.textContent = spec.usedNote;
            el.insertBefore(usedNote, actions);
          }
        }, 0));
      }
      return a;
    };
    if (spec.rows && spec.rows.length) {
      const list = d.createElement('ul');
      list.className = 'card-rows';
      for (const row of spec.rows) {
        const li = d.createElement('li');
        li.appendChild(link(row, 'card-link'));
        const detail = d.createElement('span');
        detail.className = 'card-detail';
        detail.textContent = row.detail || '';
        li.appendChild(detail);
        list.appendChild(li);
      }
      el.appendChild(list);
    }
    if (spec.note) {
      const note = d.createElement('p');
      note.className = 'card-note';
      note.textContent = spec.note;
      el.appendChild(note);
    }
    const actions = d.createElement('div');
    actions.className = 'card-actions';
    const setActions = (list) => {
      actions.replaceChildren();
      for (const a of list || []) {
        let node;
        if (a.href) {
          node = link(a, 'card-button');
        } else {
          node = d.createElement('button');
          node.type = 'button';
          node.textContent = a.label;
          node.addEventListener('click', () => a.onClick());
        }
        node.dataset.action = a.id;
        actions.appendChild(node);
      }
      actions.hidden = !(list && list.length);
    };
    setActions(spec.actions);
    el.appendChild(actions);

    this.$('toasts').appendChild(el);
    this.cards.set(slot, el);
    return {
      // Changes the text, the progress and (when given) the actions of the card in place, so that
      // a button under the pointer is not replaced while it is being clicked.
      update: (next) => {
        if (next.text !== undefined) text.textContent = next.text;
        if (next.progress !== undefined && bar) bar.value = next.progress;
        if (next.actions !== undefined) setActions(next.actions);
      },
    };
  }
  dropCard(slot) {
    const el = this.cards.get(slot);
    if (!el) return;
    el.remove();
    this.cards.delete(slot);
  }

  // Copies text without the asynchronous clipboard API (a cleartext origin has none): a temporary
  // off-screen field and the browser's own copy command. Must run inside a click handler.
  copyText(s) {
    const d = this.doc;
    const previous = d.activeElement;
    const field = d.createElement('textarea');
    field.className = 'clip-scratch';
    field.setAttribute('readonly', '');
    field.setAttribute('aria-hidden', 'true');
    field.value = s;
    d.body.appendChild(field);
    let ok = false;
    try {
      field.select();
      field.setSelectionRange(0, s.length);
      ok = d.execCommand('copy') === true;
    } catch {
      ok = false;
    }
    field.remove();
    if (previous && typeof previous.focus === 'function') {
      try {
        previous.focus({ preventScroll: true });
      } catch { /* the element is gone */ }
    }
    return ok;
  }

  // A server `note`: why the last input was not delivered, or why a copy on the Mac is not offered.
  note(m) {
    if (['pointer', 'wheel', 'key', 'text'].includes(m.kind) &&
        (m.why === 'background_focus_changed' || m.why === 'background_profile_off')) {
      this.toast(this.t(m.why === 'background_focus_changed' ? 'input.notice_focus' : 'input.notice_profile',
        { types: this.t('input.' + m.kind) }), true);
      return;
    }
    const own = `note.${m.kind}_${m.why}`; // a reason that reads differently for this kind (clip + rate)
    if (Object.hasOwn(STRINGS.en, own)) {
      this.toast(this.t(own));
      return;
    }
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
