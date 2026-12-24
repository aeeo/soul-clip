/* soul 粘贴板 · Windows 面板
 * 页面只调用本应用自己的 Tauri command；业务与真实状态在 Rust 核心。
 * 不访问网络、不引第三方脚本。
 */
(() => {
  const invoke = (command, args) => window.__TAURI__.core.invoke(command, args ?? {});
  const listen = (name, handler) => window.__TAURI__.event.listen(name, handler);

  const panel = document.getElementById('panel');
  const recordingState = document.getElementById('recordingState');
  const pauseButton = document.getElementById('pauseButton');
  const pauseIcon = document.getElementById('pauseIcon');
  const searchInput = document.getElementById('searchInput');
  const clearSearch = document.getElementById('clearSearch');
  const history = document.getElementById('history');
  const emptyState = document.getElementById('emptyState');
  const noResultsState = document.getElementById('noResultsState');
  const secureState = document.getElementById('secureState');
  const pauseBanner = document.getElementById('pauseBanner');
  const pauseText = document.getElementById('pauseText');
  const hotkeyBanner = document.getElementById('hotkeyBanner');
  const hotkeyBannerText = document.getElementById('hotkeyBannerText');
  const permissionBanner = document.getElementById('permissionBanner');
  const settings = document.getElementById('settings');
  const hotkeySelect = document.getElementById('hotkeySelect');
  const hotkeyDesc = document.getElementById('hotkeyDesc');
  const hotkeyErrorRow = document.getElementById('hotkeyErrorRow');
  const hotkeyErrorText = document.getElementById('hotkeyErrorText');
  const excludedChips = document.getElementById('excludedChips');
  const excludeForm = document.getElementById('excludeForm');
  const excludeInput = document.getElementById('excludeInput');
  const resumeRow = document.getElementById('resumeRow');
  const resumeDesc = document.getElementById('resumeDesc');
  const capacityValue = document.getElementById('capacityValue');
  const usageDesc = document.getElementById('usageDesc');
  const usageValue = document.getElementById('usageValue');
  const usageBar = document.getElementById('usageBar');
  const dataDir = document.getElementById('dataDir');
  const versionLabel = document.getElementById('versionLabel');
  const confirmModal = document.getElementById('confirmModal');
  const toast = document.getElementById('toast');

  const state = {
    query: '',
    kind: 'all',
    items: [],
    counts: { all: 0, text: 0, rich: 0, image: 0, file: 0 },
    status: null,
    total: 0,
    selectedId: null,
    pendingSelectId: null,
    settingsOpen: false,
    confirmOpen: false,
    refreshSerial: 0,
    toastTimer: 0,
    searchTimer: 0,
    polling: null,
    lastFocusAt: 0,
  };

  const filterButtons = [...document.querySelectorAll('[data-filter]')];
  const media = window.matchMedia('(prefers-color-scheme: dark)');

  function applyTheme() {
    panel.dataset.theme = media.matches ? 'dark' : 'light';
  }

  function escapeHtml(value) {
    return String(value ?? '')
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
  }

  function showToast(message) {
    toast.textContent = message;
    toast.dataset.visible = 'true';
    window.clearTimeout(state.toastTimer);
    state.toastTimer = window.setTimeout(() => {
      toast.dataset.visible = 'false';
    }, 2400);
  }

  async function call(command, args) {
    try {
      return await invoke(command, args);
    } catch (error) {
      const message = typeof error === 'string' ? error : error?.message || String(error);
      showToast(message);
      throw error;
    }
  }

  function parseTime(value) {
    const date = new Date(value);
    return Number.isNaN(date.getTime()) ? null : date;
  }

  function relativeTime(value) {
    const date = parseTime(value);
    if (!date) return '';
    const seconds = Math.max(0, Math.floor((Date.now() - date.getTime()) / 1000));
    if (seconds < 45) return '刚刚';
    if (seconds < 3600) return `${Math.max(1, Math.round(seconds / 60))} 分钟前`;
    if (seconds < 86400) return `${Math.round(seconds / 3600)} 小时前`;
    const now = new Date();
    const sameYear = date.getFullYear() === now.getFullYear();
    const month = date.getMonth() + 1;
    const day = date.getDate();
    const hour = String(date.getHours()).padStart(2, '0');
    const minute = String(date.getMinutes()).padStart(2, '0');
    return `${sameYear ? '' : `${date.getFullYear()}年`}${month}月${day}日 ${hour}:${minute}`;
  }

  function remainingText(status) {
    if (!status?.paused) return '';
    if (status.untilRestart) return '暂停到 GUI 重启';
    if (status.pausedUntil) {
      const seconds = Math.max(0, Math.floor(status.pausedUntil - Date.now() / 1000));
      if (seconds <= 30) return '即将恢复';
      const minutes = Math.ceil(seconds / 60);
      return `${minutes} 分钟后恢复`;
    }
    return '已暂停';
  }

  function formatBytes(bytes) {
    if (!Number.isFinite(bytes)) return '—';
    if (bytes < 1024) return `${bytes} B`;
    if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
    return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  }

  function sourceName(item) {
    return item.source?.name || item.source?.bundle || '未知来源';
  }

  function sourceCategory(item) {
    const raw = `${item.source?.bundle || ''} ${item.source?.name || ''}`.toLowerCase();
    if (/(cmd|powershell|pwsh|windowsterminal|terminal|mintty|bash|warp|iterm)/.test(raw)) return 'terminal';
    if (/(chrome|msedge|edge|firefox|brave|arc|opera|safari|vivaldi)/.test(raw)) return 'browser';
    if (/(code|vscode|cursor|idea|webstorm|pycharm|sublime|notepad\+\+)/.test(raw)) return 'editor';
    if (/(explorer|finder|files)/.test(raw)) return 'finder';
    if (/(wechat|weixin|qq|telegram|slack|discord|teams)/.test(raw)) return 'chat';
    if (/(notepad|notes|onenote|obsidian|typora)/.test(raw)) return 'notes';
    if (/(snippingtool|screenshot|截屏|sharex|snipaste)/.test(raw)) return 'capture';
    return '';
  }

  function sourceMark(item) {
    const name = sourceName(item).trim();
    if (!name) return '•';
    if (sourceCategory(item) === 'terminal') return '>_';
    return [...name][0].toUpperCase();
  }

  function kindLabel(kind) {
    if (kind === 'html' || kind === 'rtf') return '富文本';
    return '';
  }

  function metaParts(item) {
    const parts = [sourceName(item)];
    if (item.kind === 'image' && item.meta && item.meta.width && item.meta.height) {
      parts.push(`${item.meta.width} × ${item.meta.height}`);
    }
    if (item.kind === 'file' && item.meta && item.meta.files) {
      parts.push(`${item.meta.files} 个文件`);
    }
    if (item.truncated) parts.push('已截断');
    parts.push(relativeTime(item.updatedAt || item.createdAt));
    return parts.filter(Boolean);
  }

  function rowTemplate(item) {
    const selected = item.id === state.selectedId;
    const rich = kindLabel(item.kind);
    const sourceIcon =
      typeof item.source?.icon === 'string' && item.source.icon.startsWith('data:image/')
        ? item.source.icon
        : '';
    const badgeClass = sourceIcon ? 'source-badge has-icon' : 'source-badge';
    const badgeContent = sourceIcon
      ? `<img class="source-icon" src="${escapeHtml(sourceIcon)}" alt="" loading="lazy" />`
      : escapeHtml(sourceMark(item));
    const thumb =
      item.kind === 'image' && item.thumb
        ? `<img class="image-thumb" src="${escapeHtml(item.thumb)}" alt="" loading="lazy" />`
        : item.kind === 'image'
          ? '<span class="image-thumb" aria-hidden="true"></span>'
          : '';
    const sourceLabel = escapeHtml(sourceName(item));
    return `
      <li class="item" data-id="${item.id}" role="option" aria-selected="${selected}" tabindex="-1">
        <span class="${badgeClass}" data-source="${escapeHtml(sourceCategory(item))}" aria-label="来源：${sourceLabel}" title="来源：${sourceLabel}">${badgeContent}</span>
        ${thumb}
        <div class="item-main">
          <div class="preview-line">
            <p class="preview">${escapeHtml(item.preview || '（空白）')}</p>
            ${rich ? `<span class="kind-dot"><svg aria-hidden="true"><use href="#i-text"></use></svg>${rich}</span>` : ''}
          </div>
          <p class="meta">${metaParts(item).map(escapeHtml).join(' <span class="sep">·</span> ')}</p>
        </div>
        <div class="item-side">
          <button class="pin-toggle" type="button" data-row-action="pin" aria-label="${item.pinned ? '取消固定' : '固定'}" aria-pressed="${item.pinned}" title="${item.pinned ? '取消固定' : '固定'}">
            <svg aria-hidden="true"><use href="#i-pin"></use></svg>
          </button>
          <button class="delete-toggle" type="button" data-row-action="delete" aria-label="删除" title="删除">
            <svg aria-hidden="true"><use href="#i-trash"></use></svg>
          </button>
        </div>
      </li>
    `;
  }

  function visibleItems() {
    return state.items;
  }

  function ensureSelection(list, preferId = null) {
    if (!list.length) {
      state.selectedId = null;
      return false;
    }
    const wanted = preferId ?? state.selectedId;
    if (wanted && list.some((item) => item.id === wanted)) {
      state.selectedId = wanted;
      return false;
    }
    const changed = state.selectedId !== list[0].id;
    state.selectedId = list[0].id;
    return changed;
  }

  function renderExcluded(status) {
    excludedChips.innerHTML = (status.excludedApps || [])
      .map(
        (app) => `
          <span class="app-chip">${escapeHtml(app)}
            <button type="button" data-exclude-remove="${escapeHtml(app)}" aria-label="从排除名单移除 ${escapeHtml(app)}">
              <svg aria-hidden="true"><use href="#i-close"></use></svg>
            </button>
          </span>`,
      )
      .join('');
  }

  function renderSettings(status) {
    if (!status) return;
    const hotkey = status.hotkey || 'ctrl+shift+v';
    if (![...hotkeySelect.options].some((option) => option.value === hotkey)) {
      const option = document.createElement('option');
      option.value = hotkey;
      option.textContent = hotkeyLabel(hotkey);
      hotkeySelect.append(option);
    }
    hotkeySelect.value = hotkey;
    hotkeyDesc.textContent = status.hotkeyRegistered
      ? '在任意应用里呼出粘贴板'
      : '当前组合被占用，换一个组合后立即生效';
    hotkeyErrorRow.hidden = status.hotkeyRegistered;
    hotkeyErrorText.textContent = `「${hotkeyLabel(hotkey)}」没有注册成功，可能已被其他工具占用`;
    document.getElementById('pasteStatus').textContent = status.accessibility ? '系统输入' : '仅复制';
    document.getElementById('pasteStatus').classList.toggle('warn', !status.accessibility);
    renderExcluded(status);
    resumeRow.hidden = !status.paused;
    resumeDesc.textContent = status.paused ? remainingText(status) : '';
    capacityValue.textContent = `${status.capacityItems} 条 · ${formatBytes(status.capacityBytes)}`;
    const usageRatio = status.capacityBytes > 0 ? Math.min(100, (status.usageBytes / status.capacityBytes) * 100) : 0;
    usageBar.style.setProperty('--used', `${usageRatio.toFixed(1)}%`);
    usageDesc.textContent = `${status.count} 条记录 · 条目内容、图片与缩略图`;
    usageValue.textContent = formatBytes(status.usageBytes);
    dataDir.textContent = status.dataDir;
    versionLabel.textContent = `soul 粘贴板 ${status.versionString}`;
  }

  function hotkeyLabel(value) {
    return String(value || '')
      .split('+')
      .map((part) => {
        const key = part.trim();
        if (key.toLowerCase() === 'ctrl') return 'Ctrl';
        if (key.toLowerCase() === 'alt') return 'Alt';
        if (key.toLowerCase() === 'shift') return 'Shift';
        if (key.toLowerCase() === 'space') return 'Space';
        if (key.toLowerCase() === 'cmd' || key.toLowerCase() === 'command') return '⌘';
        if (key.length === 1) return key.toUpperCase();
        return key;
      })
      .join(' + ');
  }

  function applySnapshot(snapshot) {
    state.status = snapshot.status;
    state.items = snapshot.items || [];
    state.total = snapshot.total || 0;
    state.counts = snapshot.counts || state.counts;
    if (Array.isArray(snapshot.status?.excludedApps)) {
      // 设置页在用，状态页不需要额外副本。
    }

    applyTheme();
    const status = snapshot.status;
    const secure = Boolean(status?.secureInput);
    const paused = Boolean(status?.paused);
    panel.classList.toggle('is-secure', secure);
    panel.classList.toggle('is-paused', paused);
    recordingState.textContent = secure ? '安全输入中' : paused ? '已暂停记录' : '正在记录';
    pauseButton.setAttribute('aria-label', paused ? '恢复记录' : '暂停记录');
    pauseButton.title = paused ? '恢复记录' : '暂停记录';
    pauseIcon.innerHTML = `<use href="#${paused ? 'i-play' : 'i-pause'}"></use>`;

    const keyLabel = hotkeyLabel(status?.hotkey || 'ctrl+shift+v');
    document.getElementById('hotkeyBadge').textContent = keyLabel;
    pauseBanner.hidden = !paused || secure;
    pauseText.textContent = paused
      ? `已暂停记录 · ${remainingText(status)}`
      : '已暂停记录';
    if (secure) {
      history.innerHTML = '';
      history.hidden = true;
      emptyState.hidden = true;
      noResultsState.hidden = true;
      secureState.hidden = false;
      renderSettings(status);
      return;
    }
    secureState.hidden = true;

    const hotkeyMissing = status && status.hotkeyRegistered === false;
    hotkeyBanner.hidden = !hotkeyMissing;
    hotkeyBannerText.textContent = `「${keyLabel}」全局快捷键没有注册成功，可能已被其他工具占用。`;
    permissionBanner.hidden = !(status && status.accessibility === false);

    document.querySelectorAll('[data-count]').forEach((element) => {
      const key = element.dataset.count;
      const value = Number(state.counts?.[key] ?? 0);
      element.textContent = String(value);
    });
    filterButtons.forEach((button) => {
      button.setAttribute('aria-pressed', String(button.dataset.filter === state.kind));
    });
    clearSearch.hidden = !state.query;
    if (searchInput.value !== state.query) searchInput.value = state.query;

    const hasFilter = Boolean(state.query.trim()) || state.kind !== 'all';
    const noResults = state.items.length === 0 && state.counts.all > 0 && hasFilter;
    const isEmpty = state.items.length === 0 && state.counts.all === 0;
    history.hidden = noResults || isEmpty;
    emptyState.hidden = !isEmpty;
    noResultsState.hidden = !noResults;
    if (noResults || isEmpty) {
      history.innerHTML = '';
    } else {
      const preferred = state.pendingSelectId;
      const selectionChanged = ensureSelection(state.items, preferred);
      state.pendingSelectId = null;
      const pinned = state.items.filter((item) => item.pinned);
      const recent = state.items.filter((item) => !item.pinned);
      const sections = [];
      if (pinned.length) {
        sections.push(
          `<div class="section-title">固定</div><ol class="item-list" role="listbox" aria-label="固定的记录">${pinned
            .map(rowTemplate)
            .join('')}</ol>`,
        );
      }
      if (recent.length) {
        sections.push(
          `<div class="section-title">${pinned.length ? '最近' : '全部记录'}</div><ol class="item-list" role="listbox" aria-label="最近的记录">${recent
            .map(rowTemplate)
            .join('')}</ol>`,
        );
      }
      history.innerHTML = sections.join('');
      if (selectionChanged && state.selectedId) {
        history.querySelector(`[data-id="${state.selectedId}"]`)?.scrollIntoView({ block: 'nearest' });
      }
    }
    renderSettings(status);
    settings.dataset.open = String(state.settingsOpen);
    confirmModal.hidden = !state.confirmOpen;
  }

  async function refresh(options = {}) {
    const serial = ++state.refreshSerial;
    const args = {
      query: state.query.trim() || null,
      kind: state.kind === 'all' ? null : state.kind,
      limit: 120,
      selectId: state.pendingSelectId ?? null,
    };
    let snapshot;
    try {
      snapshot = await invoke('ui_snapshot', { args });
    } catch (error) {
      if (!options.quiet) showToast(`无法读取历史：${error}`);
      return;
    }
    if (serial !== state.refreshSerial) return;
    applySnapshot(snapshot);
  }

  async function takeFocus() {
    let focus = null;
    try {
      focus = await invoke('ui_take_focus');
    } catch (error) {
      showToast(`无法读取焦点请求：${error}`);
      return;
    }
    if (!focus) {
      state.lastFocusAt = Date.now();
      await refresh();
      focusSearch();
      return;
    }
    if (typeof focus.query === 'string' && focus.query.trim()) {
      state.query = focus.query;
      searchInput.value = focus.query;
      state.kind = 'all';
    }
    if (focus.selectId !== null && focus.selectId !== undefined) {
      state.pendingSelectId = focus.selectId;
      state.kind = 'all';
    }
    state.settingsOpen = Boolean(focus.settings);
    settings.dataset.open = String(state.settingsOpen);
    state.lastFocusAt = Date.now();
    await refresh();
    if (!state.settingsOpen) focusSearch();
    else document.querySelector('.back-button')?.focus();
  }

  function focusSearch() {
    searchInput.focus({ preventScroll: true });
    const end = searchInput.value.length;
    try {
      searchInput.setSelectionRange(end, end);
    } catch {
      // type=search 在个别 WebView 版本不支持 setSelectionRange；焦点仍然保留。
    }
  }

  function setSettingsOpen(open) {
    state.settingsOpen = open;
    settings.dataset.open = String(open);
    if (open) {
      renderSettings(state.status);
      document.querySelector('.back-button')?.focus();
    } else {
      focusSearch();
      refresh();
    }
  }

  async function selectRow(id) {
    if (state.selectedId === id) return;
    state.selectedId = id;
    history.querySelectorAll('.item').forEach((row) => {
      row.setAttribute('aria-selected', String(Number(row.dataset.id) === id));
    });
    history.querySelector(`[data-id="${id}"]`)?.scrollIntoView({ block: 'nearest' });
  }

  async function pasteSelected(plain) {
    if (!state.selectedId) return;
    try {
      await call('ui_paste', { args: { id: state.selectedId, plain } });
    } catch {
      // call 已经给出 toast。
    }
  }

  async function togglePin(id, pinned) {
    try {
      await call('ui_pin', { args: { id, pinned } });
      showToast(pinned ? '已固定；固定项不会被自动清理' : '已取消固定');
      await refresh();
    } catch {
      // toast 已显示
    }
  }

  async function deleteItem(id) {
    try {
      await call('ui_delete', { args: { id } });
      if (state.selectedId === id) state.selectedId = null;
      showToast('已删除这条记录');
      await refresh();
    } catch {
      // toast 已显示
    }
  }

  async function pauseFor(minutes) {
    try {
      await call('ui_pause', { args: { minutes, untilRestart: false } });
      showToast(`已暂停记录 ${minutes >= 60 ? '1 小时' : `${minutes} 分钟`}`);
      await refresh();
    } catch {
      // toast 已显示
    }
  }

  async function pauseUntilRestart() {
    try {
      await call('ui_pause', { args: { minutes: null, untilRestart: true } });
      showToast('已暂停记录，直到 GUI 重启');
      await refresh();
    } catch {
      // toast 已显示
    }
  }

  async function resume() {
    try {
      await call('ui_resume');
      showToast('已恢复记录');
      await refresh();
    } catch {
      // toast 已显示
    }
  }

  async function clearUnpinned() {
    try {
      const report = await call('ui_clear');
      state.confirmOpen = false;
      confirmModal.hidden = true;
      showToast(`已清空 ${report.deleted} 条未固定记录；固定项保留`);
      await refresh();
    } catch {
      // toast 已显示
    }
  }

  async function changeHotkey(value) {
    try {
      await call('ui_set_hotkey', { args: { hotkey: value } });
      showToast(`全局快捷键已改为 ${hotkeyLabel(value)}`);
      await refresh();
    } catch (error) {
      hotkeySelect.value = state.status?.hotkey || 'ctrl+shift+v';
      // call 已经给出 toast。
      void error;
    }
  }

  async function setExcludedApps(apps) {
    try {
      await call('ui_set_excluded', { args: { apps } });
      await refresh();
    } catch {
      // toast 已显示
    }
  }

  async function addExcludedApp() {
    const value = excludeInput.value.trim();
    if (!value) {
      showToast('输入应用名或进程名，例如 KeePassXC');
      return;
    }
    const current = state.status?.excludedApps || [];
    if (current.some((app) => app.toLowerCase() === value.toLowerCase())) {
      showToast('这个应用已经在排除名单里');
      return;
    }
    excludeInput.value = '';
    await setExcludedApps([...current, value]);
    showToast(`已排除「${value}」`);
  }

  function handleKeydown(event) {
    if (event.isComposing) return;
    const target = event.target;
    const inSettings = Boolean(target.closest?.('.settings')) || state.settingsOpen;
    if (event.key === 'Escape') {
      if (state.confirmOpen) {
        state.confirmOpen = false;
        confirmModal.hidden = true;
        return;
      }
      if (inSettings) {
        setSettingsOpen(false);
        event.preventDefault();
        return;
      }
      if (state.query) {
        state.query = '';
        searchInput.value = '';
        refresh();
        event.preventDefault();
        return;
      }
      call('ui_hide').catch(() => {});
      return;
    }
    if (inSettings) return;
    if (state.confirmOpen) return;

    const list = visibleItems();
    if (event.key === 'Enter' && !event.shiftKey) {
      if (target === searchInput || target === document.body) {
        event.preventDefault();
        pasteSelected(event.ctrlKey);
      }
      return;
    }
    if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
      if (!list.length) return;
      if (target !== searchInput && target !== document.body) return;
      event.preventDefault();
      const current = list.findIndex((item) => item.id === state.selectedId);
      const delta = event.key === 'ArrowDown' ? 1 : -1;
      const next = Math.min(list.length - 1, Math.max(0, (current < 0 ? 0 : current) + delta));
      selectRow(list[next].id);
      return;
    }
    if (event.key.toLowerCase() === 'p' && event.ctrlKey && !event.altKey && !event.shiftKey) {
      if (state.selectedId) {
        event.preventDefault();
        const item = list.find((entry) => entry.id === state.selectedId);
        if (item) togglePin(item.id, !item.pinned);
      }
      return;
    }
    if (event.key === 'Delete' || (event.key === 'Backspace' && target === searchInput && !searchInput.value)) {
      if (state.selectedId) {
        event.preventDefault();
        deleteItem(state.selectedId);
      }
    }
  }

  function bindUi() {
    searchInput.addEventListener('input', () => {
      state.query = searchInput.value;
      clearSearch.hidden = !state.query;
      window.clearTimeout(state.searchTimer);
      state.searchTimer = window.setTimeout(() => refresh(), 90);
    });

    clearSearch.addEventListener('click', () => {
      state.query = '';
      searchInput.value = '';
      clearSearch.hidden = true;
      refresh();
      focusSearch();
    });

    filterButtons.forEach((button) => {
      button.addEventListener('click', () => {
        state.kind = button.dataset.filter;
        refresh();
      });
    });

    history.addEventListener('click', (event) => {
      const row = event.target.closest('.item');
      if (!row) return;
      const id = Number(row.dataset.id);
      const action = event.target.closest('[data-row-action]')?.dataset.rowAction;
      if (action === 'pin') {
        const item = state.items.find((entry) => entry.id === id);
        if (item) togglePin(id, !item.pinned);
        return;
      }
      if (action === 'delete') {
        deleteItem(id);
        return;
      }
      selectRow(id);
    });

    history.addEventListener('dblclick', (event) => {
      const row = event.target.closest('.item');
      if (!row) return;
      const id = Number(row.dataset.id);
      if (id !== state.selectedId) selectRow(id);
      pasteSelected(false);
    });

    document.addEventListener('click', (event) => {
      const target = event.target;
      const action = target.closest('[data-action]')?.dataset.action;
      if (action) {
        switch (action) {
          case 'pause':
            if (state.status?.paused) resume();
            else pauseFor(15);
            break;
          case 'resume':
            resume();
            break;
          case 'settings':
            setSettingsOpen(true);
            break;
          case 'back':
            setSettingsOpen(false);
            break;
          case 'hide':
            call('ui_hide').catch(() => {});
            break;
          case 'reset-search':
            state.query = '';
            searchInput.value = '';
            state.kind = 'all';
            refresh();
            focusSearch();
            break;
          case 'pause-15':
            pauseFor(15);
            break;
          case 'pause-60':
            pauseFor(60);
            break;
          case 'pause-restart':
            pauseUntilRestart();
            break;
          case 'confirm-cancel':
            state.confirmOpen = false;
            confirmModal.hidden = true;
            break;
          case 'confirm-clear':
            clearUnpinned();
            break;
          default:
            break;
        }
        return;
      }

      const remove = target.closest('[data-exclude-remove]');
      if (remove) {
        const name = remove.dataset.excludeRemove;
        const current = state.status?.excludedApps || [];
        setExcludedApps(current.filter((app) => app !== name));
        showToast(`已从排除名单移除「${name}」`);
        return;
      }

      if (target.closest('#clearUnpinned')) {
        state.confirmOpen = true;
        confirmModal.hidden = false;
      }
    });

    hotkeySelect.addEventListener('change', () => changeHotkey(hotkeySelect.value));
    excludeForm.addEventListener('submit', (event) => {
      event.preventDefault();
      addExcludedApp();
    });
    confirmModal.addEventListener('click', (event) => {
      if (event.target === confirmModal) {
        state.confirmOpen = false;
        confirmModal.hidden = true;
      }
    });

    document.addEventListener('keydown', handleKeydown);
    media.addEventListener('change', applyTheme);
    window.addEventListener('blur', () => {
      // 面板失去焦点时不需要额外动作；隐藏与否由 Rust 侧决定。
    });
  }

  async function bindBackendEvents() {
    await listen('panel-shown', () => {
      takeFocus();
    });
    await listen('history-changed', () => {
      if (!state.settingsOpen) refresh({ quiet: true });
    });
    await listen('paste-failed', (event) => {
      const message = typeof event.payload === 'string' ? event.payload : event.payload?.message || '自动粘贴失败';
      showToast(message);
      takeFocus();
    });
    await listen('toast', (event) => {
      const message = typeof event.payload === 'string' ? event.payload : event.payload?.message || '';
      if (message) showToast(message);
    });
  }

  async function boot() {
    applyTheme();
    bindUi();
    await bindBackendEvents().catch(() => {});
    await refresh();
    await takeFocus();
    state.polling = window.setInterval(() => {
      if (state.settingsOpen || state.confirmOpen) return;
      if (document.hidden) return;
      refresh({ quiet: true });
    }, 1100);
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', boot);
  } else {
    boot();
  }
})();
