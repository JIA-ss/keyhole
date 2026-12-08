(() => {
  if (window !== window.top) return;

  const start = () => {
    const el = (id) => document.getElementById(id);
    if (!el('editor-form') || window.keyholeRefresh) return;
    const editor = el('editor');
    const deletion = el('deletion');
    const address = el('address');
    const filter = el('connection-filter');
    const rememberPassword = el('remember-password');
    const password = el('password');
    let entries = [];
    let filtered = [];
    let editing = null;
    let deleting = null;
    let pending = null;

    function send(type, payload = {}) {
      window.ipc.postMessage(JSON.stringify({ type, ...payload }));
    }

    function message(id, text) {
      el(id).textContent = text || '';
      el(id).hidden = !text;
    }

    function parseAddress(raw) {
      const text = raw.trim();
      if (!text) return null;
      try {
        const url = new URL(text.includes('://') ? text : 'https://' + text);
        if (!['https:', 'http:'].includes(url.protocol) || url.username || url.password ||
            url.search || url.hash || !url.hostname) return null;
        return url;
      } catch { return null; }
    }

    function canKeepPassword(target) {
      return !!(editing?.remember_password && target && parseAddress(editing.url)?.origin === target.origin);
    }

    function passwordHint() {
      const target = parseAddress(address.value);
      const keep = canKeepPassword(target);
      el('password-area').hidden = !rememberPassword.checked;
      password.required = rememberPassword.checked && !keep;
      password.placeholder = keep ? '留空以保留已保存的密码' : '输入此服务的密码';
      const hint = target?.protocol === 'http:' ? '请改用 HTTPS 地址，或取消记住密码。' :
        '密码使用当前 Windows 用户加密保存，仅用于此连接的 HTTPS 登录。';
      el('password-hint').textContent = hint;
    }

    function edit(entry) {
      editing = entry;
      el('editor-title').textContent = entry ? '编辑应用' : '添加应用';
      el('name').value = entry?.name || '';
      address.value = entry?.url || '';
      el('remember-login').checked = entry?.remember_login ?? true;
      rememberPassword.checked = entry?.remember_password ?? false;
      password.value = '';
      el('fit-window').checked = entry?.fit_window ?? true;
      el('close-to-tray').checked = entry?.close_to_tray ?? true;
      message('editor-error', null);
      passwordHint();
      editor.showModal();
      el('name').focus();
    }

    function remove(entry) {
      deleting = entry.id;
      el('delete-message').textContent = '将从本机移除“' + entry.name + '”的连接资料和已记住的密码。';
      message('delete-error', null);
      deletion.showModal();
      el('cancel-delete').focus();
    }

    function actionButton(text, fn, style, label) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.textContent = text;
      if (label) btn.setAttribute('aria-label', label);
      if (style) btn.className = style;
      btn.addEventListener('click', fn);
      return btn;
    }

    function render() {
      const list = el('list');
      list.replaceChildren();
      el('add').disabled = false;
      el('empty').hidden = entries.length > 0;
      filter.hidden = entries.length === 0;
      if (filter.hidden) filter.value = '';
      const query = filter.value.trim().toLowerCase();
      filtered = query ? entries.filter((entry) => entry.name.toLowerCase().includes(query) ||
        (parseAddress(entry.url)?.host || '').toLowerCase().includes(query)) : entries;
      el('no-matches').hidden = !entries.length || filtered.length > 0;
      for (const entry of filtered) {
        const row = document.createElement('article');
        row.className = 'entry';
        row.setAttribute('role', 'listitem');
        const tile = document.createElement('div');
        tile.className = 'tile';
        tile.setAttribute('aria-hidden', 'true');
        tile.textContent = Array.from(entry.name)[0] || 'K';
        if (entry.icon?.startsWith('data:image/png;base64,')) {
          const img = document.createElement('img');
          img.alt = '';
          img.src = entry.icon;
          img.addEventListener('error', () => { tile.textContent = Array.from(entry.name)[0] || 'K'; });
          tile.replaceChildren(img);
        }
        const details = document.createElement('div');
        details.className = 'details';
        const name = document.createElement('strong');
        name.textContent = entry.name;
        details.append(name);
        if (entry.opened) {
          const state = document.createElement('span');
          state.className = 'opened';
          state.textContent = '已打开';
          details.append(state);
        }
        const location = document.createElement('div');
        location.className = 'address';
        location.textContent = entry.url;
        details.append(location);
        const actions = document.createElement('div');
        actions.className = 'actions';
        actions.append(
          actionButton(entry.opened ? '显示窗口' : '打开', () => send('open', { id: entry.id }), 'primary', '打开 ' + entry.name),
          actionButton('加入开始菜单', () => send('start_menu', { id: entry.id }), null, '将 ' + entry.name + ' 加入开始菜单'),
          actionButton('桌面快捷方式', () => send('shortcut', { id: entry.id }), null, '创建 ' + entry.name + ' 的桌面快捷方式'),
          actionButton('编辑', () => edit(entry), null, '编辑 ' + entry.name),
          actionButton('删除', () => remove(entry), 'remove', '删除 ' + entry.name),
        );
        row.append(tile, details, actions);
        list.append(row);
      }
    }

    function setBusy(busy) {
      el('save').disabled = busy;
      el('cancel-edit').disabled = busy;
      el('confirm-delete').disabled = busy;
      el('cancel-delete').disabled = busy;
    }

    el('add').addEventListener('click', () => edit(null));
    filter.addEventListener('input', render);
    filter.addEventListener('keydown', (event) => {
      if (event.isComposing || event.keyCode === 229 || !filtered.length) return;
      if (event.key !== 'Enter' && event.key !== 'ArrowDown') return;
      event.preventDefault();
      if (event.key === 'Enter' && filtered.length === 1) send('open', { id: filtered[0].id });
      else el('list').querySelector('button.primary')?.focus();
    });
    address.addEventListener('input', passwordHint);
    rememberPassword.addEventListener('change', () => {
      if (!rememberPassword.checked) password.value = '';
      passwordHint();
    });
    el('cancel-edit').addEventListener('click', () => editor.close());
    el('cancel-delete').addEventListener('click', () => deletion.close());
    editor.addEventListener('close', () => { password.value = ''; editing = null; });
    for (const dialog of [editor, deletion]) {
      dialog.addEventListener('cancel', (event) => { if (pending) event.preventDefault(); });
    }
    el('editor-form').addEventListener('submit', (event) => {
      event.preventDefault();
      if (pending) return;
      const name = el('name').value.trim();
      const url = parseAddress(address.value);
      if (!name) { message('editor-error', '请填写应用名称。'); return; }
      if (!url) { message('editor-error', '请填写有效的服务地址。地址不能包含账号、密码、查询参数或片段。'); return; }
      if (rememberPassword.checked && url.protocol !== 'https:') {
        message('editor-error', '记住密码仅适用于 HTTPS 地址。');
        return;
      }
      pending = 'save';
      setBusy(true);
      send('save', {
        id: editing?.id || null, name, url: url.href, remember_login: el('remember-login').checked,
        remember_password: rememberPassword.checked, password: rememberPassword.checked && password.value ? password.value : null,
        fit_window: el('fit-window').checked, close_to_tray: el('close-to-tray').checked,
      });
      password.value = '';
    });
    el('confirm-delete').addEventListener('click', () => {
      if (pending || !deleting) return;
      pending = 'delete';
      setBusy(true);
      send('delete', { id: deleting });
    });

    window.keyholeRefresh = ({ entries: updated, error }) => {
      entries = updated;
      render();
      if (error && pending) {
        message(pending === 'save' ? 'editor-error' : 'delete-error', error);
        pending = null;
        setBusy(false);
      } else if (error) {
        message('notice', error);
        el('notice').classList.remove('success');
      }
    };
    window.keyholeCompleted = (type) => {
      if (type === 'shortcut' || type === 'start_menu') {
        message('notice', type === 'start_menu' ? '已添加到开始菜单，可按 Win 键搜索应用名称。' : '已创建桌面快捷方式。');
        el('notice').classList.add('success');
      } else if (pending === type) {
        if (type === 'save') editor.close();
        if (type === 'delete') deletion.close();
        pending = null;
        setBusy(false);
        message('notice', null);
      }
    };
    send('ready');
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start, { once: true });
  else start();
})();
