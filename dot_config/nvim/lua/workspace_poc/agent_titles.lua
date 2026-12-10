-- Local provider metadata for sessions whose CLI can rename without a hook.
local M = {}
local uv = vim.uv
local files = {}
local max_bytes = 1024 * 1024
local older_titles_ready = false

local function title(value)
  if type(value) ~= 'string' then return nil end
  value = vim.trim(value:gsub('%c', ' '))
  return value ~= '' and vim.fn.strcharpart(value, 0, 160) or nil
end

local function signature(stat)
  if not stat or stat.type ~= 'file' or stat.uid ~= uv.getuid() then return nil end
  return table.concat({ stat.ino, stat.size, stat.mtime.sec, stat.mtime.nsec }, ':')
end

local function consume(entry, line, kind)
  if kind ~= 'codex' and not line:find('"custom-title"', 1, true) and not line:find('"ai-title"', 1, true) then
    return
  end
  local ok, record = pcall(vim.json.decode, line)
  if not ok or type(record) ~= 'table' then return end
  if kind == 'codex' and type(record.id) == 'string' then
    entry.names[record.id] = title(record.thread_name)
  elseif kind == 'claude' and type(record.sessionId) == 'string' then
    if record.type == 'custom-title' then
      entry.custom[record.sessionId] = title(record.customTitle)
    elseif record.type == 'ai-title' then
      entry.names[record.sessionId] = title(record.aiTitle)
    end
  end
end

local function read_older(path, entry, kind, limit)
  local names = { names = {}, custom = {} }
  local offset, partial = 0, ''
  uv.fs_open(path, 'r', 0, function(open_error, fd)
    if open_error then return end
    local function read()
      uv.fs_read(fd, math.min(128 * 1024, limit - offset), offset, vim.schedule_wrap(function(err, data)
        if files[path] ~= entry or err or not data or data == '' then
          uv.fs_close(fd)
          return
        end
        offset = offset + #data
        local last = 0
        local input = (partial or '') .. data
        local newline = input:find('\n', 1, true)
        while newline do
          if partial ~= nil or last > 0 then consume(names, input:sub(last + 1, newline - 1), kind) end
          last = newline
          newline = input:find('\n', last + 1, true)
        end
        if last > 0 then partial = input:sub(last + 1)
        elseif partial ~= nil then partial = #input <= max_bytes and input or nil end
        if offset < limit then return read() end
        uv.fs_close(fd)
        for _, key in ipairs({ 'names', 'custom' }) do
          for id, name in pairs(names[key]) do
            if not entry[key][id] then
              entry[key][id] = name
              older_titles_ready = true
            end
          end
        end
      end))
    end
    read()
  end)
end

local function get_file(path, kind)
  local stat = uv.fs_stat(path)
  local version = signature(stat)
  local cached = files[path]
  if cached and cached.version == version then return cached end
  local append = cached and version and cached.ino == stat.ino and cached.size < stat.size
    and stat.size - cached.offset <= max_bytes
  local entry = append and cached or { names = {}, custom = {} }
  entry.version = version
  files[path] = entry
  if not version then return entry end
  local fd = uv.fs_open(path, 'r', 0)
  if not fd then return entry end
  local offset = math.max(0, stat.size - max_bytes, append and entry.offset or 0)
  local data = uv.fs_read(fd, stat.size - offset, offset)
  uv.fs_close(fd)
  if not data then return entry end
  entry.ino, entry.size = stat.ino, stat.size
  if offset > 0 and (not append or offset ~= entry.offset) then
    local first_end = data:find('\n', 1, true) or #data
    offset, data = offset + first_end, data:sub(first_end + 1)
  end
  entry.offset = offset
  if not append and offset > 0 then read_older(path, entry, kind, offset) end
  local last = 0
  local newline = data:find('\n', 1, true)
  while newline do
    consume(entry, data:sub(last + 1, newline - 1), kind)
    last = newline
    newline = data:find('\n', last + 1, true)
  end
  entry.offset = offset + last
  return entry
end

function M.get(provider, state)
  local id = state.session_id
  if type(id) ~= 'string' or not id:match('^[%w_-]+$') then return title(state.title) end
  if provider == 'claude' then
    local path = state.transcript_path
    if type(path) == 'string' and vim.fs.basename(path) == id .. '.jsonl' then
      local directory = vim.env.CLAUDE_CONFIG_DIR or vim.fs.joinpath(vim.fn.expand('~'), '.claude')
      local root = uv.fs_realpath(vim.fs.joinpath(directory, 'projects'))
      local real = uv.fs_realpath(path)
      if not real then
        local parent = uv.fs_realpath(vim.fs.dirname(path))
        real = parent and vim.fs.joinpath(parent, vim.fs.basename(path))
      end
      if root and real and real:sub(1, #root + 1) == root .. '/' then
        local entry = get_file(real, provider)
        return entry.custom[id] or title(state.title) or entry.names[id]
      end
    end
  elseif provider == 'codex' then
    local directory = vim.env.CODEX_HOME or vim.fs.joinpath(vim.fn.expand('~'), '.codex')
    local entry = get_file(vim.fs.joinpath(directory, 'session_index.jsonl'), provider)
    return entry.names[id] or title(state.title)
  end
  return title(state.title)
end

function M.changed()
  if older_titles_ready then
    older_titles_ready = false
    return true
  end
  for path, entry in pairs(files) do
    if signature(uv.fs_stat(path)) ~= entry.version then return true end
  end
  return false
end

return M
