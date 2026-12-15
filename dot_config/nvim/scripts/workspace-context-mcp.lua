-- Local stdio MCP transport for workspace agents. The child owns all editor state.
local config_dir = vim.fs.dirname(vim.fs.dirname(arg[0]))
vim.opt.rtp:prepend(config_dir)
local editor = require('workspace_poc.editor')
local socket_name, path, socket = assert(arg[1]), assert(arg[2]), assert(arg[3])
local item = { name = 'ws-' .. vim.fn.sha256(path):sub(1, 12), path = path, socket = socket }
local instructions = 'Call editor_context when answering questions about the current editor file or Visual selection.'
local tool = {
  name = 'editor_context',
  description = 'Read the current Neovim file location and active Visual selection in this workspace, including unsaved selected text. '
    .. instructions,
  inputSchema = { type = 'object', properties = vim.empty_dict(), additionalProperties = false },
  annotations = { readOnlyHint = true, openWorldHint = false },
}

local function result_text(text, is_error)
  return { content = { { type = 'text', text = text } }, isError = is_error }
end

local function context(include_text)
  if not vim.uv.fs_stat(item.socket) then return nil, 'unavailable' end
  local timeout = include_text and 1000 or 300
  local result
  local args = { module = vim.fs.joinpath(config_dir, 'lua/workspace_poc/context.lua'), include_text = include_text }
  editor.eval(socket_name, item,
    "(package.loaded['workspace_poc.context'] or dofile(_A.module)).current(_A.include_text)", args,
    function(value) result = value end, { timeout = timeout })
  if not vim.wait(2 * timeout + 100, function() return result ~= nil end, 10) then return nil, 'timeout' end
  if result.status ~= 'ok' then return nil, result.status end
  return result.value
end

if arg[4] == '--snapshot' then
  local value = context(false)
  if value and type(value.file) == 'string' then
    local metadata = vim.json.encode(value)
    if #metadata <= 6000 then
      io.write('Workspace Neovim context at this request (JSON metadata): ', metadata, '\n', instructions, '\n')
    end
  end
  return
end

local function handle(request)
  if type(request) ~= 'table' then return nil end
  if request.id == nil then return nil end
  if request.method == 'initialize' then
    local version = type(request.params) == 'table' and request.params.protocolVersion
    return {
      protocolVersion = (version == '2024-11-05' or version == '2025-03-26' or version == '2025-06-18')
        and version or '2025-11-25',
      capabilities = { tools = vim.empty_dict() },
      serverInfo = { name = 'workspace-editor', version = '1.0.0' },
      instructions = instructions,
    }
  end
  if request.method == 'ping' then return vim.empty_dict() end
  if request.method == 'tools/list' then return { tools = { tool } } end
  if request.method == 'tools/call' and type(request.params) == 'table' and request.params.name == tool.name then
    local value, failure = context(true)
    if not value then return result_text('Workspace editor context unavailable (' .. failure .. ')', true) end
    return result_text(vim.json.encode(value), false)
  end
  return nil, { code = -32601, message = 'Method or tool unavailable' }
end

for line in io.lines() do
  local parsed, request = pcall(vim.json.decode, line)
  local response = { jsonrpc = '2.0', id = vim.NIL }
  if parsed and type(request) == 'table' and request.id ~= nil then
    response.id = request.id
    local ok, result, err = pcall(handle, request)
    if ok then
      response.result, response.error = result, err
    else
      response.error = { code = -32603, message = 'Workspace editor context failed' }
    end
  elseif not parsed then
    response.error = { code = -32700, message = 'Invalid JSON' }
  end
  if response.result or response.error then
    io.write(vim.json.encode(response), '\n')
    io.flush()
  end
end
