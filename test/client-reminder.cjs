// Behavioural test for the background-completion reminder, run against the real
// lib/client.js with stubbed DSH services. No DSH needed.
const fs = require('node:fs')
const path = require('node:path')

const source = fs.readFileSync(path.join(__dirname, '..', 'lib', 'client.js'), 'utf8')

const posts = []
let factory = null

const rows = {
  a: { id: 'a', displayTitle: 'A', running: true, origin: 'user', blank: false, updatedAt: 1, retainedBy: { mainView: 0 } },
  b: { id: 'b', displayTitle: 'B', running: true, origin: 'user', blank: false, updatedAt: 2, retainedBy: { mainView: 0 } },
}
const listSubscribers = new Set()
const statusSubscribers = new Set()
const statusMap = new Map()

function statusOf(id) {
  return statusMap.get(id)
}

const list = {
  getSnapshot: () => ({ phase: 'ready', ids: Object.keys(rows), byId: rows }),
  subscribe: (fn) => { listSubscribers.add(fn); return () => listSubscribers.delete(fn) },
}
const sessionStatus = {
  getSnapshot: () => statusMap,
  subscribe: (fn) => { statusSubscribers.add(fn); return () => statusSubscribers.delete(fn) },
}
const uiSession = { sessionStatus, completionUnread: new Set(), publishStatus() {} }

const ctx = {
  get: (name) => ({ sessions: { list }, uiSession, uiWorkspace: { openSession() {} } })[name],
  effect: () => {},
  slots: { register() {}, inject() {} },
}

global.window = {
  __ModuleLoader__: { load: (spec) => { factory = spec.factory } },
  addEventListener() {},
  removeEventListener() {},
}
let focused = false
global.document = { hasFocus: () => focused }
global.EventSource = undefined
global.fetch = (url, options) => {
  posts.push({ url, body: JSON.parse(options.body) })
  return Promise.resolve({ ok: true, json: async () => ({}) })
}

const fakeReact = {
  createElement: () => ({}),
  useEffect() {},
  useRef: () => ({ current: 0 }),
  useState: () => [null, () => {}],
}

const mod = (() => {
  const vm = require('node:vm')
  vm.runInThisContext(source, { filename: 'client.js' })
  if (typeof factory !== 'function') throw new Error('module factory was not captured')
  return factory((name) => (name === 'react' ? fakeReact : require(name)))
})()
mod.apply(ctx)

const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms))
const lastRows = () => {
  const last = posts[posts.length - 1]
  return last ? last.body.sessions : []
}

async function scenario(name, fn) {
  await fn()
  console.log(`scenario: ${name}`)
}

;(async () => {
  // Seed the running state the way DSH reports it.
  statusMap.set('a', { running: true, completionUnread: false })
  statusMap.set('b', { running: true, completionUnread: false })
  await wait(400)
  console.log('initial rows:', lastRows().map((r) => `${r.id}:${r.state}`).join(', '))

  // Session A (the one that is open in DSH) finishes while the page is NOT
  // focused: DSH clears its own dot, the HUD must keep it as unread.
  focused = false
  statusMap.set('a', { running: false, completionUnread: false })
  rows.a.running = false
  await wait(1800)
  const afterBackground = lastRows()
  console.log('after background completion:', afterBackground.map((r) => `${r.id}:${r.state}`).join(', '))
  console.log('a kept as done:', afterBackground.some((r) => r.id === 'a' && r.state === 'done'))

  // The user switches back to DSH, where that session is on screen. The
  // reminder must survive: merely returning to the window is not "read".
  focused = true
  rows.a.retainedBy.mainView = 1
  await wait(1800)
  const afterRefocus = lastRows()
  console.log('after refocus with session on screen:', afterRefocus.map((r) => `${r.id}:${r.state}`).join(', '))
  console.log('a still done after refocus:', afterRefocus.some((r) => r.id === 'a' && r.state === 'done'))

  // Switching to another session (the finished one leaves the main view) is the
  // user moving on: now the reminder goes away.
  rows.a.retainedBy.mainView = 0
  await wait(1800)
  const afterSwitch = lastRows()
  console.log('after switching to another session:', afterSwitch.map((r) => `${r.id}:${r.state}`).join(', '))
  console.log('a cleared after switching away:', !afterSwitch.some((r) => r.id === 'a'))

  // A second completion while focused is not a reminder (DSH handles it).
  statusMap.set('b', { running: false, completionUnread: true })
  rows.b.running = false
  await wait(1800)
  const afterFocusedDone = lastRows()
  console.log('focused completion with DSH dot:', afterFocusedDone.map((r) => `${r.id}:${r.state}`).join(', '))

  process.exit(0)
})()
