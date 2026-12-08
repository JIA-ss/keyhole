// Registered before the remote page's input handlers. Only local window commands
// and the published application icon cross the native IPC boundary.
(() => {
  if (window.top !== window || !['https:', 'http:'].includes(location.protocol)) return;
  const send = message => window.ipc.postMessage(message);
  const postControl = window.chrome?.webview?.postMessage.bind(window.chrome.webview) || send;
  window.keyholeNativeWindows = true;
  window.keyholeCanFollowSize = true;
  if (location.pathname === '/' && location.protocol === 'https:') {
    addEventListener('keyhole-open-window', e => {
      const ticket = e.detail?.token;
      if (!e.cancelable || typeof ticket !== 'string' || !/^[a-f0-9]{32}$/.test(ticket)) return;
      e.preventDefault();
      const { width, height } = e.detail;
      const size = Number.isInteger(width) && Number.isInteger(height) &&
        width >= 1 && width <= 8192 && height >= 1 && height <= 8192 ? width + 'x' + height : '720x540';
      send('open-preview:' + ticket + '@' + size);
    });
    addEventListener('keyhole-close-windows', () => send('close-previews'));
  }
  let controls = null;
  let previousFocus = null;
  addEventListener('keyhole-attention', () => {
    if (location.pathname === '/') send('attention');
  });
  function focusInput() {
    if (document.hasFocus() && !document.querySelector('dialog[open]') &&
        (!document.activeElement || [document.body, document.documentElement].includes(document.activeElement))) {
      document.getElementById('ime')?.focus({ preventScroll: true });
    }
  }
  addEventListener('focus', focusInput);
  function consume(e) {
    e.preventDefault();
    e.stopImmediatePropagation();
  }

  window.keyholeToggleToolbar = () => {
    const toolbar = document.getElementById('toolbar');
    if (!toolbar) return false;
    const heldFocus = toolbar.contains(document.activeElement);
    toolbar.hidden = !toolbar.hidden;
    if (toolbar.hidden && heldFocus && !document.querySelector('dialog[open]')) {
      document.getElementById('ime')?.focus({ preventScroll: true });
    } else if (toolbar.hidden) focusInput();
    return !toolbar.hidden;
  };
  for (const type of ['keydown', 'keyup']) {
    addEventListener(type, e => {
      if (e.altKey || e.ctrlKey || e.metaKey || (e.shiftKey && e.key !== 'F6')) return;
      if (e.key !== 'F6' && e.key !== 'F10' && e.key !== 'F11') return;
      consume(e);
      if (type === 'keydown' && !e.repeat) {
        if (e.key === 'F6' && controls) {
          if (controls.contains(document.activeElement)) {
            const target = previousFocus?.isConnected && previousFocus !== document.body
              ? previousFocus : document.getElementById('ime');
            target?.focus({preventScroll:true});
          } else {
            previousFocus = document.activeElement;
            controls.querySelector('button').focus({preventScroll:true});
          }
        }
        if (e.key === 'F10') window.keyholeToggleToolbar();
        if (e.key === 'F11') send('fullscreen');
      }
    }, true);
  }

  function resizeEdge(x, y) {
    const marginX = Math.min(16, innerWidth / 4);
    const marginY = Math.min(16, innerHeight / 4);
    const horizontal = x < marginX ? 'w' : x >= innerWidth - marginX ? 'e' : '';
    const vertical = y < marginY ? 'n' : y >= innerHeight - marginY ? 's' : '';
    return vertical + horizontal;
  }
  let localPointer = null;
  let localMouse = false;
  let sizingAxis = 'width';
  let grip = null;
  function installGrip() {
    // Reserve room for all four controls even in a narrow chat window.
    const gripCenter = 'min(50%, calc(100% - 158px))';
    grip = document.createElement('div');
    grip.id = 'keyhole-window-grip';
    grip.title = '拖动窗口';
    grip.setAttribute('role', 'img');
    grip.setAttribute('aria-label', grip.title);
    Object.assign(grip.style, {
      position: 'fixed', left: gripCenter, top: '2px', transform: 'translateX(-50%)',
      width: '52px', height: '16px', display: 'grid', placeItems: 'center',
      zIndex: '2147483646', cursor: 'move', userSelect: 'none', touchAction: 'none',
      transition: 'opacity 140ms', background: 'transparent',
    });
    const bar = document.createElement('span');
    Object.assign(bar.style, {
      width: '32px', height: '4px', borderRadius: '3px', pointerEvents: 'none',
      background: '#edf1f5', boxShadow: '0 0 0 1px #39414acc, 0 1px 3px #0006',
    });
    grip.append(bar);
    document.body.append(grip);
    controls = document.createElement('div');
    controls.id = 'keyhole-window-controls';
    controls.setAttribute('role', 'group');
    controls.setAttribute('aria-label', '窗口操作');
    Object.assign(controls.style, {
      position: 'fixed', left: `calc(${gripCenter} + 28px)`, top: '2px', zIndex: '2147483646',
      display: 'flex', alignItems: 'center', borderRadius: '6px', overflow: 'hidden',
      background: '#282a2ef5', color: '#fff', boxShadow: '0 1px 4px #0005',
      transition: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'none' : 'opacity 140ms',
    });
    controls.style.setProperty('-webkit-app-region', 'no-drag');
    for (const [action, label, glyph] of [
      ['minimize','最小化','\uE921'], ['maximize','最大化或还原','\uE922'],
      ['pin','窗口置顶','\uE718'], ['close','关闭窗口','\uE8BB'],
    ]) {
      const button = document.createElement('button');
      button.type = 'button';
      button.dataset.action = action;
      button.title = label;
      button.setAttribute('aria-label', label);
      button.textContent = glyph;
      Object.assign(button.style, { all: 'unset', display: 'grid', placeItems: 'center',
        boxSizing: 'border-box', width: '32px', height: '24px', cursor: 'default',
        font: '12px "Segoe Fluent Icons", "Segoe MDL2 Assets", sans-serif' });
      const highlight = () => {
        const focused = button.matches(':focus-visible');
        button.style.background = focused || button.matches(':hover')
          ? (action === 'close' ? '#be2431' : '#53565b') : 'transparent';
        button.style.outline = focused ? '2px solid white' : 'none';
        button.style.outlineOffset = '-3px';
      };
      for (const type of ['pointerenter', 'pointerleave', 'focus', 'blur']) button.addEventListener(type, highlight);
      button.addEventListener('click', e => {
        if (!e.isTrusted || e.button !== 0) return;
        consume(e);
        postControl('__KEYHOLE_WINDOW_COMMAND__' + action);
        if (document.getElementById('ime')) document.getElementById('ime').focus({preventScroll:true});
      });
      controls.append(button);
    }
    document.body.append(controls);
    function syncWindowState() {
      const button = controls.querySelector('[data-action=maximize]');
      const expanded = window.keyholeWindowExpanded === true;
      button.textContent = expanded ? '\uE923' : '\uE922';
      button.title = expanded ? '还原窗口' : '最大化';
      button.setAttribute('aria-label', button.title);
      const pin = controls.querySelector('[data-action=pin]');
      const pinned = window.keyholeWindowPinned === true;
      pin.setAttribute('aria-pressed', String(pinned));
      pin.title = pinned ? '取消置顶' : '窗口置顶';
      pin.textContent = pinned ? '\uE77A' : '\uE718';
      pin.style.color = pinned ? '#91d2ff' : 'inherit';
    }
    addEventListener('keyhole-window-state', syncWindowState);
    syncWindowState();
    postControl('__KEYHOLE_WINDOW_COMMAND__state');
    let shown;
    function show(value) {
      value ||= controls.contains(document.activeElement);
      if (shown === value) return;
      shown = value;
      grip.style.opacity = value ? '1' : '0';
      grip.style.pointerEvents = value ? 'auto' : 'none';
      grip.style.setProperty('-webkit-app-region', value ? 'drag' : 'no-drag');
      controls.style.opacity = value ? '1' : '0';
      controls.style.pointerEvents = value ? 'auto' : 'none';
    }
    controls.addEventListener('focusin', () => show(true));
    controls.addEventListener('focusout', () => queueMicrotask(() => show(controls.matches(':hover'))));
    show(true);
    const intro = setTimeout(() => show(false), 2200);
    addEventListener('pointermove', e => {
      if (e.pointerType !== 'mouse' || e.buttons) return;
      clearTimeout(intro);
      const offset = e.clientX - Math.min(innerWidth / 2, innerWidth - 158);
      show(e.clientY >= 0 && (e.clientY < 12 || e.clientY < 38 && offset > -56 && offset < 168));
    }, true);
    document.documentElement.addEventListener('pointerleave', e => {
      // Crossing into WebView2's native caption child can also produce a leave.
      if (e.clientY <= 0 || e.clientY >= innerHeight || e.clientX <= 0 || e.clientX >= innerWidth) show(false);
    });
  }
  addEventListener('pointerdown', e => {
    if (e.pointerType !== 'mouse') return;
    localPointer = null;
    localMouse = false;
    if (!e.isTrusted || e.ctrlKey || e.metaKey || e.shiftKey || e.button !== 0 || e.buttons !== 1) return;
    // Older WebView2 runtimes deliver a normal pointer event on the grab handle.
    // Recent runtimes handle its app-region as a native title bar.
    const onGrip = grip && e.target === grip;
    if (!onGrip && !e.altKey) return;
    const edge = onGrip ? '' : resizeEdge(e.clientX, e.clientY);
    consume(e);
    localPointer = e.pointerId;
    localMouse = true;
    if (edge) sizingAxis = edge.length > 1 ? 'both' : edge === 'n' || edge === 's' ? 'height' : 'width';
    send(onGrip ? 'drag-grip' : edge ? 'resize:' + edge : 'drag');
  }, true);
  for (const type of ['pointermove', 'pointerup', 'pointercancel', 'lostpointercapture']) {
    addEventListener(type, e => {
      if (localPointer !== e.pointerId) return;
      // The native move loop can consume the release. Resume normal hovering
      // as soon as the mouse comes back without a button down.
      if (type === 'pointermove' && !e.buttons) { localPointer = null; return; }
      consume(e);
      if (type !== 'pointermove') localPointer = null;
    }, true);
  }
  for (const type of ['mousedown', 'mouseup', 'click', 'dblclick', 'auxclick', 'contextmenu', 'dragstart']) {
    addEventListener(type, e => {
      if (localMouse && !(type === 'click' && e.detail === 0)) consume(e);
    }, true);
  }
  async function fetchIcon() {
    const response = await fetch('/api/app-icon.png', { credentials: 'same-origin', redirect: 'error' });
    if (!response.ok || response.headers.get('content-type')?.split(';')[0].trim() !== 'image/png' ||
        Number(response.headers.get('content-length')) > 131072 || !response.body) return;
    const reader = response.body.getReader();
    let length = 0;
    const chunks = [];
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      length += value.length;
      if (length > 131072) { await reader.cancel(); return; }
      chunks.push(value);
    }
    if (!length) return;
    const bytes = new Uint8Array(length);
    let pos = 0;
    for (const part of chunks) { bytes.set(part, pos); pos += part.length; }
    let binary = '';
    for (let i = 0; i < length; i += 8192) binary += String.fromCharCode(...bytes.subarray(i, i + 8192));
    send('icon:' + btoa(binary));
  }
  addEventListener('DOMContentLoaded', () => {
    focusInput();
    installGrip();
    const canvas = document.getElementById('screen'), viewport = document.getElementById('viewport');
    if (!canvas || !viewport) return;
    const toolbar = document.getElementById('toolbar');
    if (toolbar) toolbar.hidden = true;
    if (location.pathname === '/') fetchIcon().catch(() => {});
    let previous = '', timer;
    function fit() {
      const app = window.__keyhole?.app, layout = app?.layout;
      if (app?.windowFollow || (app?.isController && app?.state?.windowFollowing)) { previous = ''; return; }
      const g = layout?.geom || { w: canvas.width, h: canvas.height };
      const w = viewport.clientWidth, h = viewport.clientHeight;
      if (g.w < 16 || g.h < 16 || !w || !h || viewport.classList.contains('scroll') || layout?.manual) return;
      // The browser viewer caps automatic zoom at 1 CSS pixel per Mac point. A desktop
      // window can be intentionally larger (especially fullscreen). Fit the entire stage.
      if (layout?.geom && app.applyLayout && layout.fit) {
        const contained = Math.min(w / g.w, h / g.h);
        layout.maxAutoScale = Math.max(1, contained);
        if (Math.abs(layout.s - contained) > 0.0005) app.applyLayout(layout.fit());
      }
      const extraW = innerWidth - w, extraH = innerHeight - h;
      // Embedded Chromium can keep outerWidth/outerHeight at its host size after the
      // WebView resizes. Work-area and viewport measurements use the same CSS units.
      const availableW = (window.screen.availWidth || innerWidth) - extraW;
      const availableH = (window.screen.availHeight || innerHeight) - extraH;
      if (availableW <= 0 || availableH <= 0) return;
      const preferred = sizingAxis === 'height' ? h / g.h :
        sizingAxis === 'both' ? Math.min(w / g.w, h / g.h) : w / g.w;
      const scale = Math.min(preferred, availableW / g.w, availableH / g.h);
      const width = Math.round(g.w * scale + extraW), height = Math.round(g.h * scale + extraH);
      if (Math.abs(innerWidth - width) <= 1 && Math.abs(innerHeight - height) <= 1) { previous = ''; return; }
      const request = width + 'x' + height, signature = innerWidth + ',' + innerHeight + ':' + request;
      if (signature !== previous) {
        previous = signature;
        send('fit:' + request + '@' + innerWidth + 'x' + innerHeight);
      }
    }
    function scheduleFit() { clearTimeout(timer); timer = setTimeout(fit, 120); }
    function requestFit() { previous = ''; scheduleFit(); }
    addEventListener('keyhole-refit', requestFit);
    document.addEventListener('visibilitychange', () => { if (!document.hidden) requestFit(); });
    new ResizeObserver(() => {
      // Hiding the toolbar changes the viewport without a browser resize event.
      const app = window.__keyhole?.app;
      if (app?.onResize && app.layout && (app.layout.vw !== viewport.offsetWidth || app.layout.vh !== viewport.offsetHeight)) app.onResize();
      scheduleFit();
    }).observe(viewport);
    new MutationObserver(scheduleFit).observe(canvas, { attributes: true, attributeFilter: ['width', 'height', 'style'] });
    scheduleFit();
  }, { once: true });
})();
