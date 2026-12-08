// Runs before the served page's own scripts. Keep the permit channel in this closure.
(origin, channel) => {
  if (self !== top || location.origin !== origin || location.pathname !== '/') return;
  const post = window.chrome.webview.postMessage.bind(window.chrome.webview);
  const pending = new Map();

  function activeOffer(link) {
    const viewer = window.__keyhole;
    const transfer = viewer?.app?.transfer;
    const offer = transfer?.offer;
    const card = viewer?.app?.ui?.cards?.get('clip');
    if (!viewer?.connected || !transfer?.controller || !transfer.caps.clipOut ||
        !offer?.shown || !card?.isConnected || !card.contains(link)) return null;
    if (link.href.startsWith('blob:')) {
      return link.href === offer.url && offer.blob?.type === 'image/png' &&
        link.download === 'image.png' ? offer : null;
    }
    const url = new URL(link.href);
    return url.origin === origin && !url.search && !url.hash &&
      /^\/transfer\/get\/[A-Za-z0-9_-]{43}$/.test(url.pathname) ? offer : null;
  }
  function current(id) {
    const entry = pending.get(id);
    if (!entry || document.hidden) return null;
    const link = entry.link.deref(), offer = entry.offer.deref();
    return link?.isConnected && offer && activeOffer(link) === offer &&
      link.href === entry.href && link.download === entry.name ? link : null;
  }
  window.addEventListener('click', event => {
    if (!event.isTrusted || event.defaultPrevented || event.button !== 0 ||
        event.ctrlKey || event.altKey || event.shiftKey || event.metaKey ||
        !document.hasFocus() || !navigator.userActivation?.isActive) return;
    const link = event.target.closest?.('a[download]');
    const offer = link && activeOffer(link);
    if (!offer) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    const id = Array.from(crypto.getRandomValues(new Uint32Array(4)),
      value => value.toString(16).padStart(8, '0')).join('');
    const href = link.href, name = link.download;
    for (const [key, entry] of pending) {
      // Native grants coalesce an actual in-flight GET. Retain its click identity
      // until DownloadStarting verifies it; a failed GET must remain retryable.
      if (!current(key) || (entry.href === href && (!entry.startTime || Date.now() - entry.startTime >= 30000))) pending.delete(key);
    }
    pending.set(id, { href, name, link: new WeakRef(link), offer: new WeakRef(offer), startTime: 0 });
    post(channel + JSON.stringify({ id, href, name }));
  }, true);
  window.addEventListener(channel + 'start', event => {
    const link = current(event.detail);
    if (link) {
      pending.get(event.detail).startTime = Date.now();
      event.preventDefault();
      link.click();
    }
  });
  window.addEventListener(channel + 'commit', event => {
    if (current(event.detail)) event.preventDefault();
    pending.delete(event.detail);
  });
  window.addEventListener(channel + 'release', event => pending.delete(event.detail));
  window.addEventListener(channel + 'busy', event => {
    const link = current(event.detail);
    pending.delete(event.detail);
    if (link) {
      link.classList.remove('used');
      const ui = window.__keyhole.app.ui;
      ui.toast(ui.t('note.busy'));
    }
  });
}
