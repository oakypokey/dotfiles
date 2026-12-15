-- Persistent child viewports, RPC, workspace registry, and Git worktree creation.
local M = {}

local uv = vim.uv
local agents = require('workspace_poc.agents')
local health = require('workspace_poc.health')
local git = require('workspace_poc.git')
local editor = require('workspace_poc.editor')
local probe = require('workspace_poc.probe')
local lifecycle = require('workspace_poc.lifecycle')
local terminal_route = require('workspace_poc.terminal_route')
local registry_store = require('workspace_poc.registry')
local config_dir = vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2)))
local socket_name = vim.env.NVIM_WORKSPACE_TMUX_SOCKET or 'nvim-workspaces-poc'
local socket_dir = vim.env.NVIM_WORKSPACE_SOCKET_DIR or ('/tmp/nvim-workspaces-' .. uv.getuid())
local registry
local active_item
local sidebar_buf
local sidebar_win
local viewport_win
local viewport_buf
local viewport_job
local viewport_session
local rows = {}
local collapsed = {}
local sidebar_collapsed = false
local agent_seen = {}
local snacks
local runtime
local refresh
local sidebar_ns = vim.api.nvim_create_namespace('workspace_poc_sidebar')
local marquee_timer
local marquee_tick = 0
local marquee_rows = {}
local agent_symbol = '◆'

local highlight_links = {
  Header = 'Title',
  Hint = 'Comment',
  Project = 'Directory',
  Active = 'Title',
  Muted = 'Comment',
  Starting = 'DiagnosticHint',
  Working = 'DiagnosticInfo',
  Attention = 'DiagnosticWarn',
  Error = 'DiagnosticError',
  Finished = 'String',
}

local function setup_highlights()
  for name, link in pairs(highlight_links) do
    vim.api.nvim_set_hl(0, 'WorkspacePoc' .. name, { default = true, link = link })
  end
end

local function setup_snacks()
  local ok, plugin = pcall(require, 'snacks')
  if not ok then
    vim.pack.add { require('util.github')('folke/snacks.nvim') }
    plugin = require('snacks')
  end
  plugin.setup { input = {}, picker = {} }
  snacks = plugin
end

local function fit(text, width)
  if vim.fn.strdisplaywidth(text) <= width then return text end
  local clipped = ''
  for index = 0, vim.fn.strchars(text) - 1 do
    local next_char = vim.fn.strcharpart(text, index, 1)
    if vim.fn.strdisplaywidth(clipped .. next_char .. '…') > width then break end
    clipped = clipped .. next_char
  end
  return clipped .. '…'
end

local function marquee_offset(text, width, tick)
  local last = 0
  while vim.fn.strdisplaywidth(vim.fn.strcharpart(text, last)) > width do last = last + 1 end
  local pause = 4
  local cycle = 2 * last + 2 * pause
  local position = tick % cycle
  if position < pause then return 0 end
  if position < pause + last then return position - pause + 1 end
  if position < 2 * pause + last then return last end
  return 2 * last + 2 * pause - position - 1
end

local function marquee_text(text, width, tick)
  if vim.fn.strdisplaywidth(text) <= width then return text end
  return fit(vim.fn.strcharpart(text, marquee_offset(text, width, tick)), width)
end

