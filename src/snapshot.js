// Validation and normalization for the session snapshot the Web client posts.
// The floating window is a separate process: it only ever sees the compact,
// already-filtered rows produced here, never raw Session objects.
const SESSION_STATES = new Set(['running', 'waiting', 'done', 'error'])
const MAX_SESSIONS = 80
const MAX_TITLE = 160
const MAX_DETAIL = 40
const MAX_ID = 200

const STATE_RANK = { waiting: 0, running: 1, error: 2, done: 3 }

function text(value, limit) {
  return String(value ?? '').replace(/\s+/gu, ' ').trim().slice(0, limit)
}

export function emptySnapshot() {
  return {
    sessions: [],
    counts: { active: 0, unread: 0, total: 0 },
    capabilities: { dismiss: false, backgroundReminder: false, hostReading: false },
    updatedAt: 0,
  }
}

// What the Web client reports it can do. `dismiss` means it found the client's
// unread-reminder store, so right-clicking a finished row can clear the green
// dot without opening the session.
function normalizeCapabilities(input) {
  return { dismiss: input?.dismiss === true, backgroundReminder: input?.backgroundReminder === true, hostReading: input?.hostReading === true }
}

export function normalizeSnapshot(input) {
  const rows = Array.isArray(input?.sessions) ? input.sessions.slice(0, MAX_SESSIONS) : []
  const seen = new Set()
  const sessions = []
  for (const row of rows) {
    if (row === null || typeof row !== 'object') continue
    const id = text(row.id, MAX_ID)
    if (!id || seen.has(id)) continue
    seen.add(id)
    const state = SESSION_STATES.has(row.state) ? row.state : 'running'
    const updatedAt = Number(row.updatedAt)
    sessions.push({
      id,
      title: text(row.title, MAX_TITLE) || '未命名会话',
      state,
      detail: text(row.detail, MAX_DETAIL),
      updatedAt: Number.isFinite(updatedAt) && updatedAt > 0 ? updatedAt : 0,
    })
  }
  sessions.sort((left, right) =>
    (STATE_RANK[left.state] ?? 9) - (STATE_RANK[right.state] ?? 9)
    || right.updatedAt - left.updatedAt
    || left.id.localeCompare(right.id))
  const unread = sessions.filter((session) => session.state === 'done').length
  return {
    sessions,
    counts: { active: sessions.length - unread, unread, total: sessions.length },
    capabilities: normalizeCapabilities(input?.capabilities),
    updatedAt: Date.now(),
  }
}
