import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process'
import { createInterface } from 'node:readline'
import { fileURLToPath } from 'node:url'

const helper = fileURLToPath(new URL('../assets/parsec-display.ps1', import.meta.url))

type DisplayProcess = { child: ChildProcessWithoutNullStreams; ready: Promise<number>; finished: Promise<void> }

function start(mode: 'probe' | 'mount', directory: string): DisplayProcess {
  if (process.platform !== 'win32' || process.arch !== 'x64') throw new Error('虚拟显示器仅支持 Windows x64')
  const child = spawn('powershell.exe', ['-NoProfile', '-NonInteractive', '-File', helper, '-Mode', mode],
    { windowsHide: true, stdio: 'pipe', shell: false, env: { ...process.env, TMP: directory, TEMP: directory, TMPDIR: directory } })
  child.stdin.on('error', () => undefined)
  let diagnostic = ''
  child.stderr.setEncoding('utf8').on('data', chunk => { diagnostic = (diagnostic + chunk).slice(-2000) })
  let reached = false
  let released = false
  const ready = new Promise<number>((resolve, reject) => {
    const deadline = setTimeout(() => {
      child.stdin.end()
      if (mode === 'probe') child.kill()
      reject(new Error('等待虚拟显示器驱动响应超时'))
    }, 15000)
    deadline.unref()
    createInterface({ input: child.stdout }).on('line', line => {
      const match = /^ready:(\d+)$/u.exec(line.trim())
      if (match) {
        reached = true
        clearTimeout(deadline)
        resolve(Number(match[1]))
      }
      if (line.trim() === 'removed') released = true
    })
    child.once('error', error => { clearTimeout(deadline); reject(error) })
    child.once('close', () => {
      clearTimeout(deadline)
      if (!reached) reject(new Error(diagnostic.trim() || '无法访问 Parsec 虚拟显示器驱动'))
    })
  })
  const finished = new Promise<void>((resolve, reject) => {
    child.once('error', reject)
    child.once('close', code => {
      if (code === 0 && (mode === 'probe' || released)) resolve()
      else reject(new Error(diagnostic.trim() || '未确认虚拟显示器已释放'))
    })
  })
  void finished.catch(() => undefined)
  return { child, ready, finished }
}

export class VirtualDisplay {
  private process?: DisplayProcess
  private manual?: () => Promise<void>
  private closed = false
  private references = 0
  private readonly probes = new Set<Promise<void>>()
  private stopping?: Promise<void>
  private readonly directory: string

  constructor(directory: string) { this.directory = directory }

  get mounted() { return this.references > 0 }

  async probe() {
    if (this.closed) throw new Error('虚拟显示器插件已停止')
    const { ready, finished } = start('probe', this.directory)
    this.probes.add(finished)
    try {
      const [version] = await Promise.all([ready, finished])
      return version
    } finally {
      await finished.catch(() => undefined)
      this.probes.delete(finished)
    }
  }

  async acquire() {
    await this.stopping
    if (this.closed) throw new Error('虚拟显示器插件已停止')
    this.process ??= start('mount', this.directory)
    const current = this.process
    this.references++
    let held = true
    const release = async () => {
      if (!held) return
      held = false
      if (this.process !== current || !this.references) return
      this.references--
      if (this.references || this.process !== current) return
      await this.stop(current)
    }
    try { await current.ready }
    catch (error) {
      await release().catch(() => undefined)
      throw error
    }
    return release
  }

  private async stop(current: DisplayProcess) {
    current.child.stdin.end()
    const timer = setTimeout(() => current.child.kill(), 10000)
    timer.unref()
    this.stopping = current.finished
    try { await current.finished }
    finally {
      clearTimeout(timer)
      this.process = undefined
      this.stopping = undefined
    }
  }

  async mount() {
    if (this.manual) return
    const release = await this.acquire()
    if (this.manual) await release()
    else this.manual = release
  }

  async unmount() {
    const release = this.manual
    this.manual = undefined
    await release?.()
  }

  async close() {
    this.closed = true
    this.manual = undefined
    this.references = 0
    try {
      if (this.process && !this.stopping) await this.stop(this.process)
      else await this.stopping
    } finally { await Promise.allSettled(this.probes) }
  }
}
