// Registered before the remote page's input handlers. Only local window commands
// and the published application icon cross the native IPC boundary.
(() => {
  if (window.top !== window || !['https:', 'http:'].includes(location.protocol)) return;
  const send = message => window.ipc.postMessage(message);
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
  addEventListener('pointerdown', e => {
    if (e.pointerType !== 'mouse') return;
    localPointer = null;
    localMouse = false;
    if (!e.isTrusted || !e.altKey || e.ctrlKey || e.metaKey || e.shiftKey || e.button !== 0 || e.buttons !== 1) return;
    const edge = resizeEdge(e.clientX, e.clientY);
    consume(e);
    localPointer = e.pointerId;
    localMouse = true;
    if (edge) sizingAxis = edge.length > 1 ? 'both' : edge === 'n' || edge === 's' ? 'height' : 'width';
    send(edge ? 'resize:' + edge : 'drag');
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
    const canvas = document.getElementById('screen'), viewport = document.getElementById('viewport');
    if (!canvas || !viewport) return;
    const toolbar = document.getElementById('toolbar');
    if (toolbar) toolbar.hidden = true;
    if (location.pathname === '/') fetchIcon().catch(() => {});
    let previous = '', timer;
    function fit() {
      const layout = window.__keyhole?.app?.layout, g = layout?.geom;
      const w = viewport.clientWidth, h = viewport.clientHeight;
      if (!g || g.w < 16 || g.h < 16 || !w || !h || viewport.classList.contains('scroll')) return;
      const extraW = innerWidth - w, extraH = innerHeight - h;
      // Embedded Chromium can keep outerWidth/outerHeight at its host size after the
      // WebView resizes. Work-area and viewport measurements use the same CSS units.
      const availableW = (window.screen.availWidth || innerWidth) - extraW;
      const availableH = (window.screen.availHeight || innerHeight) - extraH;
      if (availableW <= 0 || availableH <= 0) return;
      const preferred = sizingAxis === 'height' ? h / g.h :
        sizingAxis === 'both' ? Math.min(w / g.w, h / g.h) : w / g.w;
      const scale = Math.min(preferred, availableW / g.w, availableH / g.h,
        layout.maxAutoScale > 0 ? layout.maxAutoScale : Infinity);
      const width = Math.round(g.w * scale + extraW), height = Math.round(g.h * scale + extraH);
      if (Math.abs(innerWidth - width) <= 1 && Math.abs(innerHeight - height) <= 1) { previous = ''; return; }
      const request = width + 'x' + height, signature = innerWidth + ',' + innerHeight + ':' + request;
      if (signature !== previous) { previous = signature; send('fit:' + request); }
    }
    function scheduleFit() { clearTimeout(timer); timer = setTimeout(fit, 120); }
    new ResizeObserver(() => {
      // Hiding the toolbar changes the viewport without a browser resize event.
      const app = window.__keyhole?.app;
      if (app?.onResize && app.layout && (app.layout.vw !== viewport.offsetWidth || app.layout.vh !== viewport.offsetHeight)) app.onResize();
      scheduleFit();
    }).observe(viewport);
    new MutationObserver(scheduleFit).observe(canvas, { attributes: true, attributeFilter: ['width', 'height'] });
    scheduleFit();
  }, { once: true });
})();
