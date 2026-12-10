local view = require('workspace_poc.agent_view')
local titles = require('workspace_poc.agent_titles')
local root = vim.fn.tempname()
assert(vim.fn.mkdir(root, 'p') == 1)
local function write(path, records, mode)
  local encoded = vim.tbl_map(vim.json.encode, records)
  assert(vim.fn.writefile(encoded, path, mode or '') == 0)
end
local function line(text)
  local buf = vim.api.nvim_get_current_buf()
  return vim.iter(vim.api.nvim_buf_get_lines(buf, 0, -1, false)):any(function(value)
    return value:find(text, 1, true) ~= nil
  end)
end

local function test()
  vim.env.CODEX_HOME = root
  vim.env.CLAUDE_CONFIG_DIR = root .. '/claude'
  local index = root .. '/session_index.jsonl'
  assert(titles.get('codex', { session_id = 'one' }) == nil)
  write(index, { { id = 'one', thread_name = 'First name' }, { id = 'other', thread_name = 'Other agent' } })
  assert(titles.changed() and titles.get('codex', { session_id = 'one' }) == 'First name')
  write(index, { { id = 'one', thread_name = 'Second name' } }, 'a')
  assert(titles.changed() and titles.get('codex', { session_id = 'one' }) == 'Second name')
  assert(not titles.changed())

  local project = vim.env.CLAUDE_CONFIG_DIR .. '/projects/project'
  local subagents = project .. '/one/subagents'
  assert(vim.fn.mkdir(subagents, 'p') == 1)
  local main = project .. '/one.jsonl'
  local state = { provider = 'claude', transcript_path = main, session_id = 'one', subagents = {
    child = { type = 'Explore', status = 'working', transcript_path = main },
  } }
  assert(titles.get('claude', state) == nil)
  write(main, {
    { type = 'ai-title', sessionId = 'one', aiTitle = 'Generated name' },
    { type = 'user', message = { role = 'user', content = 'Root-only text' } },
  })
  assert(titles.changed() and titles.get('claude', state) == 'Generated name')
  write(main, { { type = 'custom-title', sessionId = 'one', customTitle = 'Chosen name' } }, 'a')
  assert(titles.changed() and titles.get('claude', state) == 'Chosen name')

  local codex_sessions = vim.env.CODEX_HOME .. '/sessions'
  assert(vim.fn.mkdir(codex_sessions, 'p') == 1)
  local codex_path = codex_sessions .. '/rollout-2026-01-01-' .. string.rep('a', 32) .. '-child.jsonl'
  local codex_state = { provider = 'codex', subagents = {
    child = { type = 'Explore', status = 'working', transcript_path = codex_path },
  } }
  write(codex_path, {
    { type = 'session_meta', payload = { id = 'foreign' } },
    { type = 'response_item', payload = { type = 'message', role = 'assistant', content = { { type = 'output_text', text = 'Foreign text' } } } },
  })
  view.open({ path = root }, codex_state, 'child')
  assert(line('Transcript is unavailable.') and not line('Foreign text'), 'foreign Codex metadata exposed transcript text')
  vim.api.nvim_win_close(0, true)

  write(codex_path, {
    { type = 'session_meta', payload = { id = 'child' } },
    { type = 'response_item', payload = { type = 'message', role = 'assistant', content = { { type = 'output_text', text = 'Matched child text' } } } },
  })
  view.open({ path = root }, codex_state, 'child')
  assert(line('Matched child text'), 'matching Codex metadata did not display child text')
  vim.api.nvim_win_close(0, true)

  write(codex_path, {})
  view.open({ path = root }, codex_state, 'child')
  assert(line('Transcript is unavailable.'), 'empty Codex transcript was treated as available')
  vim.api.nvim_win_close(0, true)

  write(codex_path, {
    { type = 'response_item', payload = { type = 'message', role = 'assistant', content = { { type = 'output_text', text = 'Headerless text' } } } },
  })
  view.open({ path = root }, codex_state, 'child')
  assert(line('Transcript is unavailable.') and not line('Headerless text'), 'headerless Codex transcript exposed text')
  vim.api.nvim_win_close(0, true)

  write(subagents .. '/agent-child.jsonl', {
    { type = 'assistant', message = { role = 'assistant', content = { { type = 'text', text = 'Child-only text\nSecond line' } } } },
  })
  view.open({ path = root }, state, 'child')
  assert(line('Child-only text') and line('Second line') and not line('Root-only text'))
  local pane = vim.api.nvim_get_current_buf()
  assert(vim.bo[pane].readonly and not vim.bo[pane].modifiable and not vim.bo[pane].swapfile)
  vim.api.nvim_win_close(0, true)

  local older = project .. '/older.jsonl'
  write(older, {
    { type = 'custom-title', sessionId = 'older', customTitle = 'Older custom name' },
    { type = 'user', message = { content = string.rep('x', 1100000) } },
    { type = 'ai-title', sessionId = 'older', aiTitle = 'Recent generated name' },
  })
  local restarted = { session_id = 'older', transcript_path = older }
  assert(vim.wait(2000, function() return titles.get('claude', restarted) == 'Older custom name' end, 20),
    'cold start lost a custom title older than the recent transcript tail')
  write(older, {
    { type = 'custom-title', sessionId = 'older', customTitle = 'Renamed in a burst' },
    { type = 'user', message = { content = string.rep('y', 1100000) } },
  }, 'a')
  assert(vim.wait(2000, function() return titles.get('claude', restarted) == 'Renamed in a burst' end, 20),
    'title refresh skipped a rename before a large append')

  local executable = root .. '/opencode'
  vim.env.PATH = root .. ':' .. vim.env.PATH
  assert(vim.fn.writefile({
    '#!/bin/sh',
    'test "$1:$2:$3" = "--pure:export:ses_child" || exit 1',
    [[printf '%s\n' '{' '"info":{"id":"ses_child","parentID":"ses_root"},"messages":[' '{"info":{"role":"assistant"},"parts":[{"type":"text","text":"OpenCode child answer"}]}' ']}' ]],
  }, executable) == 0)
  assert(vim.uv.fs_chmod(executable, 448))
  local open_state = { provider = 'opencode', session_id = 'ses_root', subagents = {
    ses_child = { type = 'Explore', parent_id = 'ses_root' },
    ses_foreign = { type = 'Explore', parent_id = 'ses_foreign_root' },
  } }
  local previous_win = vim.api.nvim_get_current_win()
  local notify = vim.notify
  vim.notify = function() end
  view.open({ path = root }, open_state, 'ses_foreign')
  vim.notify = notify
  assert(vim.api.nvim_get_current_win() == previous_win, 'viewer opened a foreign child')
  view.open({ path = root }, open_state, 'ses_child')
  assert(vim.wait(2000, function() return line('OpenCode child answer') end, 20))
  vim.api.nvim_win_close(0, true)

  assert(vim.fn.writefile({
    '#!/bin/sh',
    [[printf '%s\n' '{' '"info":{"id":"ses_child","parentID":"ses_foreign_root"},"messages":[' '{"info":{"role":"assistant"},"parts":[{"type":"text","text":"Foreign answer"}]}' ']}' ]],
  }, executable) == 0)
  view.open({ path = root }, open_state, 'ses_child')
  assert(vim.wait(2000, function() return line('Transcript is unavailable.') end, 20))
  assert(not line('Foreign answer'))
  vim.api.nvim_win_close(0, true)

  assert(vim.fn.writefile({ '#!/bin/sh', 'head -c 9000000 /dev/zero' }, executable) == 0)
  view.open({ path = root }, open_state, 'ses_child')
  assert(vim.wait(2000, function() return line('Transcript is unavailable.') end, 20))
  vim.api.nvim_win_close(0, true)

  assert(vim.fn.writefile({ '#!/bin/sh', 'exec sleep 20' }, executable) == 0)
  view.open({ path = root }, open_state, 'ses_child')
  assert(vim.wait(6500, function() return line('Transcript is unavailable.') end, 20))
  vim.api.nvim_win_close(0, true)
end

local ok, err = xpcall(test, debug.traceback)
vim.fn.delete(root, 'rf')
assert(ok, err)
print('agent titles and read-only provider transcripts: ok')
