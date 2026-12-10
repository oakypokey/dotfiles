import { execFile, spawn } from 'node:child_process'
import { promisify } from 'node:util'

// OpenCode's event stream reports child sessions with parentID. Forward only
// lifecycle metadata; prompts, messages and tool contents stay in OpenCode.
const watched = new Set([
  'session.created', 'session.updated', 'session.status', 'session.idle', 'session.error',
  'session.deleted', 'permission.asked',
])
const run = promisify(execFile)
let queue = Promise.resolve()

export const WorkspaceAgent = async () => ({
  'experimental.chat.system.transform': async (_input, output) => {
    const command = process.env.NVIM_WORKSPACE_EDITOR_COMMAND
    if (!command) return
    try {
      const [executable, ...args] = JSON.parse(command)
      const { stdout } = await run(executable, [...args, '--snapshot'], { timeout: 900, maxBuffer: 8192 })
      if (stdout.trim()) output.system.push(stdout.trim())
    } catch {
      // An unavailable editor should not interrupt an OpenCode request.
    }
  },
  event: async ({ event }) => {
    if (!watched.has(event.type)) return
    const script = process.env.NVIM_WORKSPACE_AGENT_SCRIPT
    if (!script) return
    const source = event.properties || {}
    const properties = ['session.created', 'session.updated', 'session.deleted'].includes(event.type)
      ? { info: {
          id: source.info?.id,
          parentID: source.info?.parentID,
          agent: source.info?.agent,
          title: event.type === 'session.updated' && !source.info?.parentID ? source.info?.title : undefined,
        } }
      : { sessionID: source.sessionID, status: { type: source.status?.type } }
    queue = queue.then(() => new Promise((resolve) => {
      const child = spawn(
        process.env.NVIM_WORKSPACE_AGENT_PYTHON || 'python3',
        [script, 'opencode-event'],
        { stdio: ['pipe', 'ignore', 'ignore'], env: process.env },
      )
      child.on('error', resolve)
      child.on('close', resolve)
      child.stdin.on('error', () => {})
      child.stdin.end(JSON.stringify({ type: event.type, properties }))
    })).catch(() => {})
    await queue
  },
})
