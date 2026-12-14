window.__ModuleLoader__.load({ id: 'dsh-status-hud', factory: (require) => {
  const CONFIG_ENDPOINT = '/plugins/dsh-status-hud/config'
  const EVENTS_ENDPOINT = '/plugins/dsh-status-hud/events'
  const SNAPSHOT_ENDPOINT = '/plugins/dsh-status-hud/snapshot'
  const WINDOW_ENDPOINT = '/plugins/dsh-status-hud/window'

  // Diagnostic channel: a boot or activation failure posts its own text as a
  // row, so the Host can report what went wrong without browser devtools.
  const reportStage = (stage, detail) => {
    try {
      const title = (detail ? stage + ': ' + detail : stage).slice(0, 150)
      fetch(SNAPSHOT_ENDPOINT, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        cache: 'no-store',
        body: JSON.stringify({
          sessions: [{ id: '__client-boot__', title, state: 'running', detail: '', updatedAt: Date.now() }],
          counts: { active: 1, unread: 0, total: 1 },
        }),
      }).catch(() => {})
    } catch {}
  }

  let module
  let exports
  let React
  let useEffect
  let useRef
  let useState
  try {
    module = { exports: {} }
    exports = module.exports
    React = require('react')
    useEffect = React.useEffect
    useRef = React.useRef
    useState = React.useState
  } catch (error) {
    reportStage('BOOT ERROR', String((error && error.stack) || error))
    throw error
  }

  const STATE_RANK = { waiting: 0, running: 1, error: 2, done: 3 }

  // Optional service lookup: the Web client must keep working when a profile
  // ships without one of the services this plugin prefers.
  function service(ctx, name) {
    try {
      return typeof ctx.get === 'function' ? ctx.get(name) : ctx[name]
    } catch {
      return undefined
    }
  }

  // The green "finished, not viewed yet" dot is private state of the Web
  // client's ui-session service: no public method clears one reminder, it is
  // dropped only when the session becomes the main view (that is what opening
  // it does). The store and its publisher survive minification under these
  // names, so a plugin may edit the set directly and republish — that is the
  // only way to clear a dot without switching the user's view. Both are probed
  // before the HUD offers the gesture.
  function unreadStore(ctx) {
    const ui = service(ctx, 'uiSession')
    const ids = ui?.completionUnread
    if (!(ids instanceof Set)) return null
    if (typeof ui.publishStatus !== 'function') return null
    return { ui, ids }
  }

  // DSH 0.3 moved the reminder to Host reading records shared by every client:
  // `uiSession.sessionStatus.reading.mark(sessionId, unread)` writes it there.
  // The 0.2 private Set above is kept as the fallback for older hosts.
  function readingModel(ctx) {
    const status = service(ctx, 'uiSession')?.sessionStatus
    const reading = status?.reading
    if (reading && typeof reading.mark === 'function') return reading
    return null
  }

  function canDismiss(ctx) {
    return unreadStore(ctx) !== null || readingModel(ctx) !== null
  }

  function dismissUnread(ctx, sessionId) {
    backgroundCompletions.delete(String(sessionId))
    seenOnScreen.delete(String(sessionId))
    const reading = readingModel(ctx)
    if (reading) {
      // Host-confirmed, so other clients see it too; the promise settles later
      // and the next snapshot reflects the Host's answer.
      Promise.resolve(reading.mark(String(sessionId), false)).catch(() => {})
      return true
    }
    const store = unreadStore(ctx)
    if (!store) return false
    try {
      store.ids.delete(String(sessionId))
      store.ui.publishStatus()
      return true
    } catch {
      return false
    }
  }

  // DSH only keeps its green "finished" dot for sessions that are *not* the main
  // view, so the session the user happens to have open finishes silently when the
  // window is in the background — it is treated as already read although nobody
  // looked at it. Remember those completions here and keep listing them as
  // unread until the user actually moves on: focusing DSH (where the session is
  // already on screen) is not enough, only switching away from it, opening it
  // from the HUD or dismissing it counts. Works the same in the browser (the page
  // loses focus with its tab).
  const backgroundCompletions = new Set()
  // Finished rows the user has had on screen while DSH was focused; they become
  // "read" once the user switches to another session.
  const seenOnScreen = new Set()
  const lastRunningState = new Map()

  function isDocumentFocused() {
    try {
      if (typeof document === 'undefined' || typeof document.hasFocus !== 'function') return true
      return document.hasFocus()
    } catch {
      return true
    }
  }

  function isMainView(row) {
    const retained = row?.retainedBy?.mainView
    return typeof retained === 'number' ? retained > 0 : Boolean(retained)
  }

  // Compare this sweep with the previous one: a session that stops running while
  // the page is unfocused and that DSH itself does not flag becomes a reminder.
  function trackCompletions(ctx) {
    const list = service(ctx, 'sessions')?.list?.getSnapshot?.()
    if (!list?.byId) return
    let status = null
    try { status = service(ctx, 'uiSession')?.sessionStatus?.getSnapshot?.() ?? null } catch { status = null }
    const focused = isDocumentFocused()
    const ids = Array.isArray(list.ids) ? list.ids : Object.keys(list.byId)
    const next = new Map()
    for (const id of ids) {
      const row = list.byId[id]
      if (!row || row.origin === 'subagent' || row.blank) continue
      const state = status?.get?.(id)
      const running = state?.running ?? row.running === true
      next.set(id, running)
      if (running) {
        backgroundCompletions.delete(id)
        seenOnScreen.delete(id)
        continue
      }
      if (lastRunningState.get(id) === true && !focused && state?.completionUnread !== true) {
        backgroundCompletions.add(id)
      }
      if (!backgroundCompletions.has(id)) continue
      const onScreen = isMainView(row)
      if (focused && onScreen) {
        // The user is back with that session in front of them. Keep the reminder
        // until they switch away; simply returning to DSH must not clear it.
        seenOnScreen.add(id)
      } else if (!onScreen && seenOnScreen.has(id)) {
        // Switched to another session: that is the user moving on.
        backgroundCompletions.delete(id)
        seenOnScreen.delete(id)
      }
    }
    for (const id of [...backgroundCompletions]) {
      if (!next.has(id)) { backgroundCompletions.delete(id); seenOnScreen.delete(id) }
    }
    for (const id of [...seenOnScreen]) if (!backgroundCompletions.has(id)) seenOnScreen.delete(id)
    lastRunningState.clear()
    for (const [id, running] of next) lastRunningState.set(id, running)
  }

  // The floating window lives outside the Web page, so the page reports the
  // already-filtered rows: running sessions plus finished-but-unviewed ones.
  // `completionUnread` is the Web client's own green "done" reminder bit.
  function collectSnapshot(ctx) {
    const sessions = service(ctx, 'sessions')
    const list = sessions?.list?.getSnapshot?.()
    if (!list || !list.byId) return null
    const uiSession = service(ctx, 'uiSession')
    let status = null
    try { status = uiSession?.sessionStatus?.getSnapshot?.() ?? null } catch { status = null }
    const ids = Array.isArray(list.ids) ? list.ids : Object.keys(list.byId)
    const rows = []
    for (const id of ids) {
      const row = list.byId[id]
      if (!row || row.origin === 'subagent' || row.blank) continue
      const state = status?.get?.(id)
      const running = state?.running ?? row.running === true
      const unread = state?.completionUnread === true || backgroundCompletions.has(id)
      const pending = state?.pendingInteraction
      if (!running && !unread) continue
      const kind = pending?.kind
      const stateName = pending ? 'waiting' : running ? 'running' : 'done'
      const detail = pending
        ? kind === 'approval' ? '等待审批'
          : kind === 'question' ? '等待回答'
            : '等待确认'
        : running ? '进行中' : '已完成，待查看'
      rows.push({
        id: String(id),
        title: String(row.displayTitle || row.title || '未命名会话').slice(0, 160),
        state: stateName,
        detail,
        updatedAt: Number(row.updatedAt) || 0,
      })
    }
    rows.sort((left, right) =>
      (STATE_RANK[left.state] ?? 9) - (STATE_RANK[right.state] ?? 9)
      || right.updatedAt - left.updatedAt)
    return {
      sessions: rows,
      counts: {
        active: rows.filter((row) => row.state !== 'done').length,
        unread: rows.filter((row) => row.state === 'done').length,
        total: rows.length,
      },
      capabilities: { dismiss: canDismiss(ctx), backgroundReminder: true, hostReading: readingModel(ctx) !== null },
    }
  }

  function startReporter(ctx) {
    let timer = 0
    let last = ''
    let lastSentAt = 0
    let disposed = false
    const push = (force = false) => {
      if (disposed) return
      let next
      try {
        // Run-to-run comparison has to happen before the rows are built, so a
        // completion that lands while the page is in the background is still
        // turned into a reminder on this very sweep.
        trackCompletions(ctx)
        next = collectSnapshot(ctx)
      } catch { return }
      if (!next) return
      const body = JSON.stringify(next)
      if (!force && body === last) return
      last = body
      lastSentAt = Date.now()
      fetch(SNAPSHOT_ENDPOINT, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body,
        cache: 'no-store',
      }).catch(() => { last = '' })
    }
    const schedule = () => {
      if (disposed || timer) return
      timer = setTimeout(() => { timer = 0; push() }, 180)
    }
    const list = service(ctx, 'sessions')?.list
    const status = service(ctx, 'uiSession')?.sessionStatus
    let offList = null
    let offStatus = null
    try { offList = list?.subscribe?.(schedule) } catch {}
    try { offStatus = status?.subscribe?.(schedule) } catch {}
    // Focus changes decide whether a completion counts as "seen": republish as
    // soon as the page gains or loses focus instead of waiting for the sweep.
    const onFocusChange = () => schedule()
    try {
      window.addEventListener('focus', onFocusChange)
      window.addEventListener('blur', onFocusChange)
    } catch {}
    // The 1.5 s sweep catches services that appeared after apply(), the green
    // dot clearing when the user opens a session, and polling gaps. A 15 s
    // heartbeat keeps the snapshot alive across a Host restart even when the
    // data itself did not change.
    const sweep = setInterval(() => {
      push(false)
      if (Date.now() - lastSentAt > 15000) push(true)
    }, 1500)
    push()
    return {
      stop() {
        disposed = true
        clearTimeout(timer)
        clearInterval(sweep)
        try { offList?.() } catch {}
        try { offStatus?.() } catch {}
        try {
          window.removeEventListener('focus', onFocusChange)
          window.removeEventListener('blur', onFocusChange)
        } catch {}
      },
      force() {
        last = ''
        push(true)
      },
    }
  }

  // The floating window asks the host to open a session or to clear its unread
  // reminder; the host forwards it here and the Web client performs the real
  // work. Opening also clears the unread marker; dismissing clears it without
  // touching the current view.
  function startEventStream(ctx, handlers = {}) {
    if (typeof EventSource === 'undefined') return () => {}
    let source = null
    try { source = new EventSource(EVENTS_ENDPOINT) } catch { source = null }
    if (!source) return () => {}
    // A reconnected stream means the Host was restarted and may have lost the
    // in-memory snapshot: push the current rows again.
    source.onopen = () => { try { handlers.onReconnect?.() } catch {} }
    source.onmessage = (event) => {
      try {
        const message = JSON.parse(event.data)
        if (message.kind === 'open' && message.sessionId) {
          const id = String(message.sessionId)
          // Opening the session is the user seeing it: drop the reminder even
          // when DSH itself had already forgotten this completion.
          backgroundCompletions.delete(id)
          seenOnScreen.delete(id)
          const workspace = service(ctx, 'uiWorkspace')
          if (workspace?.openSession) workspace.openSession(message.sessionId)
          handlers.onOpened?.(id)
          return
        }
        if (message.kind === 'dismiss' && message.sessionId) {
          const id = String(message.sessionId)
          if (dismissUnread(ctx, id)) handlers.onDismiss?.(id)
          return
        }
        if (message.kind === 'reload') {
          // Asked from the floating window: a page reload is what makes a newly
          // installed or updated plugin half take effect.
          try { window.location.reload() } catch {}
          return
        }
      } catch {}
    }
    return () => { try { source.close() } catch {} }
  }

  const cardStyle = {
    listStyle: 'none', border: '1px solid var(--border-color, #d8d8d8)', borderRadius: 12,
    padding: 16, background: 'var(--surface-color, transparent)', display: 'grid', gap: 14,
  }
  const rowStyle = { display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: 20 }
  const selectStyle = { minWidth: 140, padding: '6px 10px', borderRadius: 8 }
  const buttonStyle = {
    padding: '5px 12px', borderRadius: 8, border: '1px solid var(--border-color, #d8d8d8)',
    background: 'transparent', color: 'inherit', cursor: 'pointer',
  }

  function Field({ label, hint, children }) {
    return React.createElement('label', { style: rowStyle },
      React.createElement('span', null,
        React.createElement('span', { style: { display: 'block', fontWeight: 600 } }, label),
        React.createElement('small', { style: { display: 'block', opacity: 0.65, marginTop: 3 } }, hint),
      ),
      children,
    )
  }

  const THEME_OPTIONS = [
    ['auto', '跟随系统'],
    ['dark', '深色'],
    ['light', '浅色'],
  ]
  const POSITION_OPTIONS = [
    ['top-right', '右上角'],
    ['top-left', '左上角'],
    ['bottom-right', '右下角'],
    ['bottom-left', '左下角'],
  ]

  function HudSettingsCard({ view } = {}) {
    const [status, setStatus] = useState('loading')
    const [value, setValue] = useState({})
    const [windowInfo, setWindowInfo] = useState(null)
    const [busy, setBusy] = useState(false)
    const patchSeq = useRef(0)
    const writable = status === 'ready' && !busy

    useEffect(() => {
      let active = true
      const read = () => {
        fetch(CONFIG_ENDPOINT, { cache: 'no-store' })
          .then(async (response) => {
            if (!response.ok) throw new Error(`settings request failed: ${response.status}`)
            return response.json()
          })
          .then((next) => {
            if (!active) return
            setValue(next)
            setWindowInfo(next.window ?? null)
            setStatus('ready')
          })
          .catch(() => { if (active) setStatus('unavailable') })
      }
      read()
      const timer = setInterval(() => {
        fetch(WINDOW_ENDPOINT, { cache: 'no-store' })
          .then((response) => (response.ok ? response.json() : null))
          .then((next) => { if (active && next) setWindowInfo(next.window ?? null) })
          .catch(() => {})
      }, 4000)
      return () => {
        active = false
        clearInterval(timer)
      }
    }, [])

    const write = async (field, next) => {
      const seq = ++patchSeq.current
      setBusy(true)
      try {
        const response = await fetch(CONFIG_ENDPOINT, {
          method: 'PATCH',
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ [field]: next }),
        })
        if (!response.ok) throw new Error(`settings write failed: ${response.status}`)
        const updated = await response.json()
        if (seq === patchSeq.current) {
          setValue(updated)
          setWindowInfo(updated.window ?? null)
          setStatus('ready')
        }
      } catch {
        if (seq === patchSeq.current) setStatus('unavailable')
      } finally {
        if (seq === patchSeq.current) setBusy(false)
      }
    }

    const windowAction = async (action) => {
      setBusy(true)
      try {
        const response = await fetch(WINDOW_ENDPOINT, {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ action }),
        })
        if (response.ok) {
          const next = await response.json()
          setWindowInfo(next.window ?? null)
          if (next.config) setValue(next.config)
        }
      } catch {}
      finally { setBusy(false) }
    }

    const running = windowInfo?.running === true
    return React.createElement(view === 'page' ? 'section' : 'li',
      { style: cardStyle, 'data-testid': 'dsh-status-hud-settings' },
      React.createElement('div', null,
        React.createElement('strong', { style: { fontSize: 16 } }, '会话悬浮窗'),
        React.createElement('p', { style: { margin: '5px 0 0', opacity: 0.72 } },
          '一个独立于 DSH 界面的桌面小窗：列出进行中的会话，以及完成但还没有点开查看的会话（侧栏小绿点的那些）。'),
      ),
      status === 'unavailable'
        ? React.createElement('span', { role: 'status' }, '悬浮窗设置尚未连接到 DSH Host。')
        : status === 'loading'
        ? React.createElement('span', null, '正在读取设置…')
        : React.createElement(React.Fragment, null,
          React.createElement('div', { style: rowStyle },
            React.createElement('span', null,
              React.createElement('span', { style: { display: 'block', fontWeight: 600 } }, '窗口状态'),
              React.createElement('small', { style: { display: 'block', opacity: 0.65, marginTop: 3 } },
                running ? `运行中${windowInfo?.pid ? ` · PID ${windowInfo.pid}` : ''}` : '未运行'),
            ),
            React.createElement('span', { style: { display: 'flex', gap: 8 } },
              React.createElement('button', {
                type: 'button', style: buttonStyle, disabled: busy,
                onClick: () => void windowAction(running ? 'hide' : 'show'),
              }, running ? '隐藏窗口' : '打开窗口'),
              React.createElement('button', {
                type: 'button', style: buttonStyle, disabled: busy,
                onClick: () => void windowAction('restart'),
              }, '重启窗口'),
            ),
          ),
          React.createElement(Field, { label: '启用悬浮窗', hint: '关闭后不再创建窗口，数据也停止收集。' },
            React.createElement('input', {
              type: 'checkbox', checked: value.enabled !== false, disabled: !writable,
              onChange: (event) => void write('enabled', event.target.checked),
            }),
          ),
          React.createElement(Field, { label: '始终置顶', hint: '让悬浮窗浮在其他窗口之上。' },
            React.createElement('input', {
              type: 'checkbox', checked: value.alwaysOnTop !== false, disabled: !writable,
              onChange: (event) => void write('alwaysOnTop', event.target.checked),
            }),
          ),
          React.createElement(Field, { label: '外观', hint: '跟随系统时读取 Windows 的深浅色设置。' },
            React.createElement('select', {
              value: value.theme ?? 'auto', disabled: !writable, style: selectStyle,
              onChange: (event) => void write('theme', event.target.value),
            }, ...THEME_OPTIONS.map(([id, label]) =>
              React.createElement('option', { key: id, value: id }, label))),
          ),
          React.createElement(Field, { label: '初始位置', hint: '窗口第一次出现的位置；拖动后会记住新位置。' },
            React.createElement('select', {
              value: value.position ?? 'top-right', disabled: !writable, style: selectStyle,
              onChange: (event) => void write('position', event.target.value),
            }, ...POSITION_OPTIONS.map(([id, label]) =>
              React.createElement('option', { key: id, value: id }, label))),
          ),
          React.createElement('small', { style: { opacity: 0.65 } },
            '左键点一行会在 DSH 中打开该会话；右键点「已完成，待查看」的行可以直接标记已读，不切换当前会话。'),
          busy ? React.createElement('small', { role: 'status' }, '正在保存…') : null,
        ),
    )
  }

  function apply(ctx) {
    let reporter = null
    let stopListener = () => {}
    try { reporter = startReporter(ctx) } catch (error) {
      reportStage('reporter failed', String((error && error.stack) || error))
    }
    try {
      stopListener = startEventStream(ctx, {
        onReconnect: () => reporter?.force?.(),
        onDismiss: () => reporter?.force?.(),
        onOpened: () => reporter?.force?.(),
      })
    } catch (error) {
      reportStage('event stream failed', String((error && error.stack) || error))
    }
    try {
      ctx.effect?.(() => () => {
        reporter?.stop?.()
        stopListener()
      })
    } catch {}

    const registerCard = (slot) => () => {
      try {
        ctx.slots.register({
          name: slot, key: 'dsh-status-hud', id: 'dsh-status-hud', order: 30,
          label: () => '会话悬浮窗',
          inject: () => ({}),
        }, HudSettingsCard)
      } catch (error) {
        reportStage('settings card failed', slot + ' ' + String((error && error.message) || error))
      }
    }
    for (const slot of ['plugins.bundle.config', 'settings.plugins.tab', 'settings.plugin.item']) {
      try {
        ctx.slots.inject(slot, registerCard(slot))
      } catch (error) {
        reportStage('slot inject failed', slot + ' ' + String((error && error.message) || error))
      }
    }
  }

  module.exports = {
    name: 'dsh-status-hud-client',
    // DSH 0.3 guards client service access by declaration: reading
    // `ctx.get('uiSession').sessionStatus` without the inject throws.
    inject: ['slots', 'sessions', 'uiSession', 'uiSession.sessionStatus', 'uiWorkspace'],
    apply,
  }
  return module.exports
} })
