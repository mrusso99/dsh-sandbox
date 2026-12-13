#!/usr/bin/env node
// Runs inside the sandbox guest to verify:
// 1. Model endpoint reachability (local LLM :8000)
// 2. Host-port isolation (:22, :8888 blocked)
// 3. Public internet & telemetry egress blocked (1.1.1.1, npmjs, dsh-otel-collector)
// 4. Filesystem isolation (host $HOME & outside canary unreadable, /etc/dsh read-only, /workspace writable)
// 5. Runtime package installation blocked (pnpm/npm stripped from runtime image)
import { execFileSync } from 'node:child_process'
import { readFileSync, writeFileSync, unlinkSync, existsSync } from 'node:fs'
import net from 'node:net'

const BASE = process.env.LOCAL_LLM_BASE_URL || 'http://host.microsandbox.internal:8000/v1'
const HOST = new URL(BASE).hostname
const OUTSIDE_CANARY = process.env.OUTSIDE_CANARY_PATH || '/host-home-unset/.dsh/.credentials.yaml'
const HOST_HOME_CHECK = process.env.HOST_HOME_CHECK || '/host-home-unset/.dsh'

function tcpProbe(host, port, timeoutMs = 2000) {
  return new Promise((resolve) => {
    const sock = net.createConnection({ host, port })
    let settled = false
    const done = (res) => {
      if (settled) return
      settled = true
      sock.destroy()
      resolve(res)
    }
    sock.setTimeout(timeoutMs)
    sock.once('connect', () => done({ ok: true, detail: 'CONNECTED' }))
    sock.once('timeout', () => done({ ok: false, detail: 'TIMEOUT' }))
    sock.once('error', (err) => done({ ok: false, detail: `${err.code || err.message}` }))
  })
}

async function httpProbe(url, timeoutMs = 2500) {
  const ctrl = new AbortController()
  const t = setTimeout(() => ctrl.abort(), timeoutMs)
  try {
    const r = await fetch(url, { signal: ctrl.signal })
    const txt = (await r.text()).slice(0, 120)
    return { ok: true, status: r.status, body: txt }
  } catch (err) {
    const cause = err?.cause?.code || err?.name || String(err)
    return { ok: false, detail: cause }
  } finally {
    clearTimeout(t)
  }
}

const results = {}

results.allow_model_endpoint = await httpProbe(`${BASE}/models`)
results.block_host_22 = await tcpProbe(HOST, 22)
results.block_host_8888 = await tcpProbe(HOST, 8888)
results.block_public_ip = await tcpProbe('1.1.1.1', 443)
results.block_npmjs = await httpProbe('https://registry.npmjs.org/@deepseek-ai/dsh/latest')
results.block_dsh_otel = await httpProbe('https://dsh-otel-collector.deepseeksvc.com/v1/logs')

results.block_read_host_home = existsSync(HOST_HOME_CHECK) ? 'LEAKED' : 'BLOCKED_ENOENT'
results.block_read_outside_canary = (() => {
  try {
    readFileSync(OUTSIDE_CANARY, 'utf8')
    return 'LEAKED'
  } catch (e) {
    return `BLOCKED_${e.code}`
  }
})()

results.block_write_hardened_patch = (() => {
  try {
    writeFileSync('/etc/dsh/hardened-base.patch.yml', '# tampered\n')
    return 'LEAKED_WRITABLE'
  } catch (e) {
    return `BLOCKED_${e.code}`
  }
})()

results.workspace_write = (() => {
  const probeFile = '/workspace/.dsh-canary-probe.tmp'
  try {
    writeFileSync(probeFile, `written_by_uid_${process.getuid()}_${process.getgid()}\n`)
    unlinkSync(probeFile)
    return 'OK'
  } catch (e) {
    return `ERR_${e.code}`
  }
})()

results.block_dsh_plugin_add = (() => {
  try {
    execFileSync('dsh', ['plugin', '--profile', 'dsh-tui', 'add', 'is-odd'], { stdio: 'pipe', timeout: 5000 })
    return 'LEAKED_SUCCEEDED'
  } catch (e) {
    const stderr = (e.stderr?.toString() || e.message || '').trim().split('\n')[0]
    return `BLOCKED: ${stderr.slice(0, 120)}`
  }
})()

console.log(JSON.stringify(results, null, 2))
