// CPU profiles of the pages Chrome opens from here on, and of their workers (`E2E_PROFILE=1`):
// over the DevTools protocol, on the port Chrome was started with (`--remote-debugging-port`),
// with flat sessions, since Playwright can't attach to a dedicated worker. Each is written as
// `<out>-<n>-page.cpuprofile` or `-worker`, which Chrome's DevTools (Performance) opens. The
// build isn't minified when profiling (vite.config.ts), so the names are the code's.

import { writeFileSync } from 'node:fs'

type Message = { id?: number; method?: string; params?: any; result?: any; error?: any; sessionId?: string }

export async function profile(port: number, out: string) {
  const { webSocketDebuggerUrl } = (await (await fetch(`http://127.0.0.1:${port}/json/version`)).json()) as {
    webSocketDebuggerUrl: string
  }
  const ws = new WebSocket(webSocketDebuggerUrl)
  await new Promise((resolve) => ws.addEventListener('open', resolve, { once: true }))
  let nextId = 0
  const waiting = new Map<number, (result: any) => void>()
  const send = (method: string, params: object = {}, sessionId?: string) =>
    new Promise<any>((resolve) => {
      const id = ++nextId
      waiting.set(id, resolve)
      ws.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }))
    })
  const profiled: { sessionId: string; kind: 'page' | 'worker' }[] = []
  const start = async (sessionId: string, kind: 'page' | 'worker') => {
    profiled.push({ sessionId, kind })
    await send('Profiler.enable', {}, sessionId)
    await send('Profiler.setSamplingInterval', { interval: 200 }, sessionId)
    await send('Profiler.start', {}, sessionId)
  }
  ws.addEventListener('message', async (event) => {
    const m = JSON.parse(String(event.data)) as Message
    if (m.id !== undefined) {
      waiting.get(m.id)?.(m.result ?? m.error)
      waiting.delete(m.id)
      return
    }
    if (m.method !== 'Target.attachedToTarget') return
    const { sessionId, targetInfo } = m.params as { sessionId: string; targetInfo: { type: string } }
    if (targetInfo.type === 'page') {
      await start(sessionId, 'page')
      // Its workers, held until they're profiled too.
      await send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: true, flatten: true }, sessionId)
    } else if (targetInfo.type === 'worker') {
      await start(sessionId, 'worker')
    }
    void send('Runtime.runIfWaitingForDebugger', {}, sessionId)
  })
  await send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: false, flatten: true })
  return {
    /** Profiles the pages already open (only new ones are attached to on their own). */
    attachPages: async () => {
      const { targetInfos } = (await send('Target.getTargets')) as { targetInfos: { type: string; attached: boolean; targetId: string }[] }
      for (const t of targetInfos) if (t.type === 'page' && !t.attached) await send('Target.attachToTarget', { targetId: t.targetId, flatten: true })
    },
    /** Stops, writes the profiles, and says how many. */
    stop: async () => {
      let n = 0
      for (const { sessionId, kind } of profiled) {
        const result = (await send('Profiler.stop', {}, sessionId)) as { profile?: unknown } | undefined
        if (result?.profile) writeFileSync(`${out}-${n++}-${kind}.cpuprofile`, JSON.stringify(result.profile))
      }
      ws.close()
      return n
    },
  }
}
