import { spawn } from 'node:child_process'

// OpenCode's event stream reports child sessions with parentID. Forward only
// lifecycle metadata; prompts, messages and tool contents stay in OpenCode.
const watched = new Set([
  'session.created', 'session.status', 'session.idle', 'session.error',
  'session.deleted', 'permission.asked',
])

export const WorkspaceAgent = async () => ({
  event: async ({ event }) => {
    if (!watched.has(event.type)) return
    const script = process.env.NVIM_WORKSPACE_AGENT_SCRIPT
    if (!script) return
    const source = event.properties || {}
    const properties = event.type === 'session.created'
      ? { info: {
          id: source.info?.id,
          parentID: source.info?.parentID,
          agent: source.info?.agent,
        } }
      : { sessionID: source.sessionID, status: { type: source.status?.type } }
    const child = spawn(
      process.env.NVIM_WORKSPACE_AGENT_PYTHON || 'python3',
      [script, 'opencode-event'],
      { stdio: ['pipe', 'ignore', 'ignore'], env: process.env },
    )
    child.on('error', () => {})
    child.stdin.on('error', () => {})
    child.stdin.end(JSON.stringify({ type: event.type, properties }))
    child.unref()
  },
})
