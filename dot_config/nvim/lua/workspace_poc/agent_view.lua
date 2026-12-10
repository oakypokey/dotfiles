-- Provider transcripts are rendered in a scratch buffer without a terminal job.
local M = {}
local uv = vim.uv
local probe = require('workspace_poc.probe')
local ancestry = require('workspace_poc.agent_ancestry')
local max_bytes = 8 * 1024 * 1024

local function transcript_path(state, id, child)
  local home = vim.fn.expand('~')
  local path = child.transcript_path
  local root, expected
  if state.provider == 'claude' then
    root = vim.fs.joinpath(vim.env.CLAUDE_CONFIG_DIR or vim.fs.joinpath(home, '.claude'), 'projects')
    expected = 'agent-' .. id .. '.jsonl'
    local parent = state.transcript_path
    if type(parent) ~= 'string' or type(state.session_id) ~= 'string'
        or vim.fs.basename(parent) ~= state.session_id .. '.jsonl' then return nil end
    local location = vim.fs.joinpath(parent:sub(1, -7), 'subagents')
    if type(path) ~= 'string' or vim.fs.basename(path) ~= expected then
      path = vim.fs.joinpath(location, expected)
    end
    root = uv.fs_realpath(root)
    local subagents = uv.fs_realpath(location)
    if not root or not subagents or subagents:sub(1, #root + 1) ~= root .. '/' then return nil end
    root = subagents
  elseif state.provider == 'codex' then
    root = uv.fs_realpath(vim.fs.joinpath(vim.env.CODEX_HOME or vim.fs.joinpath(home, '.codex'), 'sessions'))
    expected = '-' .. id .. '.jsonl'
  end
  if type(path) ~= 'string' or path:sub(1, 1) ~= '/' or not root then return nil end
  local real = uv.fs_realpath(path)
  if not real or real:sub(1, #root + 1) ~= root .. '/' then return nil end
  local name = vim.fs.basename(real)
  if state.provider == 'claude' and name ~= expected then return nil end
  if state.provider == 'codex' and (not name:match('^rollout%-') or name:sub(-#expected) ~= expected) then return nil end
  local stat = uv.fs_stat(real)
  if stat and stat.type == 'file' and stat.uid == uv.getuid() and stat.size <= max_bytes then return real end
end

local function write(buf, lines)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.bo[buf].readonly = false
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 2, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true
end

local function scratch(label, status)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.bo[buf].undofile = false
  vim.bo[buf].undolevels = -1
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { label:gsub('%c', ' '), 'Status: ' .. status, '' })
  vim.bo[buf].readonly = true
  vim.bo[buf].modifiable = false
  local width = math.max(1, math.min(vim.o.columns - 4, 100))
  local height = math.max(1, math.floor(vim.o.lines * 0.7))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor', row = math.floor((vim.o.lines - height) / 2),
    col = math.floor((vim.o.columns - width) / 2), width = width, height = height,
    border = 'rounded', title = ' Subagent session ', style = 'minimal',
  })
  vim.keymap.set('n', 'q', function() vim.api.nvim_win_close(win, true) end, { buffer = buf })
  return buf
end

local function append(lines, role, content)
  if role ~= 'user' and role ~= 'assistant' then return end
  local parts = type(content) == 'table' and content or { { type = 'text', text = content } }
  local added
  for _, part in ipairs(parts) do
    if type(part) == 'table' and (part.type == 'text' or part.type == 'input_text' or part.type == 'output_text')
        and type(part.text) == 'string' and part.text ~= '' then
      if not added then
        vim.list_extend(lines, { '', role == 'user' and 'User' or 'Assistant' })
        added = true
      end
      vim.list_extend(lines, vim.split(part.text:gsub('%z', ''):gsub('\r\n', '\n'), '\n', { plain = true }))
    end
  end
end

local function jsonl(path, provider, expected_id)
  local lines = {}
  local file = io.open(path, 'rb')
  if not file then return lines end
  local data = file:read(max_bytes + 1)
  file:close()
  if provider == 'codex' and (not data or #data == 0) then return nil end
  if not data or #data > max_bytes then return lines end
  if provider == 'codex' then
    local newline = data:find('\n', 1, true)
    if not newline or newline == 1 or newline - 1 > 64 * 1024 then return nil end
    local first_line = data:sub(1, newline - 1)
    local ok, row = pcall(vim.json.decode, first_line)
    if not ok or type(row) ~= 'table' or row.type ~= 'session_meta'
        or type(row.payload) ~= 'table' or row.payload.id ~= expected_id then return nil end
  end
  for line in data:gmatch('[^\n]+') do
    local ok, row = pcall(vim.json.decode, line)
    if ok and type(row) == 'table' then
      local message
      if provider == 'claude' and (row.type == 'assistant' or row.type == 'user') then
        message = row.message
      elseif provider == 'codex' and row.type == 'response_item'
          and type(row.payload) == 'table' and row.payload.type == 'message' then
        message = row.payload
      end
      if type(message) == 'table' then append(lines, message.role, message.content) end
    end
  end
  return lines
end

local function export(item, buf, id, expected_parent)
  local executable = vim.fn.exepath('opencode')
  if executable == '' or not id:match('^ses_[%w]+$') then return false end
  local chunks, size = {}, 0
  probe.run({ executable, '--pure', 'export', id }, 5000, function(result)
    if not vim.api.nvim_buf_is_valid(buf) then return end
    local lines = {}
    if result.code == 0 and size <= max_bytes then
      local ok, data = pcall(vim.json.decode, table.concat(chunks))
      if ok and type(data) == 'table' and type(data.info) == 'table' and data.info.id == id
          and data.info.parentID == expected_parent
          and type(data.messages) == 'table' then
        for _, message in ipairs(data.messages) do
          if type(message) == 'table' and type(message.info) == 'table' then
            append(lines, message.info.role, message.parts)
          end
        end
      end
    end
    write(buf, #lines > 0 and lines or { 'Transcript is unavailable.' })
  end, {
    cwd = item.path, stderr = false,
    stdout = function(_, data)
      if not data or size > max_bytes then return end
      size = size + #data
      if size <= max_bytes then chunks[#chunks + 1] = data end
    end,
  })
  return true
end

function M.open(item, state, id)
  local child = type(id) == 'string' and id:match('^[%w_-]+$') and (state.subagents or {})[id]
  if not child then return vim.notify('Subagent is no longer available', vim.log.levels.WARN) end
  if state.provider == 'opencode' and not ancestry.reaches_root(state, id) then
    return vim.notify('Subagent ancestry is unavailable', vim.log.levels.WARN)
  end
  local buf = scratch((child.type or 'Subagent') .. ' · ' .. id, child.status or 'unknown')
  local path = transcript_path(state, id, child)
  if path then
    local lines = jsonl(path, state.provider, id)
    write(buf, lines == nil and { 'Transcript is unavailable.' }
      or (#lines > 0 and lines or { 'No readable transcript messages.' }))
  elseif state.provider == 'opencode' and export(item, buf, id, child.parent_id) then
    write(buf, { 'Loading transcript…' })
  else
    write(buf, { 'Transcript is unavailable.' })
  end
end

return M
