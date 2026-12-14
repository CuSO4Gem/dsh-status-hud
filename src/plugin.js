// Host half of dsh-status-hud (0.2):
//
//   Web client ──POST /snapshot──▶ host store ──GET /state──▶ PowerShell 悬浮窗
//   Web client ◀──SSE /events──── host stream ◀──POST /open──── 悬浮窗左键
//                                              ◀──POST /dismiss─ 悬浮窗右键
//
// The floating window is a separate native process, so it survives the DSH
// window being minimised and never renders inside the DSH page. Its process
// lifetime is owned by this plugin; its data lifetime is owned by the store.
import { spawn } from 'node:child_process'
import { mkdirSync } from 'node:fs'
import { homedir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { createRequire } from 'node:module'
import Schema from '@deepseek-ai/schemastery'
import { createSettingsScope } from './settings-scope.js'
import { isLocalRequest, jsonResponse, readJsonBody } from './local-http.js'
import { emptySnapshot, normalizeSnapshot } from './snapshot.js'

const require = createRequire(import.meta.url)
const pkg = require('../package.json')

export const name = 'dsh-status-hud'
// `settings` carries the user's window preferences. `webServer` is injected
// optionally below because a Headless profile has no browser carrier.
export const inject = ['settings']

export const CONFIG_ENDPOINT = '/plugins/dsh-status-hud/config'
export const EVENTS_ENDPOINT = '/plugins/dsh-status-hud/events'
export const STATE_ENDPOINT = '/plugins/dsh-status-hud/state'
export const SNAPSHOT_ENDPOINT = '/plugins/dsh-status-hud/snapshot'
export const OPEN_ENDPOINT = '/plugins/dsh-status-hud/open'
export const DISMISS_ENDPOINT = '/plugins/dsh-status-hud/dismiss'
export const RELOAD_ENDPOINT = '/plugins/dsh-status-hud/reload'
export const WINDOW_ENDPOINT = '/plugins/dsh-status-hud/window'

export const Config = Schema.object({
  enabled: Schema.boolean().default(true).description('启用会话悬浮窗'),
  showWindow: Schema.boolean().default(true).description('显示桌面悬浮窗'),
  alwaysOnTop: Schema.boolean().default(true).description('悬浮窗始终置顶'),
  theme: Schema.union([
    Schema.const('auto').description('跟随系统'),
    Schema.const('dark').description('深色'),
    Schema.const('light').description('浅色'),
  ]).default('auto').description('悬浮窗外观'),
  position: Schema.union([
    Schema.const('top-right').description('右上'),
    Schema.const('top-left').description('左上'),
    Schema.const('bottom-right').description('右下'),
    Schema.const('bottom-left').description('左下'),
  ]).default('top-right').description('悬浮窗初始位置（拖动后记住新位置）'),
}).description('独立于 DSH 界面的会话悬浮窗：列出进行中的会话，以及完成但还没有点开查看的会话')

for (const [key, field] of Object.entries(Config.dict)) Config.dict[key] = field.volatile()

export const defaults = Object.freeze({
  enabled: true,
  showWindow: true,
  alwaysOnTop: true,
  theme: 'auto',
  position: 'top-right',
})

const THEMES = new Set(['auto', 'dark', 'light'])
const POSITIONS = new Set(['top-right', 'top-left', 'bottom-right', 'bottom-left'])

export function publicConfig(config = {}) {
  return {
    enabled: config.enabled !== false,
    showWindow: config.showWindow !== false,
    alwaysOnTop: config.alwaysOnTop !== false,
    theme: THEMES.has(config.theme) ? config.theme : defaults.theme,
    position: POSITIONS.has(config.position) ? config.position : defaults.position,
  }
}

async function readPatch(req) {
  const value = await readJsonBody(req, 8192)
  const allowed = new Set(Object.keys(defaults))
  if (Object.keys(value).some((key) => !allowed.has(key))) throw new Error('patch contains an unknown setting')
  if ('theme' in value && !THEMES.has(value.theme)) throw new Error('unknown theme')
  if ('position' in value && !POSITIONS.has(value.position)) throw new Error('unknown position')
  for (const key of ['enabled', 'showWindow', 'alwaysOnTop']) {
    if (key in value && typeof value[key] !== 'boolean') throw new Error(`${key} must be a boolean`)
  }
  return value
}

export function createConfigHandler(settings, windowStatus) {
  return async (req, res) => {
    if (!isLocalRequest(req)) {
      jsonResponse(res, 403, { error: 'local access only' })
      return
    }
    if (req.method === 'GET') {
      jsonResponse(res, 200, { ...settings.get(), window: windowStatus() })
      return
    }
    if (req.method !== 'PATCH') {
      jsonResponse(res, 405, { error: 'method not allowed' })
      return
    }
    if (typeof settings.update !== 'function') {
      jsonResponse(res, 503, { error: 'settings are read-only; restart DSH or use a supported host version' })
      return
    }
    try {
      await settings.update(await readPatch(req))
      jsonResponse(res, 200, { ...settings.get(), window: windowStatus() })
    } catch (error) {
      jsonResponse(res, 400, { error: error instanceof Error ? error.message : String(error) })
    }
  }
}

// Server-sent events channel: the Web client listens for `open` commands. Only
// configuration is replayed to a late client — replaying an `open` command
// would unexpectedly switch the user's view on every reconnect.
export function createEventStream() {
  const clients = new Set()
  const remembered = new Map()
  return {
    get clientCount() {
      return clients.size
    },
    broadcast(message, remember = false) {
      if (remember && message?.kind) remembered.set(message.kind, message)
      const payload = `data: ${JSON.stringify(message)}\n\n`
      for (const res of clients) {
        try {
          res.write(payload)
        } catch {
          clients.delete(res)
        }
      }
    },
    add(res) {
      clients.add(res)
      for (const message of remembered.values()) {
        try { res.write(`data: ${JSON.stringify(message)}\n\n`) } catch {}
      }
      return () => clients.delete(res)
    },
  }
}

export function createEventsHandler(stream) {
  return (req, res) => {
    if (!isLocalRequest(req)) {
      jsonResponse(res, 403, { error: 'local access only' })
      return
    }
    res.writeHead(200, {
      'content-type': 'text/event-stream; charset=utf-8',
      'cache-control': 'no-store',
      connection: 'keep-alive',
    })
    res.write('retry: 2000\n\n')
    const remove = stream.add(res)
    req.on('close', remove)
  }
}

export function createStateHandler(settings, store, manager) {
  return (req, res) => {
    if (!isLocalRequest(req)) {
      jsonResponse(res, 403, { error: 'local access only' })
      return
    }
    if (req.method !== 'GET') {
      jsonResponse(res, 405, { error: 'method not allowed' })
      return
    }
    jsonResponse(res, 200, {
      plugin: 'dsh-status-hud',
      version: pkg.version,
      config: settings.get(),
      window: manager.status(),
      ...store.get(),
    })
  }
}

export function createSnapshotHandler(store) {
  return async (req, res) => {
    if (!isLocalRequest(req)) {
      jsonResponse(res, 403, { error: 'local access only' })
      return
    }
    if (req.method !== 'POST') {
      jsonResponse(res, 405, { error: 'method not allowed' })
      return
    }
    try {
      const snapshot = normalizeSnapshot(await readJsonBody(req, 262144))
      store.set(snapshot)
      jsonResponse(res, 200, { ok: true, counts: snapshot.counts })
    } catch (error) {
      jsonResponse(res, 400, { error: error instanceof Error ? error.message : String(error) })
    }
  }
}

export function createOpenHandler(stream) {
  return async (req, res) => {
    if (!isLocalRequest(req)) {
      jsonResponse(res, 403, { error: 'local access only' })
      return
    }
    if (req.method !== 'POST') {
      jsonResponse(res, 405, { error: 'method not allowed' })
      return
    }
    try {
      const body = await readJsonBody(req, 16384)
      const sessionId = String(body.sessionId ?? '').trim()
      if (!sessionId || sessionId.length > 200) throw new Error('sessionId is required')
      stream.broadcast({ kind: 'open', sessionId, timestamp: Date.now() })
      jsonResponse(res, 200, { ok: true, sessionId })
    } catch (error) {
      jsonResponse(res, 400, { error: error instanceof Error ? error.message : String(error) })
    }
  }
}

// Right-clicking a finished row asks the Web client to clear that session's
// unread reminder without navigating to it: the page owns the reminder bit, so
// the window can only request it. `listeners` tells the caller whether anybody
// was connected to act on the request.
export function createDismissHandler(stream) {
  return async (req, res) => {
    if (!isLocalRequest(req)) {
      jsonResponse(res, 403, { error: 'local access only' })
      return
    }
    if (req.method !== 'POST') {
      jsonResponse(res, 405, { error: 'method not allowed' })
      return
    }
    try {
      const body = await readJsonBody(req, 16384)
      const sessionId = String(body.sessionId ?? '').trim()
      if (!sessionId || sessionId.length > 200) throw new Error('sessionId is required')
      stream.broadcast({ kind: 'dismiss', sessionId, timestamp: Date.now() })
      jsonResponse(res, 200, { ok: true, sessionId, listeners: stream.clientCount })
    } catch (error) {
      jsonResponse(res, 400, { error: error instanceof Error ? error.message : String(error) })
    }
  }
}

// The window's top-right button reloads the DSH page: that is what applies a
// freshly installed or updated plugin half, which otherwise needs a full DSH
// restart. The window process itself stays up (the host restarts it anyway).
export function createReloadHandler(stream) {
  return (req, res) => {
    if (!isLocalRequest(req)) {
      jsonResponse(res, 403, { error: 'local access only' })
      return
    }
    if (req.method !== 'POST') {
      jsonResponse(res, 405, { error: 'method not allowed' })
      return
    }
    stream.broadcast({ kind: 'reload', timestamp: Date.now() })
    jsonResponse(res, 200, { ok: true, listeners: stream.clientCount })
  }
}

export function createWindowHandler(settings, manager) {
  return async (req, res) => {
    if (!isLocalRequest(req)) {
      jsonResponse(res, 403, { error: 'local access only' })
      return
    }
    if (req.method === 'GET') {
      jsonResponse(res, 200, { window: manager.status(), config: settings.get() })
      return
    }
    if (req.method !== 'POST') {
      jsonResponse(res, 405, { error: 'method not allowed' })
      return
    }
    try {
      const body = await readJsonBody(req, 16384)
      const action = String(body.action ?? '')
      if (action === 'restart') {
        manager.restart()
      } else if (action === 'show' || action === 'hide') {
        const show = action === 'show'
        if (typeof settings.update === 'function') await settings.update({ showWindow: show }).catch(() => {})
        if (show) manager.start()
        else manager.stop()
      } else {
        throw new Error('unknown window action')
      }
      jsonResponse(res, 200, { ok: true, window: manager.status(), config: settings.get() })
    } catch (error) {
      jsonResponse(res, 400, { error: error instanceof Error ? error.message : String(error) })
    }
  }
}

// Owns the PowerShell process that renders the native floating window. The
// process is detached from the DSH renderer, but not from this host: plugin
// disposal and a `showWindow: false` change both terminate it.
//
// A floating window must not simply vanish. Something outside this plugin can
// end the process (Windows tearing it down, a terminal error, a second host
// instance holding the single-instance mutex), and nothing would bring it back,
// so an unexpected exit is restarted with backoff until it sticks.
const MAX_RESTARTS = 6

export function createWindowManager(logger = console) {
  const scriptPath = fileURLToPath(new URL('../lib/hud-window.ps1', import.meta.url))
  const powershell = join(process.env.SystemRoot ?? 'C:\\Windows',
    'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe')
  const logPath = join(homedir(), '.dsh', 'status-hud', 'window.log')
  let child
  let origin = ''
  let options = { ...defaults }
  let stopping = false
  let restartTimer
  let restarts = 0
  let startedAt = 0

  const shouldRun = () => Boolean(origin) && options.enabled !== false && options.showWindow !== false

  const clearRestart = () => {
    if (restartTimer) {
      clearTimeout(restartTimer)
      restartTimer = undefined
    }
  }

  const scheduleRestart = (reason) => {
    if (stopping || !shouldRun()) return
    clearRestart()
    if (restarts >= MAX_RESTARTS) {
      logger.warn?.(`dsh-status-hud: 悬浮窗连续 ${restarts} 次异常退出，暂停重启；改设置或重载插件后会再试（${reason}）`)
      return
    }
    restarts += 1
    const delay = Math.min(30000, 2000 * 2 ** (restarts - 1))
    restartTimer = setTimeout(() => {
      restartTimer = undefined
      start()
    }, delay)
    logger.warn?.(`dsh-status-hud: 悬浮窗意外退出（${reason}），${Math.round(delay / 1000)} 秒后重启（第 ${restarts} 次）`)
  }

  const start = () => {
    stopping = false
    clearRestart()
    if (child || !shouldRun()) return
    try { mkdirSync(dirname(logPath), { recursive: true }) } catch {}
    try {
      child = spawn(powershell, [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy', 'Bypass',
        '-WindowStyle', 'Hidden',
        '-STA',
        '-File', scriptPath,
        '-BaseUrl', origin,
        '-Theme', options.theme,
        '-Topmost', options.alwaysOnTop ? 'true' : 'false',
        '-Position', options.position,
        '-LogPath', logPath,
      ], {
        windowsHide: true,
        stdio: 'ignore',
        detached: false,
      })
      startedAt = Date.now()
      const spawned = child
      spawned.on('error', (error) => {
        logger.warn?.(`dsh-status-hud: cannot start the floating window: ${error instanceof Error ? error.message : String(error)}`)
      })
      spawned.on('exit', (code) => {
        const current = child === spawned
        if (current) child = undefined
        const uptime = Date.now() - startedAt
        if (uptime > 60000) restarts = 0
        if (!current) return
        if (stopping) {
          logger.debug?.('dsh-status-hud: floating window stopped')
          return
        }
        scheduleRestart(`code=${String(code)} uptime=${uptime}ms`)
      })
    } catch (error) {
      child = undefined
      logger.warn?.(`dsh-status-hud: cannot spawn the floating window: ${error instanceof Error ? error.message : String(error)}`)
      scheduleRestart(`spawn error: ${error instanceof Error ? error.message : String(error)}`)
    }
  }

  const stop = () => {
    stopping = true
    clearRestart()
    const running = child
    child = undefined
    if (!running) return
    try { running.kill() } catch {}
  }

  return {
    setOrigin(value) {
      origin = String(value ?? '').replace(/\/+$/u, '')
      start()
    },
    setConfig(next) {
      options = next
      if (shouldRun()) start()
      else stop()
    },
    start,
    stop,
    restart() {
      stop()
      start()
    },
    status() {
      return {
        running: Boolean(child && child.exitCode === null && child.killed !== true),
        pid: child?.pid ?? 0,
        log: logPath,
      }
    },
  }
}

function createStore() {
  let snapshot = emptySnapshot()
  return {
    get: () => snapshot,
    set(next) { snapshot = next },
  }
}

function mount(ctx, config = {}) {
  const logger = ctx.logger ?? console
  try {
    mountHud(ctx, config, logger)
  } catch (error) {
    // A host-side API change must cost the HUD, never the host's startup.
    logger.error?.(`dsh-status-hud failed to activate and stays disabled for this session: ${error instanceof Error ? error.message : String(error)}`)
  }
}

function mountHud(ctx, config, logger) {
  const stream = createEventStream()
  const store = createStore()
  const manager = createWindowManager(logger)
  const settings = createSettingsScope(ctx, Config, config, publicConfig)

  const announce = (next) => {
    manager.setConfig(next)
    stream.broadcast({ kind: 'config', config: next }, true)
  }

  announce(settings.get())
  const unwatch = settings.watch((next) => {
    try {
      announce(next)
    } catch (error) {
      logger.error?.(`dsh-status-hud failed to apply settings: ${error instanceof Error ? error.message : String(error)}`)
    }
  })

  if (typeof ctx.inject === 'function') {
    ctx.inject(['webServer'], (httpCtx) => {
      const server = httpCtx.webServer
      const routes = [
        [CONFIG_ENDPOINT, createConfigHandler(settings, () => manager.status())],
        [EVENTS_ENDPOINT, createEventsHandler(stream)],
        [STATE_ENDPOINT, createStateHandler(settings, store, manager)],
        [SNAPSHOT_ENDPOINT, createSnapshotHandler(store)],
        [OPEN_ENDPOINT, createOpenHandler(stream)],
        [DISMISS_ENDPOINT, createDismissHandler(stream)],
        [RELOAD_ENDPOINT, createReloadHandler(stream)],
        [WINDOW_ENDPOINT, createWindowHandler(settings, manager)],
      ]
      for (const [path, handler] of routes) {
        httpCtx.effect(
          // DSH 0.3 authenticates HTTP routes by default; the floating window is a
          // separate native process without a Peer, so these loopback-only routes
          // declare anonymous access and keep guarding themselves in isLocalRequest.
          () => server.register({ kind: 'exact', path, handler, auth: 'anonymous' }),
          `dsh-status-hud: ${path}`,
        )
      }
      httpCtx.effect(() => {
        manager.setOrigin(server.getOrigin?.() ?? '')
        return () => manager.stop()
      }, 'dsh-status-hud: floating window process')
    })
  }

  ctx.effect(() => () => {
    unwatch()
    settings.dispose?.()
    manager.stop()
  })
}

export function apply(ctx, config = {}) {
  mount(ctx, config)
}
