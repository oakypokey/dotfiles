-- Private, per-record workspace registry. Each record is replaced atomically;
-- writers touching different IDs therefore cannot lose one another's updates.
local M = {}
local uv = vim.uv
local uid = uv.getuid()

local function valid_id(id)
  return type(id) == 'string' and #id == 12 and id:match('^[0-9a-f]+$') ~= nil
end

local function fail(message)
  return nil, message
end

local function ensure_directory(path)
  local stat = uv.fs_lstat(path)
  if stat then
    if stat.type ~= 'directory' then return fail('registry path is not a directory') end
  else
    local ok, err = uv.fs_mkdir(path, 448) -- 0700
    if not ok then
      stat = uv.fs_lstat(path)
      if not stat or stat.type ~= 'directory' then return fail(err or 'cannot create registry directory') end
    end
  end
  stat = uv.fs_lstat(path)
  if not stat or stat.type ~= 'directory' or stat.uid ~= uid then
    return fail('registry directory is not owned by the current user')
  end
  if stat.mode and stat.mode % 512 ~= 448 then
    return fail('registry directory permissions must be 0700')
  end
  return true
end

local function normalize(item)
  if type(item) ~= 'table' or not valid_id(item.id) then return nil, 'invalid registry ID' end
  if type(item.path) ~= 'string' or item.path:sub(1, 1) ~= '/' or item.path:find('[%z\t\r\n]') then
    return nil, 'invalid registry path'
  end
  local id_ok, expected = pcall(vim.fn.sha256, item.path)
  if not id_ok or item.id ~= expected:sub(1, 12) then return nil, 'registry ID does not match path' end
  local project
  if item.project ~= nil then
    if type(item.project) ~= 'table' then return nil, 'invalid registry project' end
    project = {}
    for _, key in ipairs({ 'key', 'name', 'label', 'main_path' }) do
      if type(item.project[key]) ~= 'string' or item.project[key] == '' or item.project[key]:find('[%z\t\r\n]') then
        return nil, 'invalid registry project field: ' .. key
      end
      project[key] = item.project[key]
    end
    if type(item.project.git) ~= 'boolean' then
      return nil, 'invalid registry project field: git'
    end
    project.git = item.project.git
  end
  return { id = item.id, path = item.path, project = project }
end

local function safe_record(stat)
  return stat.type == 'file' and stat.uid == uid and stat.mode % 512 == 384
end

local function read_record(path, id)
  local stat, stat_err, stat_code = uv.fs_lstat(path)
  if not stat then return nil, stat_code == 'ENOENT' and 'missing' or stat_err end
  if not safe_record(stat) then
    return nil, 'unsafe registry record: ' .. id
  end
  local fd, err, open_code = uv.fs_open(path, 'r', 384)
  if not fd then return nil, open_code == 'ENOENT' and 'missing' or err end
  stat = uv.fs_fstat(fd)
  if not stat or not safe_record(stat) then
    uv.fs_close(fd)
    return nil, 'unsafe registry record: ' .. id
  end
  local data, read_err = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  if not data then return nil, read_err or 'cannot read registry record' end
  local ok, decoded = pcall(vim.json.decode, data)
  if not ok then return nil, 'invalid registry JSON: ' .. id end
  local item, validation_err = normalize(decoded)
  if not item or item.id ~= id then return nil, validation_err or 'registry ID mismatch: ' .. id end
  return item
end

function M.new(path)
  assert(type(path) == 'string' and path ~= '', 'registry path required')
  local store = { path = path }

  function store.read()
    local ok, err = ensure_directory(path)
    if not ok then return nil, err end
    local scan, scan_err = uv.fs_scandir(path)
    if not scan then return nil, scan_err end
    local records = {}
    while true do
      local name = uv.fs_scandir_next(scan)
      if not name then break end
      -- A process may have crashed before renaming its private temp file.
      if not name:match('^%.[0-9a-f]+%.%d+%.%d+%.tmp$') then
        if not valid_id(name) then return nil, 'unexpected entry in registry: ' .. name end
        local item, record_err = read_record(path .. '/' .. name, name)
        if not item and record_err ~= 'missing' then return nil, record_err end
        records[name] = item
      end
    end
    return records
  end

  function store.put(value)
    local item, validation_err = normalize(value)
    if not item then return fail(validation_err) end
    local ok, err = ensure_directory(path)
    if not ok then return fail(err) end
    local target = path .. '/' .. item.id
    local existing, inspect_err, inspect_code = uv.fs_lstat(target)
    if not existing and inspect_code ~= 'ENOENT' then return fail(inspect_err) end
    if existing and not safe_record(existing) then
      return fail('unsafe registry record: ' .. item.id)
    end
    local temp = path .. '/.' .. item.id .. '.' .. tostring(uv.os_getpid()) .. '.' .. tostring(math.random(1, 2147483647)) .. '.tmp'
    local fd, open_err = uv.fs_open(temp, 'wx', 384) -- 0600, exclusive create
    if not fd then return fail(open_err) end
    local data = vim.json.encode(item)
    local wrote, write_err = uv.fs_write(fd, data, 0)
    local sync_ok, sync_err
    if wrote == #data then sync_ok, sync_err = uv.fs_fsync(fd) end
    uv.fs_close(fd)
    if wrote ~= #data then uv.fs_unlink(temp); return fail(write_err or 'short write to registry record') end
    if not sync_ok then uv.fs_unlink(temp); return fail(sync_err or 'cannot sync registry record') end
    local renamed, rename_err = uv.fs_rename(temp, target)
    if not renamed then uv.fs_unlink(temp); return fail(rename_err or 'cannot replace registry record') end
    local dir_fd = uv.fs_open(path, 'r', 0)
    if dir_fd then uv.fs_fsync(dir_fd); uv.fs_close(dir_fd) end
    return true
  end

  function store.remove(id)
    if not valid_id(id) then return fail('invalid registry ID') end
    local ok, err = ensure_directory(path)
    if not ok then return fail(err) end
    local target = path .. '/' .. id
    local stat, stat_err, stat_code = uv.fs_lstat(target)
    if not stat and stat_code ~= 'ENOENT' then return fail(stat_err) end
    if not stat then return true end
    if not safe_record(stat) then
      return fail('unsafe registry record: ' .. id)
    end
    local removed, remove_err = uv.fs_unlink(target)
    if not removed then return fail(remove_err or 'cannot remove registry record') end
    local dir_fd = uv.fs_open(path, 'r', 0)
    if dir_fd then uv.fs_fsync(dir_fd); uv.fs_close(dir_fd) end
    return true
  end

  return store
end

return M