local function animate_sidebar()
  if sidebar_collapsed or not sidebar_buf or not vim.api.nvim_buf_is_valid(sidebar_buf) then return end
  marquee_tick = marquee_tick + 1
  for line, row in pairs(marquee_rows) do
    local value = row.prefix .. marquee_text(row.label, row.width, marquee_tick) .. (row.suffix or '')
    if vim.api.nvim_buf_get_lines(sidebar_buf, line - 1, line, false)[1] ~= value then
      vim.bo[sidebar_buf].modifiable = true
      vim.api.nvim_buf_set_lines(sidebar_buf, line - 1, line, false, { value })
      vim.bo[sidebar_buf].modifiable = false
      vim.api.nvim_buf_clear_namespace(sidebar_buf, sidebar_ns, line - 1, line)
      if row.style then
        vim.api.nvim_buf_set_extmark(sidebar_buf, sidebar_ns, line - 1, 0,
          { end_col = #value, hl_group = row.style })
      end
      if row.marker_style then
        local column = assert(value:find(agent_symbol, 1, true)) - 1
        vim.api.nvim_buf_set_extmark(sidebar_buf, sidebar_ns, line - 1, column,
          { end_col = column + #agent_symbol, hl_group = row.marker_style })
      end
    end
  end
end

local function status_highlight(status)
  if status == 'starting' then return 'WorkspacePocStarting' end
  if status == 'awaiting_permission' then return 'WorkspacePocAttention' end
  if status == 'error' or status == 'disconnected' then return 'WorkspacePocError' end
  if status == 'working' then return 'WorkspacePocWorking' end
  if status == 'turn_finished' then return 'WorkspacePocFinished' end
  return 'WorkspacePocMuted'
end

local function tmux(args)
  local cmd = { 'tmux', '-L', socket_name }
  vim.list_extend(cmd, args)
  return vim.system(cmd, { text = true }):wait(5000)
end

local function ensure_socket_dir()
  local stat = uv.fs_stat(socket_dir)
  if not stat then
    assert(uv.fs_mkdir(socket_dir, 448), 'cannot create private socket directory')
    stat = uv.fs_stat(socket_dir)
  end
  assert(stat.type == 'directory' and stat.uid == uv.getuid() and bit.band(stat.mode, 63) == 0,
    'socket directory must be owned by you and inaccessible to other users: ' .. socket_dir)
end

local function identity(path)
  local real = uv.fs_realpath(path)
  local stat = real and uv.fs_stat(real)
  assert(stat and stat.type == 'directory', 'directory does not exist: ' .. path)
  assert(not real:find('[\t\r\n]'), 'workspace path contains a tab or newline: ' .. path)
  local id = vim.fn.sha256(real):sub(1, 12)
  return id, real, 'ws-' .. id, socket_dir .. '/' .. id .. '.sock'
end

local function observe_agent(item, agent)
  local key = item.id .. '--' .. agent.id
  local sequence = agent.sequence or 0
  local previous = agent_seen[key]
  agent_seen[key] = { sequence = sequence, status = agent.status }
  if previous == nil or (sequence == previous.sequence and agent.status == previous.status) then return end
  local name = type(agent.name) == 'string' and agent.name or agent.provider
  if agent.status == 'working' and previous.status ~= 'working' then
    vim.notify(name .. ' working in ' .. vim.fn.fnamemodify(item.path, ':t'))
  elseif agent.status == 'awaiting_permission' and previous.status ~= agent.status then
    vim.notify(name .. ' needs permission in ' .. vim.fn.fnamemodify(item.path, ':t'), vim.log.levels.WARN)
  elseif agent.status == 'turn_finished' and previous.status ~= agent.status then
    vim.notify(name .. ' turn finished in ' .. vim.fn.fnamemodify(item.path, ':t'))
  elseif (agent.status == 'error' or agent.status == 'disconnected') and previous.status ~= agent.status then
    vim.notify(name .. ' disconnected in ' .. vim.fn.fnamemodify(item.path, ':t'), vim.log.levels.ERROR)
  end
end

local function agent_priority(agent)
  local priority = { awaiting_permission = 3, error = 3, disconnected = 3, working = 2, turn_finished = 1 }
  local best = priority[agent.status] or 0
  for _, child in ipairs(agent.children or {}) do best = math.max(best, priority[child.status] or 0) end
  return best
end

refresh = function()
  if not sidebar_buf or not vim.api.nvim_buf_is_valid(sidebar_buf) then return end
  rows = { [1] = { kind = 'toggle' } }
  marquee_tick = 0
  marquee_rows = {}
  if sidebar_collapsed then
    local marker = runtime.snapshot.status == 'disconnected' and ' ›!' or ' ›'
    for _, item in ipairs(runtime.snapshot.items) do
      for _, agent in ipairs(agents.list(item, item.windows)) do
        observe_agent(item, agent)
        local priority = agent_priority(agent)
        if priority == 3 then
          marker = ' ›!'
        elseif priority == 1 and marker == ' ›' then
          marker = ' ›✓'
        end
      end
    end
    vim.bo[sidebar_buf].modifiable = true
    vim.api.nvim_buf_set_lines(sidebar_buf, 0, -1, false, { marker })
    vim.bo[sidebar_buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(sidebar_buf, sidebar_ns, 0, -1)
    vim.api.nvim_buf_set_extmark(sidebar_buf, sidebar_ns, 0, 0,
      { end_col = #marker, hl_group = marker:find('!', 1, true) and 'WorkspacePocAttention' or 'WorkspacePocHeader' })
    return
  end
  local lines = {
    '  WORKSPACES             ‹',
    '  [a] Add   [w] Worktree',
    '  [A] Agent [e] Editor',
    '  [r] Refresh [b] Fold',
    '  [s] Stop  [u] Unregister',
    '  [W] Discover [d] Review',
    '  : Parent   :: Child',
    '  ────────────────────────',
  }
  local styles = {
    [1] = 'WorkspacePocHeader',
    [2] = 'WorkspacePocHint',
    [3] = 'WorkspacePocHint',
    [4] = 'WorkspacePocHint',
    [5] = 'WorkspacePocHint',
    [6] = 'WorkspacePocHint',
    [7] = 'WorkspacePocHint',
    [8] = 'WorkspacePocMuted',
  }
  local agent_markers = {}
  local found = runtime.snapshot.items
  if runtime.snapshot.registry_error then
    lines[#lines + 1] = '  Registry unavailable'
    styles[#lines] = 'WorkspacePocError'
  end
  if runtime.snapshot.status == 'disconnected' then
    lines[#lines + 1] = '  tmux disconnected'
    styles[#lines] = 'WorkspacePocError'
  end
  local groups = {}
  local total_agents, working_agents, attention_agents = 0, 0, 0
  for _, item in ipairs(found) do
    local project = item.project
    local key, name, label, is_git, main_path = project.key, project.name, project.label, project.git, project.main_path
    if not groups[key] then groups[key] = { key = key, name = name, git = is_git, workspaces = {} } end
    if not groups[key].source or item.path == main_path or active_item and item.id == active_item.id then groups[key].source = item end
    item.label = label
    item.agent_states = agents.list(item, item.windows)
    for _, agent in ipairs(item.agent_states) do
      observe_agent(item, agent)
      local priority = agent_priority(agent)
      groups[key].priority = math.max(groups[key].priority or 0, priority)
      total_agents = total_agents + 1
      if priority == 2 then working_agents = working_agents + 1 end
      if priority == 3 then attention_agents = attention_agents + 1 end
    end
    table.insert(groups[key].workspaces, item)
  end
  local ordered = {}
  for _, group in pairs(groups) do table.insert(ordered, group) end
  table.sort(ordered, function(a, b) return a.name:lower() < b.name:lower() end)
  for _, group in ipairs(ordered) do
    group.attention = ({ [1] = '✓', [2] = '◉', [3] = '!' })[group.priority]
    local line = #lines + 1
    rows[line] = { kind = 'project', key = group.key, source = group.source, git = group.git, name = group.name }
    local prefix = string.format('  %s ', collapsed[group.key] and '▸' or '▾')
    local suffix = group.attention and ' ' .. group.attention or ''
    lines[line] = prefix .. fit(group.name, 28 - vim.fn.strdisplaywidth(prefix .. suffix)) .. suffix
    styles[line] = group.priority == 3 and 'WorkspacePocAttention' or 'WorkspacePocProject'
    if not collapsed[group.key] then
      table.sort(group.workspaces, function(a, b) return a.label < b.label end)
      for _, item in ipairs(group.workspaces) do
        local workspace_line = #lines + 1
        rows[workspace_line] = { kind = 'workspace', item = item, git = group.git, name = group.name }
        local editor_status = item.editor_status
        if runtime.snapshot.status == 'disconnected' then editor_status = 'disconnected' end
        local marker = active_item and item.id == active_item.id and '●' or '○'
        local workspace_prefix = '    ' .. marker .. ' '
        local label = item.label
        if item.path_missing then
          label = label .. ' [missing]'
        elseif not item.running then
          label = label .. ' [stopped]'
        end
        local count = item.git_dirty_count
        local suffix = count and count > 0 and (' *' .. count) or ''
        local available = 22 - #suffix
        lines[workspace_line] = workspace_prefix .. marquee_text(label, available, marquee_tick) .. suffix
        styles[workspace_line] = active_item and item.id == active_item.id and 'WorkspacePocActive' or 'WorkspacePocMuted'
        if vim.fn.strdisplaywidth(label) > available then
          marquee_rows[workspace_line] = { prefix = workspace_prefix, label = label, width = available, suffix = suffix,
            style = styles[workspace_line] }
        end
        if item.editor_window then
          local editor_line = #lines + 1
          rows[editor_line] = { kind = 'editor', item = item, git = group.git, name = group.name }
          if editor_status == 'disconnected' then
            lines[editor_line] = '      × Editor disconnected'
            styles[editor_line] = 'WorkspacePocError'
          else
            lines[editor_line] = editor_status == 'connected' and '      ○ Editor' or '      … Editor'
            styles[editor_line] = 'WorkspacePocMuted'
          end
        end
        for window_name in pairs(item.windows or {}) do
          if window_name:match('^terminal%-%d+$') then
            local terminal_line = #lines + 1
            rows[terminal_line] = { kind = 'terminal', item = item, window_name = window_name }
            lines[terminal_line] = '      ○ Terminal ' .. window_name:match('%d+$')
            styles[terminal_line] = 'WorkspacePocMuted'
          end
        end
        for _, agent in ipairs(item.agent_states) do
          local agent_line = #lines + 1
          rows[agent_line] = { kind = 'agent', item = item, agent_id = agent.id }
          local label = type(agent.name) == 'string' and agent.name or '#' .. agent.id:sub(-4)
          local agent_prefix = '     ' .. agent_symbol .. ' ' .. agent.provider .. ': '
          local label_width = math.max(1, 28 - vim.fn.strdisplaywidth(agent_prefix))
          lines[agent_line] = agent_prefix .. marquee_text(label, label_width, marquee_tick)
          agent_markers[agent_line] = status_highlight(agent.status)
          if vim.fn.strdisplaywidth(label) > label_width then
            marquee_rows[agent_line] = { prefix = agent_prefix, label = label, width = label_width,
              marker_style = agent_markers[agent_line] }
          end
          local children_by_parent = {}
          local child_ids = {}
          for _, child in ipairs(agent.children) do child_ids[child.id] = true end
          for _, child in ipairs(agent.children) do
            local parent_id = child.parent_id and child_ids[child.parent_id] and child.parent_id or ''
            children_by_parent[parent_id] = children_by_parent[parent_id] or {}
            table.insert(children_by_parent[parent_id], child)
          end
          local visited = {}
          local function draw_children(siblings, prefix)
            for index, child in ipairs(siblings) do
              if not visited[child.id] then
                visited[child.id] = true
                local branch = index == #siblings and '└' or '├'
                local child_line = #lines + 1
                rows[child_line] = { kind = 'subagent', item = item, agent_id = agent.id, child_id = child.id }
                lines[child_line] = fit(string.format('       %s%s %s %s #%s', prefix, branch,
                  agent_symbol, child.label, child.id:sub(-4)), 28)
                agent_markers[child_line] = status_highlight(child.status)
                local indent = vim.fn.strdisplaywidth(prefix) < 10
                  and prefix .. (index == #siblings and '  ' or '│ ') or prefix
                draw_children(children_by_parent[child.id] or {}, indent)
              end
            end
          end
          draw_children(children_by_parent[''] or {}, '')
          for _, child in ipairs(agent.children) do
            if not visited[child.id] then draw_children({ child }, '') end
          end
        end
      end
    end
    lines[#lines + 1] = ''
  end
  if #found == 0 then
    lines[#lines + 1] = runtime.snapshot.status == 'checking' and '  Discovering workspaces'
      or '  No workspaces yet'
    styles[#lines] = 'WorkspacePocMuted'
  else
    lines[#lines + 1] = fit(string.format('  %d projects · %d spaces', #ordered, #found), 28)
    styles[#lines] = 'WorkspacePocHint'
    if total_agents > 0 then
      lines[#lines + 1] = fit(string.format('  %d agents  ◉%d  !%d',
        total_agents, working_agents, attention_agents), 28)
      styles[#lines] = attention_agents > 0 and 'WorkspacePocAttention' or 'WorkspacePocHint'
    end
  end
  vim.bo[sidebar_buf].modifiable = true
  vim.api.nvim_buf_set_lines(sidebar_buf, 0, -1, false, lines)
  vim.bo[sidebar_buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(sidebar_buf, sidebar_ns, 0, -1)
  for line, group in pairs(styles) do
    vim.api.nvim_buf_set_extmark(sidebar_buf, sidebar_ns, line - 1, 0,
      { end_col = #lines[line], hl_group = group })
  end
  for line, group in pairs(agent_markers) do
    local column = assert(lines[line]:find(agent_symbol, 1, true)) - 1
    vim.api.nvim_buf_set_extmark(sidebar_buf, sidebar_ns, line - 1, column,
      { end_col = column + #agent_symbol, hl_group = group })
  end
end

local function focus_viewport()
  if not viewport_win or not vim.api.nvim_win_is_valid(viewport_win) then return end
  vim.api.nvim_set_current_win(viewport_win)
  if viewport_buf and vim.api.nvim_buf_is_valid(viewport_buf) and vim.bo[viewport_buf].buftype == 'terminal' then
    vim.cmd.startinsert()
  end
end

M.focus_viewport = focus_viewport

function M.toggle_sidebar()
  if not sidebar_win or not vim.api.nvim_win_is_valid(sidebar_win) then return end
  sidebar_collapsed = not sidebar_collapsed
  vim.api.nvim_win_set_width(sidebar_win, sidebar_collapsed and 3 or 28)
  refresh()
  if sidebar_collapsed and vim.api.nvim_get_current_win() == sidebar_win then focus_viewport() end
end

local function detach_viewport()
  if viewport_job then
    pcall(vim.fn.jobstop, viewport_job)
    vim.fn.jobwait({ viewport_job }, 1000)
    viewport_job = nil
  end
  if viewport_buf and vim.api.nvim_buf_is_valid(viewport_buf) then
    if viewport_win and vim.api.nvim_win_is_valid(viewport_win) then
      vim.api.nvim_win_set_buf(viewport_win, vim.api.nvim_create_buf(false, true))
    end
    pcall(vim.api.nvim_buf_delete, viewport_buf, { force = true })
  end
  viewport_buf = nil
  viewport_session = nil
end

local function child_command(item)
  local child_init = vim.fn.fnamemodify(vim.env.NVIM_WORKSPACE_CHILD_INIT or
    vim.fs.joinpath(config_dir, 'init.lua'), ':p')
  assert(uv.fs_stat(child_init), 'child init.lua does not exist: ' .. child_init)
  local child_config_dir = vim.fs.dirname(child_init)
  local bootstrap = 'lua vim.opt.rtp:prepend(' .. vim.json.encode(child_config_dir) .. ')'
  return table.concat({
    'exec env -u NVIM', 'NVIM_ROLE=child',
    'NVIM_WORKSPACE_PATH=' .. vim.fn.shellescape(item.path),
    'NVIM_WORKSPACE_TMUX_SOCKET=' .. vim.fn.shellescape(socket_name),
    'NVIM_WORKSPACE_SOCKET_DIR=' .. vim.fn.shellescape(socket_dir),
    vim.fn.shellescape(vim.v.progpath),
    '--cmd', vim.fn.shellescape(bootstrap), '-u', vim.fn.shellescape(child_init),
    '--listen', vim.fn.shellescape(item.socket),
  }, ' ')
end

local function prepare_child_socket(socket)
  local original = uv.fs_lstat(socket)
  if not original then return end
  assert(original.type == 'socket', 'child RPC path is not a socket: ' .. socket)
  local connected
  local pipe = uv.new_pipe(false)
  pipe:connect(socket, function(err) connected = err or true end)
  vim.wait(1000, function() return connected ~= nil end, 20)
  pipe:close()
  local current = uv.fs_lstat(socket)
  if not current then return end
  assert(type(connected) == 'string' and connected:match('^ECONNREFUSED')
    and current.dev == original.dev and current.ino == original.ino,
    'child RPC socket may still be active: ' .. socket .. ' (' .. tostring(connected) .. ')')
  assert(uv.fs_unlink(socket), 'cannot remove stale RPC socket: ' .. socket)
end

local function project_at_registration(path)
  local metadata = health.project(path)
  if vim.fn.executable('git') ~= 1 then return metadata end
  local opts = { text = true, clear_env = true, env = git.env() }
  local common = vim.system({ 'git', '-C', path, 'rev-parse', '--path-format=absolute', '--git-common-dir' },
    opts):wait(1000)
  if common.code == 0 then
    metadata.key = vim.trim(common.stdout)
    metadata.main_path = vim.fs.dirname(metadata.key)
    metadata.name = vim.fs.basename(metadata.main_path)
    metadata.git = true
    local branch = vim.system({ 'git', '-C', path, 'symbolic-ref', '--quiet', '--short', 'HEAD' },
      opts):wait(1000)
    if branch.code == 0 then metadata.label = vim.trim(branch.stdout) end
  end
  return metadata
end

local function ensure_editor(item)
  lifecycle.with_registry(registry, function(records)
    local session = lifecycle.session(tmux, item)
    if not records[item.id] then
      local id = identity(item.path)
      assert(id == item.id, 'workspace identity no longer matches: ' .. item.path)
      assert(registry.put({ id = item.id, path = item.path, project = project_at_registration(item.path) }))
    end
    if session and agents.has_editor(item) then return agents.editor(item) end
    local id = identity(item.path)
    assert(id == item.id, 'workspace identity no longer matches: ' .. item.path)
    ensure_socket_dir()
    prepare_child_socket(item.socket)
    local command = child_command(item)
    local args = session and { 'new-window', '-d', '-t', session, '-n', 'editor', '-c', item.path, command }
      or { 'new-session', '-d', '-s', item.name, '-c', item.path, '-n', 'editor', command,
        ';', 'set-option', '-t', item.name, '@workspace_path', item.path }
    local result = tmux(args)
    assert(result.code == 0, result.stderr)
    agents.editor(item)
  end)
  runtime.request()
end

local function switch(item, target)
  if not item then return end
  if not viewport_win or not vim.api.nvim_win_is_valid(viewport_win) then return end
  local session = item.name
  if target == 'editor' then
    ensure_editor(item)
  elseif target and target:match('^terminal%-%d+$') then
    assert(item.windows and item.windows[target] == true, 'terminal window is no longer available')
    local result = tmux({ 'select-window', '-t', '=' .. item.name .. ':' .. target })
    assert(result.code == 0, result.stderr)
  elseif target then
    session = agents.attach(item, target) or item.name
  end
  if active_item and active_item.id == item.id and viewport_session == session
    and viewport_buf and vim.api.nvim_buf_is_valid(viewport_buf)
    and viewport_job and vim.fn.jobwait({ viewport_job }, 0)[1] == -1 then
    focus_viewport()
    runtime.request()
    refresh()
    return
  end
  detach_viewport()
  active_item = item
  viewport_session = session
  -- Only the dedicated managed tmux server receives this option.
  local mouse = tmux({ 'set-option', '-g', 'mouse', 'on' })
  assert(mouse.code == 0, mouse.stderr)
  vim.api.nvim_set_current_win(viewport_win)
  viewport_buf = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_win_set_buf(viewport_win, viewport_buf)
  local attached_buf = viewport_buf
  local attached_session = session
  -- The parent may itself run inside tmux. Clear its client marker for this attachment.
  local ok, job = pcall(vim.fn.termopen,
    { 'env', '-u', 'TMUX', 'tmux', '-L', socket_name, 'attach-session', '-t', '=' .. session }, {
      on_exit = function()
        vim.schedule(function()
          if active_item and active_item.id == item.id and viewport_buf == attached_buf
            and viewport_session == attached_session then
            active_item = nil
            viewport_job = nil
            detach_viewport()
            refresh()
          end
        end)
      end,
    })
  if not ok or job <= 0 then
    active_item = nil
    detach_viewport()
    refresh()
    error(ok and 'failed to attach workspace terminal' or job)
  end
  viewport_job = job
  vim.keymap.set('t', '<C-g><C-g>', function()
    vim.cmd.stopinsert()
    if sidebar_win and vim.api.nvim_win_is_valid(sidebar_win) then vim.api.nvim_set_current_win(sidebar_win) end
  end, { buffer = viewport_buf, desc = 'Focus workspace sidebar' })
  vim.keymap.set('t', ':', function()
    vim.cmd.stopinsert()
    if sidebar_win and vim.api.nvim_win_is_valid(sidebar_win) then
      vim.api.nvim_set_current_win(sidebar_win)
      vim.api.nvim_feedkeys(':', 'n', false)
    end
  end, { buffer = viewport_buf, desc = 'Open parent command line' })
  vim.keymap.set('t', '<C-g>:', ':', { buffer = viewport_buf, desc = 'Send literal colon to child' })
  for key, direction in pairs({ h = 'left', j = 'down', k = 'up', l = 'right' }) do
    vim.keymap.set('t', '<C-g>' .. key, function()
      local ok, result = pcall(terminal_route.navigate, tmux,
        { name = viewport_session or item.name, path = item.path }, direction)
      if not ok then vim.notify(result, vim.log.levels.ERROR)
      elseif not result and viewport_job then vim.api.nvim_chan_send(viewport_job, '\007' .. key) end
    end, { buffer = viewport_buf, desc = 'Focus ' .. direction .. ' agent pane' })
  end
  focus_viewport()
  runtime.request()
  refresh()
end

local function activate_row(line)
  local row = rows[line]
  if not row then return end
  if row.kind == 'toggle' then
    M.toggle_sidebar()
  elseif row.kind == 'project' then
    collapsed[row.key] = not collapsed[row.key]
    refresh()
  elseif row.kind == 'subagent' then
    local ok, err = pcall(agents.view, row.item, row.agent_id, row.child_id)
    if not ok then vim.notify(err, vim.log.levels.ERROR) end
  else
    local target = row.kind == 'agent' and row.agent_id
      or row.kind == 'terminal' and row.window_name or 'editor'
    local ok, err = pcall(switch, row.item, target)
    if not ok then vim.notify(err, vim.log.levels.ERROR) end
  end
end

local function selected_workspace()
  local row = rows[vim.api.nvim_win_get_cursor(sidebar_win)[1]]
  return row and (row.item or row.source) or nil
end

local function open_agent(name)
  local item = selected_workspace()
  if not item then return vim.notify('Select a workspace or project', vim.log.levels.WARN) end
  local function start(provider, session_name)
    if not provider then return end
    local ok, err = pcall(function()
      ensure_editor(item)
      local agent_id = agents.start(item, provider, session_name)
      switch(item, agent_id)
    end)
    if not ok then return vim.notify(err, vim.log.levels.ERROR) end
  end
  local function prompt_name(provider)
    if not provider then return end
    if not vim.tbl_contains(agents.available(), provider) then
      return vim.notify('Unknown agent provider: ' .. provider, vim.log.levels.ERROR)
    end
    snacks.input({ prompt = 'Agent session name:', default = agents.default_name(item, provider) }, function(value)
      if value ~= nil then start(provider, value) end
    end)
  end
  if name then return prompt_name(name) end
  local available = agents.available()
  snacks.picker.select(available, { prompt = 'Agent provider:' }, prompt_name)
end

M.register_agent_provider = agents.register
M.agent_status = agents.list

local function add(path)
  local id, real, name, socket = identity(path)
  switch({ id = id, name = name, path = real, socket = socket }, 'editor')
end

local function branch_check(source, branch, new_branch)
  assert(branch ~= '', 'branch name is required')
  local opts = { text = true, clear_env = true, env = git.env() }
  local valid = vim.system({ 'git', 'check-ref-format', 'refs/heads/' .. branch }, opts):wait(5000)
  assert(not branch:match('^-'), 'invalid branch name: ' .. branch)
  assert(valid.code == 0, 'invalid branch name: ' .. branch)
  local exists = vim.system({ 'git', '-C', source, 'show-ref', '--quiet', '--verify', 'refs/heads/' .. branch },
    opts):wait(5000)
  if new_branch then
    assert(exists.code ~= 0, 'branch already exists: ' .. branch)
  else
    assert(exists.code == 0, 'local branch does not exist: ' .. branch)
  end
end

local function default_worktree_path(source, project_name, branch)
  local suffix = branch:gsub('[^%w%._%-]+', '-')
  if suffix == '' then suffix = vim.fn.sha256(branch):sub(1, 8) end
  return vim.fs.joinpath(vim.fn.fnamemodify(source, ':h'), project_name .. '-' .. suffix)
end

function M.create_worktree(source_path, branch, target_path, opts)
  opts = opts or {}
  local source = assert(uv.fs_realpath(source_path), 'source workspace does not exist')
  local system_opts = { text = true, clear_env = true, env = git.env() }
  local project = vim.system({ 'git', '-C', source, 'rev-parse', '--git-common-dir' }, system_opts):wait(1000)
  assert(project.code == 0, 'select a Git project or workspace')
  branch = vim.trim(branch or '')
  branch_check(source, branch, opts.new_branch == true)
  assert(target_path and target_path ~= '', 'worktree path is required')
  local target = vim.fn.fnamemodify(vim.fn.expand(target_path), ':p'):gsub('/+$', '')
  assert(target ~= '' and not uv.fs_lstat(target), 'worktree path already exists: ' .. target)
  local parent = uv.fs_stat(vim.fn.fnamemodify(target, ':h'))
  assert(parent and parent.type == 'directory', 'worktree parent directory does not exist')
  local args = { 'git', '-C', source, 'worktree', 'add' }
  if opts.new_branch then
    vim.list_extend(args, { '-b', branch, target, 'HEAD' })
  else
    vim.list_extend(args, { target, branch })
  end
  local result = vim.system(args, system_opts):wait()
  assert(result.code == 0, vim.trim(result.stderr))
  local ok, err = pcall(add, target)
  if not ok then error('worktree created at ' .. target .. ', but child launch failed: ' .. tostring(err)) end
  return target
end

local function prompt_worktree()
  local row = rows[vim.api.nvim_win_get_cursor(sidebar_win)[1]]
  if not row then return vim.notify('Select a project or workspace', vim.log.levels.WARN) end
  if not row.git then return vim.notify('Worktrees require a Git project', vim.log.levels.WARN) end
  local source = row.source or row.item
  vim.ui.select({ 'New branch from ' .. source.label, 'Existing local branch' },
    { prompt = 'Create worktree:' }, function(choice, index)
      if not choice then return end
      local new_branch = index == 1
      vim.ui.input({ prompt = 'Branch name: ' }, function(branch)
        if not branch or branch == '' then return end
        branch = vim.trim(branch)
        local ok, err = pcall(branch_check, source.path, branch, new_branch)
        if not ok then return vim.notify(err, vim.log.levels.ERROR) end
        vim.ui.input({ prompt = 'Worktree path: ', default = default_worktree_path(source.path, row.name, branch) },
          function(path)
            if not path or path == '' then return end
            local created, result = pcall(M.create_worktree, source.path, branch, path, { new_branch = new_branch })
            if not created then vim.notify(result, vim.log.levels.ERROR) end
          end)
      end)
    end)
end

local function eval_child(item, expression, arg, callback)
  editor.eval(socket_name, item, expression, arg, callback)
end

local function rpc_result(result, on_success)
  if result.status == 'ok' then
    if on_success then on_success(result.value) end
  elseif result.status == 'unavailable' then
    vim.notify('Child RPC socket unavailable', vim.log.levels.WARN)
  elseif result.status == 'timeout' then
    vim.notify('Child RPC timed out', vim.log.levels.WARN)
  elseif result.status == 'identity_mismatch' then
    vim.notify('Child RPC socket belongs to a different editor', vim.log.levels.ERROR)
  else
    vim.notify('Child RPC failed', vim.log.levels.ERROR)
  end
end

local function status()
  local item = active_item
  if not item then return vim.notify('No active workspace', vim.log.levels.WARN) end
  eval_child(item, [[vim.json.encode({
    cwd = vim.fn.getcwd(), file = vim.api.nvim_buf_get_name(0),
    modified = vim.bo.modified, pid = vim.fn.getpid(),
  })]], nil, function(result)
    rpc_result(result, function(value)
      local ok, decoded = pcall(vim.json.decode, value)
      if ok then
        vim.notify(vim.inspect(decoded))
      else
        vim.notify('Child RPC returned an invalid status', vim.log.levels.ERROR)
      end
    end)
  end)
end

local function send_child(item, expression, arg)
  local function send(attempt)
    eval_child(item, expression, arg, function(result)
      -- Retry only when no connection was made, so a command cannot run twice.
      if result.status == 'unavailable' and attempt < 3 then
        vim.defer_fn(function() send(attempt + 1) end, 150)
      else
        rpc_result(result)
      end
    end)
  end
  send(1)
end

local function send_child_command(command)
  local item = active_item
  if not item then return vim.notify('No active child workspace', vim.log.levels.WARN) end
  local route_item = { name = viewport_session or item.name, path = item.path }
  local routed, route_result = pcall(terminal_route.route, tmux, route_item, command)
  if not routed then return vim.notify('Could not create agent terminal split: ' .. tostring(route_result), vim.log.levels.ERROR) end
  if route_result then return focus_viewport() end
  local closed, handled, close_message = pcall(terminal_route.close, tmux, route_item, command)
  if not closed then return vim.notify('Could not close agent terminal: ' .. tostring(handled), vim.log.levels.ERROR) end
  if handled then
    if close_message then vim.notify(close_message, vim.log.levels.WARN) end
    if not close_message then runtime.request(true) end
    return focus_viewport()
  end
  local selected, select_err = pcall(switch, item, 'editor')
  if not selected then return vim.notify(select_err, vim.log.levels.ERROR) end
  send_child(item, [[vim.schedule_wrap(function(command)
    local ok, result = pcall(vim.cmd, command)
    if not ok then vim.notify("Child command failed: " .. tostring(result), vim.log.levels.ERROR) end
  end)(_A) or 1]], command)
end

local function request_refresh()
  runtime.request(true)
  refresh()
end

local function workspace_for_lifecycle(path)
  if not path then
    return assert(selected_workspace(), 'Select a workspace or project')
  end
  local absolute = vim.fs.normalize(vim.fn.fnamemodify(path, ':p'), { expand_env = false })
  local real = uv.fs_realpath(absolute)
  if not real then
    for parent in vim.fs.parents(absolute) do
      local existing = uv.fs_realpath(parent)
      if existing then
        local suffix = absolute:sub(#parent + (parent == '/' and 1 or 2))
        real = suffix == '' and existing or vim.fs.joinpath(existing, suffix)
        break
      end
    end
  end
  real = real or absolute
  local id = vim.fn.sha256(real):sub(1, 12)
  return { id = id, path = real, name = 'ws-' .. id, socket = vim.fs.joinpath(socket_dir, id .. '.sock') }
end

function M.stop_workspace(path, callback)
  local item = workspace_for_lifecycle(path)
  lifecycle.stop(tmux, socket_name, registry, item, function(stopped, err)
    request_refresh()
    if callback then return callback(stopped, err) end
    if err then vim.notify(err, vim.log.levels.WARN) end
  end)
end

function M.unregister_workspace(path)
  local item = workspace_for_lifecycle(path)
  lifecycle.with_registry(registry, function(records)
    assert(records[item.id], 'Workspace is already unregistered')
    lifecycle.assert_inactive(tmux, item)
    assert(registry.remove(item.id))
  end)
  request_refresh()
end

function M.with_inactive_workspace(path, action)
  local item = workspace_for_lifecycle(path)
  return lifecycle.with_registry(registry, function(records)
    lifecycle.assert_inactive(tmux, item)
    return action(item.path, records[item.id])
  end)
end

local function lifecycle_command(action, path)
  local ok, err = pcall(action, path)
  if not ok then vim.notify(err, vim.log.levels.WARN) end
end

local function git_workspace(path)
  local item = path and workspace_for_lifecycle(path) or selected_workspace() or active_item
  return assert(item, 'Select a Git workspace or project')
end

function M.discover_worktrees(path)
  local source = git_workspace(path)
  git.list_worktrees(source.path, function(worktrees, err)
    if not worktrees then return vim.notify(err, vim.log.levels.ERROR) end
    local available = vim.tbl_filter(function(tree)
      local stat = uv.fs_stat(tree.path)
      return not tree.bare and not tree.prunable and stat and stat.type == 'directory'
    end, worktrees)
    if #available == 0 then return vim.notify('No available worktrees', vim.log.levels.WARN) end
    vim.ui.select(available, {
      prompt = 'Register and open Git worktree',
      format_item = function(tree) return (tree.branch or 'detached HEAD') .. '  ' .. vim.fn.strtrans(tree.path) end,
    }, function(tree)
      if not tree then return end
      -- The picker can stay open while a different repository takes over this path.
      git.list_worktrees(source.path, function(current, list_err)
        if not current then return vim.notify(list_err, vim.log.levels.ERROR) end
        for _, entry in ipairs(current) do
          if entry.path == tree.path and not entry.bare and not entry.prunable then
            return lifecycle_command(add, tree.path)
          end
        end
        vim.notify('Worktree changed during selection. Try again', vim.log.levels.WARN)
      end)
    end)
  end)
end

function M.review_worktree(path)
  local item = git_workspace(path)
  switch(item, 'editor')
  send_child(item, [[vim.schedule_wrap(function(args)
    local ok, err = pcall(function() assert(loadfile(args.script))()(args.path) end)
    if not ok then vim.notify(tostring(err), vim.log.levels.ERROR) end
  end)(_A) or 1]], { path = item.path, script = vim.fs.joinpath(config_dir, 'lua/workspace_poc/review.lua') })
end

function M.archive_worktree(path)
  local item = git_workspace(path)
  local original = assert(uv.fs_stat(item.path), 'Worktree directory is unavailable')
  local repository = assert(git.repository_identity(item.path))
  vim.ui.select({ 'Keep worktree', 'Archive worktree' }, {
    prompt = 'Archive and lock Git worktree beside ' .. vim.fn.strtrans(item.path) .. '?',
  }, function(_, choice)
    if choice ~= 2 then return end
    local ok, archive = pcall(M.with_inactive_workspace, item.path, function(target, record)
      assert(record, 'Register the worktree before archiving it')
      assert(target == item.path, 'Worktree path changed during confirmation')
      local current = uv.fs_stat(target)
      assert(current and current.dev == original.dev and current.ino == original.ino,
        'Worktree changed during confirmation. Try again')
      assert(vim.deep_equal(repository, assert(git.repository_identity(target))),
        'Repository changed during confirmation. Try again')
      assert(record.project.git and repository.path == uv.fs_realpath(record.project.key),
        'Repository changed since registration. Unregister the old entry first')
      local trees = assert(git.list_worktrees(target))
      local primary = assert(trees[1], 'Cannot identify the primary worktree')
      local tree = vim.iter(trees):find(function(entry) return uv.fs_realpath(entry.path) == target end)
      assert(tree and tree ~= primary, 'Select a linked worktree to archive. The primary worktree is protected')
      assert(not tree.locked and not tree.prunable, 'Worktree is locked or unavailable')
      vim.notify('Checking and archiving worktree at ' .. vim.fn.strtrans(target))
      vim.cmd.redraw()
      local archived, result = git.archive_worktree(primary.path, target)
      assert(archived, result)
      return result
    end)
    request_refresh()
    if not ok then return vim.notify(archive, vim.log.levels.WARN) end
    vim.notify('Worktree moved to archive at ' .. vim.fn.strtrans(archive)
      .. '. Git still records it at its old path. From the verified original repository, run git worktree repair '
      .. vim.fn.shellescape(archive) .. ' before using the archive with Git. Use Unregister to remove the original workspace entry')
  end)
end

function M.delete_branch(branch, path)
  local item = git_workspace(path)
  local function confirm(ref)
    if not ref or ref == '' then return end
    local original, reason = git.branch_identity(item.path, ref)
    if not original then return vim.notify(reason, vim.log.levels.WARN) end
    vim.ui.select({ 'Keep branch', 'Delete branch' }, {
      prompt = 'Delete local branch ' .. ref .. ' (' .. original.oid:sub(1, 12) .. ') in '
        .. vim.fn.strtrans(item.path) .. '?',
    }, function(_, choice)
      if choice ~= 2 then return end
      local invoked, ok, err = pcall(git.delete_branch, item.path, ref, original)
      if not invoked or not ok then return vim.notify(err or ok, vim.log.levels.WARN) end
      request_refresh()
      vim.notify('Deleted local branch ' .. ref)
    end)
  end
  if branch then return confirm(branch) end
  vim.ui.input({ prompt = 'Local branch to delete: ' }, confirm)
end

function M.setup()
  assert(vim.fn.executable('tmux') == 1, 'workspace proof of concept requires tmux')
  setup_highlights()
  setup_snacks()
  ensure_socket_dir()
  local state = vim.fn.stdpath('state')
  vim.fn.mkdir(state, 'p', 448)
  registry = registry_store.new(vim.env.NVIM_WORKSPACE_REGISTRY_DIR or
    vim.fs.joinpath(state, 'workspace-poc-' .. vim.fn.sha256(socket_name):sub(1, 12)))
  agents.setup {
    socket_dir = socket_dir,
    tmux_socket_name = socket_name,
    tmux = tmux,
    on_change = refresh,
    eval_child = eval_child,
    start_guard = function(item, action)
      return lifecycle.with_registry(registry, function()
        assert(lifecycle.session(tmux, item), 'Open the workspace before starting an agent')
        return action()
      end)
    end,
  }
  vim.o.number = false
  vim.o.laststatus = 0
  vim.o.mouse = 'a'
  sidebar_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(sidebar_buf, 'workspace-poc://sidebar')
  vim.bo[sidebar_buf].buftype = 'nofile'
  vim.bo[sidebar_buf].bufhidden = 'hide'
  vim.api.nvim_win_set_buf(0, sidebar_buf)
  sidebar_win = vim.api.nvim_get_current_win()
  vim.cmd('rightbelow vsplit')
  viewport_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(viewport_win, vim.api.nvim_create_buf(false, true))
  vim.api.nvim_win_set_width(sidebar_win, 28)
  vim.wo[sidebar_win].winfixwidth = true
  vim.wo[sidebar_win].number = false
  vim.wo[sidebar_win].signcolumn = 'no'
  vim.wo[sidebar_win].wrap = false
  vim.wo[sidebar_win].cursorline = true
  vim.wo[sidebar_win].fillchars = 'eob: '
  vim.api.nvim_set_current_win(sidebar_win)
  vim.keymap.set('n', '<CR>', function() activate_row(vim.api.nvim_win_get_cursor(0)[1]) end,
    { buffer = sidebar_buf, desc = 'Open project or attach workspace' })
  vim.keymap.set('c', '<CR>', function()
    if vim.fn.getcmdtype() ~= ':' then return '<CR>' end
    local command_line = vim.fn.getcmdline()
    if command_line:sub(1, 1) ~= ':' then return '<CR>' end
    local command = command_line:sub(2)
    vim.schedule(function()
      if vim.trim(command) == '' then
        vim.notify('Type a child command after ::', vim.log.levels.WARN)
      else
        send_child_command(command)
      end
    end)
    return '<C-c>'
  end, { expr = true, desc = 'Send ::command to active child' })
  vim.keymap.set({ 'n', 't' }, '<LeftMouse>', function()
    local mouse = vim.fn.getmousepos()
    if mouse.winid == sidebar_win then
      vim.schedule(function()
        if not vim.api.nvim_win_is_valid(sidebar_win) then return end
        vim.cmd.stopinsert()
        vim.api.nvim_set_current_win(sidebar_win)
        if mouse.line > 0 and mouse.line <= vim.api.nvim_buf_line_count(sidebar_buf) then
          vim.api.nvim_win_set_cursor(sidebar_win, { mouse.line, 0 })
          activate_row(mouse.line)
        end
      end)
      return ''
    end
    if mouse.winid == viewport_win and viewport_buf then vim.schedule(focus_viewport) end
    return '<LeftMouse>'
  end, { expr = true, desc = 'Click project or workspace' })
  vim.keymap.set({ 'n', 't' }, '<C-g><C-b>', M.toggle_sidebar, { desc = 'Fold workspace sidebar' })
  vim.keymap.set('n', 'a', function()
    vim.ui.input({ prompt = 'Workspace directory: ', default = vim.fn.getcwd() }, function(path)
      if path and path ~= '' then
        local ok, err = pcall(add, path)
        if not ok then vim.notify(err, vim.log.levels.ERROR) end
      end
    end)
  end, { buffer = sidebar_buf, desc = 'Add workspace' })
  vim.keymap.set('n', 'w', prompt_worktree, { buffer = sidebar_buf, desc = 'Create Git worktree' })
  vim.keymap.set('n', 'W', function() lifecycle_command(M.discover_worktrees) end,
    { buffer = sidebar_buf, desc = 'Discover and open Git worktrees' })
  vim.keymap.set('n', 'd', function() lifecycle_command(M.review_worktree) end,
    { buffer = sidebar_buf, desc = 'Review Git changes in child editor' })
  vim.keymap.set('n', 'X', function() lifecycle_command(M.archive_worktree) end,
    { buffer = sidebar_buf, desc = 'Archive a stopped Git worktree' })
  vim.keymap.set('n', 'D', function() lifecycle_command(M.delete_branch) end,
    { buffer = sidebar_buf, desc = 'Delete a merged local branch' })
  vim.keymap.set('n', 'b', M.toggle_sidebar, { buffer = sidebar_buf, desc = 'Fold workspace sidebar' })
  vim.keymap.set('n', 'r', request_refresh, { buffer = sidebar_buf, desc = 'Refresh workspaces' })
  vim.keymap.set('n', 'A', function() open_agent() end, { buffer = sidebar_buf, desc = 'Start or attach agent' })
  vim.keymap.set('n', 's', function() lifecycle_command(M.stop_workspace) end,
    { buffer = sidebar_buf, desc = 'Stop workspace editor' })
  vim.keymap.set('n', 'u', function() lifecycle_command(M.unregister_workspace) end,
    { buffer = sidebar_buf, desc = 'Unregister stopped workspace' })
  vim.keymap.set('n', 'e', function()
    local item = selected_workspace()
    if not item then return end
    local ok, err = pcall(switch, item, 'editor')
    if not ok then vim.notify(err, vim.log.levels.ERROR) end
  end, { buffer = sidebar_buf, desc = 'Focus child editor' })
  vim.api.nvim_create_user_command('WorkspacePocAdd', function(opts) add(opts.args) end,
    { nargs = 1, complete = 'dir' })
  vim.api.nvim_create_user_command('WorkspacePocRefresh', request_refresh, {})
  vim.api.nvim_create_user_command('WorkspacePocStatus', status, {})
  for name, action in pairs({
    DiscoverWorktrees = M.discover_worktrees,
    ReviewWorktree = M.review_worktree,
    ArchiveWorktree = M.archive_worktree,
  }) do
    vim.api.nvim_create_user_command('WorkspacePoc' .. name, function(opts)
      lifecycle_command(action, opts.args ~= '' and opts.args or nil)
    end, { nargs = '?', complete = 'dir' })
  end
  vim.api.nvim_create_user_command('WorkspacePocDeleteBranch', function(opts)
    lifecycle_command(M.delete_branch, opts.args ~= '' and opts.args or nil)
  end, { nargs = '?' })
  vim.api.nvim_create_user_command('WorkspacePocStop', function(opts)
    lifecycle_command(M.stop_workspace, opts.args ~= '' and opts.args or nil)
  end, { nargs = '?', complete = 'dir' })
  vim.api.nvim_create_user_command('WorkspacePocUnregister', function(opts)
    lifecycle_command(M.unregister_workspace, opts.args ~= '' and opts.args or nil)
  end, { nargs = '?', complete = 'dir' })
  vim.api.nvim_create_user_command('WorkspacePocAgent', function(opts) open_agent(opts.args ~= '' and opts.args or nil) end,
    { nargs = '?', complete = function() return agents.available() end })
  vim.api.nvim_create_autocmd('VimResized', { callback = function() refresh() end })
  vim.api.nvim_create_autocmd('VimLeavePre', { callback = function()
    runtime.close()
    probe.close()
    if marquee_timer then marquee_timer:stop(); marquee_timer:close(); marquee_timer = nil end
    agents.close()
    detach_viewport()
  end })
  runtime = health.start {
    socket_name = socket_name,
    socket_dir = socket_dir,
    read_registry = registry.read,
    on_change = refresh,
    probe_editor = function(item, callback) editor.health(socket_name, item, callback) end,
  }
  refresh()
  marquee_timer = uv.new_timer()
  marquee_timer:start(400, 400, function() vim.schedule(animate_sidebar) end)
end

return M
