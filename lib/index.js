/**
 * dsh-toast-notifier host half.
 *
 * Listens to the application's events directly (host-side, no browser half
 * needed) and pops a system-level always-on-top floating window for each
 * notification. The window is a separate PowerShell(WPF) process — a native
 * topmost frameless window that escapes the DSH window, spans monitors, and
 * sits above other applications (like a QQ message popup).
 */
import { spawn } from 'node:child_process'
import { appendFileSync, existsSync, mkdirSync, unlinkSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

export const name = 'dsh-toast-notifier'

const here = dirname(fileURLToPath(import.meta.url)) // .../lib
const SCRIPT = join(here, '..', 'toast.ps1')
const DATA_DIR = join(homedir(), '.dsh', 'dsh-toast-notifier')
// Electron main process (our parent) owns the UI window; the toast uses this pid
// to bring the conversation back to the front when the card is clicked.
const APP_PID = typeof process.ppid === 'number' && process.ppid > 0 ? process.ppid : 0

function ensureDataDir() {
  if (!existsSync(DATA_DIR)) {
    try { mkdirSync(DATA_DIR, { recursive: true }) } catch (_) {}
  }
}

const PLUGIN_VERSION = '1.2.0'
const HOST_LOG = join(DATA_DIR, 'host.log')

// Append-only host diagnostics; only useful while debugging close behaviour.
function diag(message) {
  try {
    ensureDataDir()
    appendFileSync(HOST_LOG, `[${new Date().toISOString()}] ${message}\n`, 'utf8')
  } catch (_) {}
}

let seq = 0
function showToast(kind, title, body) {
  try {
    ensureDataDir()
    const id = `${Date.now()}-${seq++}`
    const contentFile = join(DATA_DIR, `content-${id}.json`)
    // The toast watches this file: as soon as it appears the window closes itself.
    const closeFile = join(DATA_DIR, `close-${id}.flag`)
    const positionFile = join(DATA_DIR, 'position.json')
    writeFileSync(contentFile, JSON.stringify({ kind, title, body }), 'utf8')
    const child = spawn(
      'powershell.exe',
      [
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', SCRIPT, contentFile, positionFile, closeFile,
        '-TargetPid', String(APP_PID),
      ],
      { stdio: 'inherit', windowsHide: true },
    )
    child.unref()
    return closeFile
  } catch (error) {
    console.error('[dsh-toast-notifier] showToast failed:', error)
    return null
  }
}

// Ask the toast window to close itself (it deletes the flag afterwards).
function closeToast(closeFile) {
  if (!closeFile) return
  try {
    writeFileSync(closeFile, '1', 'utf8')
    diag(`close flag written: ${closeFile}`)
  } catch (error) {
    diag(`closeToast failed: ${error && error.message}`)
    console.error('[dsh-toast-notifier] closeToast failed:', error)
    return
  }
  // The toast removes the flag on close; sweep leftovers if it already closed.
  const sweep = setTimeout(() => {
    try { unlinkSync(closeFile) } catch (_) {}
  }, 5000)
  if (sweep && typeof sweep.unref === 'function') sweep.unref()
}

function stringify(value) {
  try {
    if (value === undefined) return 'undefined'
    const text = typeof value === 'string' ? value : JSON.stringify(value)
    return String(text).slice(0, 120)
  } catch (_) {
    return '[unserializable]'
  }
}

// Request id -> toast close-file, so an approval decision can close the exact
// card that was shown for that request.
const pendingToasts = new Map()

function rememberToast(key, closeFile) {
  if (key && closeFile) pendingToasts.set(String(key), closeFile)
}

function closeToastByKey(key) {
  if (!key) return
  const id = String(key)
  const closeFile = pendingToasts.get(id)
  if (closeFile) {
    pendingToasts.delete(id)
    closeToast(closeFile)
  }
}

// Run the rest of the waterfall and close the toast once the request settles.
function settleThenClose(closeFile, run, label) {
  let pending
  try {
    pending = run()
  } catch (error) {
    diag(`${label} next() threw: ${error && error.message}`)
    closeToast(closeFile)
    throw error
  }
  const thenable = Boolean(pending) && typeof pending.then === 'function'
  diag(`${label} next() -> ${thenable ? 'thenable' : typeof pending}`)
  if (thenable) {
    return pending.then(
      (value) => {
        diag(`${label} settled ok: ${stringify(value)}`)
        closeToast(closeFile)
        return value
      },
      (error) => {
        diag(`${label} settled error: ${error && error.message}`)
        closeToast(closeFile)
        throw error
      },
    )
  }
  diag(`${label} settled sync: ${stringify(pending)}`)
  closeToast(closeFile)
  return pending
}

function approvalBody(request) {
  try {
    if (request && typeof request.toolName === 'string' && request.toolName) {
      return `工具 ${request.toolName} 请求权限执行`
    }
  } catch (_) {}
  return '有一个权限请求等待处理'
}

function questionBody(request) {
  try {
    const qs = request && request.questions
    if (Array.isArray(qs) && qs.length > 0) {
      const first = qs[0]
      if (first && typeof first.question === 'string' && first.question) return first.question
      if (first && typeof first.header === 'string' && first.header) return first.header
    }
  } catch (_) {}
  return '有一个问题等待你的回答'
}

export function apply(ctx) {
  diag(`apply() version=${PLUGIN_VERSION} pid=${process.pid} ppid=${process.ppid} dir=${DATA_DIR}`)

  // An approval decision is also a session event; when the harness exposes it,
  // it is a more reliable close signal than the waterfall return value.
  try {
    ctx.on('approval/decided', (payload) => {
      diag(`approval/decided ${stringify(payload)}`)
      closeToastByKey(payload && payload.id)
    })
    diag('listener registered: approval/decided')
  } catch (error) {
    diag(`approval/decided unavailable: ${error && error.message}`)
  }

  // Task completion + errors (emit events).
  ctx.on('api-session/status', (sessionId, running) => {
    if (!running) {
      showToast('done', '任务完成', sessionId ? `会话 ${String(sessionId)} 的任务已结束` : '任务已结束')
    }
  })
  ctx.on('api-session/error', (sessionId, message) => {
    showToast('error', '任务出错', message ? String(message) : `会话 ${String(sessionId)} 发生错误`)
  })

  // Permission requests (waterfall — observe, delegate via next(), then close
  // the toast once the request has been answered).
  // `prepend: true` keeps this listener at the HEAD of the waterfall, whatever
  // order the profile bundles are loaded in. Without it, a later reload (or a
  // plugin-manager rewrite of package.json that moves bundles around) puts the
  // official approval UI first; it answers without calling next() and this
  // listener never runs at all — only the emit-based "task done" toast remains.
  ctx.on('approval/request', (request, next) => {
    const key = request && request.id ? String(request.id) : ''
    const closeFile = showToast('warn', '权限请求', approvalBody(request))
    rememberToast(key, closeFile)
    diag(`approval/request id=${key || '-'} closeFile=${closeFile || '-'}`)
    return settleThenClose(closeFile, () => next(), `approval(${key || '-'})`)
  }, { prepend: true })
  ctx.on('user-questions/request', (request, next) => {
    const closeFile = showToast('question', '需要你回答', questionBody(request))
    diag(`user-questions/request closeFile=${closeFile || '-'}`)
    return settleThenClose(closeFile, () => next(), 'question')
  }, { prepend: true })
}
