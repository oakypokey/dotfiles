local registry = require('workspace_poc.registry')
local uv = vim.uv or vim.loop
local root = vim.fn.tempname()
assert(uv.fs_mkdir(root, 448))
local path = root .. '/registry'
local store = registry.new(path)

local records, err = store.read()
assert(records and next(records) == nil, err or 'new registry was not empty')
local project_path = '/tmp/workspace-poc-registry-test'
local id = vim.fn.sha256(project_path):sub(1, 12)
local item = {
  id = id,
  path = project_path,
  project = { key = 'demo', name = 'Demo', label = 'Demo project', git = true, main_path = '/tmp/demo' },
}
assert(store.put(item))
records, err = store.read()
assert(records and vim.deep_equal(records[id], item), err or 'stored item mismatch')

local replacement = { id = id, path = project_path,
  project = { key = 'demo', name = 'Updated', label = 'Updated project', git = false, main_path = project_path } }
assert(store.put(replacement))
records = assert(store.read())
assert(vim.deep_equal(records[id], replacement), 'atomic replacement failed')
assert(not store.put({ id = 'bad', path = '/tmp/elsewhere' }), 'mismatched ID accepted')
assert(not store.put({ id = id, path = project_path, project = { name = 12 } }), 'invalid project metadata accepted')
assert(not store.put({ id = id, path = project_path, project = {
  key = 'demo', name = 'Demo', label = 'Demo', main_path = '/tmp/demo', git = '/tmp/demo/.git',
} }), 'non-boolean git metadata accepted')

local stat = assert(uv.fs_stat(path))
assert(stat.mode % 512 == 448, 'registry directory is not private')
local record_stat = assert(uv.fs_stat(path .. '/' .. id))
assert(record_stat.mode % 512 == 384, 'registry record is not private')

assert(store.remove(id))
records = assert(store.read())
assert(next(records) == nil, 'removed record still exists')

local fd = assert(uv.fs_open(path .. '/' .. id, 'w', 384))
assert(uv.fs_write(fd, '{broken json', 0))
uv.fs_close(fd)
local corrupted, corruption_err = store.read()
assert(not corrupted and corruption_err:find('invalid registry JSON', 1, true), 'corruption was not rejected')
assert(uv.fs_unlink(path .. '/' .. id))

assert(uv.fs_symlink('/tmp', path .. '/' .. id))
local unsafe, unsafe_err = store.read()
assert(not unsafe and unsafe_err:find('unsafe registry record', 1, true), 'symlink record was not rejected')
assert(uv.fs_unlink(path .. '/' .. id))

local temp_fd = assert(uv.fs_open(path .. '/.' .. id .. '.' .. tostring(uv.os_getpid()) .. '.1.tmp', 'w', 384))
assert(uv.fs_write(temp_fd, 'interrupted write', 0))
uv.fs_close(temp_fd)
records = assert(store.read())
assert(next(records) == nil, 'orphan temp file was treated as a record')

uv.fs_unlink(path)
uv.fs_unlink(path .. '/.' .. id .. '.' .. tostring(uv.os_getpid()) .. '.1.tmp')
uv.fs_rmdir(path)
uv.fs_rmdir(root)
print('workspace_poc registry: ok')
