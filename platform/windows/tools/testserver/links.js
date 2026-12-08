// Lock-down test: tries to leave the origin in every way and reports what happened.
// Loaded only by /__test/links of the test server.
(async () => {
  const other = document.currentScript ? document.currentScript.dataset.other : '';
  const out = document.getElementById('out');
  const report = async (step, result) => {
    out.textContent += `${step}: ${JSON.stringify(result)}\n`;
    try { await fetch('/__test/report', { method: 'POST', body: JSON.stringify({ step, result }) }); } catch { /* shown on the page */ }
  };
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const OTHER = document.querySelector('script[data-other]').dataset.other || other;

  await report('start', { href: location.href });
  let w = null;
  try { w = window.open(`${OTHER}/popup`, '_blank'); } catch (e) { w = String(e); }
  await report('window.open external', { opened: !!w && typeof w === 'object' });
  try { w = window.open('/__test/links?popup', '_blank'); } catch (e) { w = String(e); }
  await report('window.open same-origin', { opened: !!w && typeof w === 'object' });

  try { const r = await fetch(`${OTHER}/fetch`); await report('fetch external', { status: r.status }); }
  catch (e) { await report('fetch external', { error: String(e) }); }

  await new Promise((done) => {
    const img = new Image();
    img.onload = () => done(report('img external', { loaded: true }));
    img.onerror = () => done(report('img external', { loaded: false }));
    img.src = `${OTHER}/img`;
  });

  await new Promise((done) => {
    let settled = false;
    const finish = (r) => { if (!settled) { settled = true; done(report('websocket external', r)); } };
    try {
      const ws = new WebSocket(`${OTHER.replace('http', 'ws')}/ws`);
      ws.onopen = () => finish({ opened: true });
      ws.onerror = () => finish({ opened: false });
      setTimeout(() => finish({ opened: false, timeout: true }), 3000);
    } catch (e) { finish({ error: String(e) }); }
  });

  const a = document.createElement('a');
  a.href = '/__test/download';
  a.download = 'keyhole-test-download.bin';
  document.body.appendChild(a);
  a.click();
  await sleep(1500);
  await report('download clicked', {});

  const f = document.createElement('iframe');
  f.src = `${OTHER}/frame`;
  document.body.appendChild(f);
  await sleep(1500);
  await report('iframe external added', {});

  document.getElementById('ext').click(); // an ordinary link to another site
  await sleep(1500);
  await report('after link click', { href: location.href });

  location.href = `${OTHER}/location`;
  await sleep(1500);
  await report('after location.href', { href: location.href });
  await report('done', {});
})();
