local M = {}

M.markers = {
  deno = { 'deno.json', 'deno.jsonc', 'deno.lock', 'import_map.json' },
  node = { 'package.json', 'tsconfig.json', 'jsconfig.json' },
  bun = { 'bun.lock', 'bun.lockb', 'bunfig.toml' },
  pnpm = { 'pnpm-lock.yaml' },
  npm = { 'package-lock.json' },
  yarn = { 'yarn.lock' },
  vite = { 'vite.config.ts', 'vite.config.js', 'vite.config.mts', 'vite.config.mjs', 'vite.config.cjs' },
  vitest = { 'vitest.config.ts', 'vitest.config.js', 'vitest.config.mts', 'vitest.config.mjs', 'vitest.config.cjs' },
  jest = { 'jest.config.js', 'jest.config.ts', 'jest.config.mjs', 'jest.config.cjs' },
}

local function normalize(path)
  if not path then return nil end
  return vim.uv.fs_realpath(path) or vim.fs.normalize(path)
end

function M.has_marker(dir, markers)
  for _, marker in ipairs(markers) do
    if vim.uv.fs_stat(vim.fs.joinpath(dir, marker)) then return true end
  end
  return false
end

function M.find_path(path)
  if not path or path == '' then return nil end

  local stat = vim.uv.fs_stat(path)
  local dir = normalize(stat and stat.type == 'directory' and path or vim.fs.dirname(path))
  local node_root
  while dir do
    -- A Deno marker owns its entire subtree, including nested Node markers.
    if M.has_marker(dir, M.markers.deno) then return { kind = 'deno', root = dir } end
    if not node_root and M.has_marker(dir, M.markers.node) then node_root = dir end

    local parent = normalize(vim.fs.dirname(dir))
    if not parent or parent == dir then break end
    dir = parent
  end

  return node_root and { kind = 'node', root = node_root } or nil
end

function M.find(bufnr) return M.find_path(vim.api.nvim_buf_get_name(bufnr)) end

function M.root(bufnr)
  local project = M.find(bufnr)
  return project and project.root or nil
end

function M.package_manager(root)
  if not root then return nil end

  for _, manager in ipairs { 'bun', 'pnpm', 'yarn', 'npm' } do
    if M.has_marker(root, M.markers[manager]) then return manager end
  end

  return nil
end

function M.same_root(left, right) return normalize(left) == normalize(right) end

return M
