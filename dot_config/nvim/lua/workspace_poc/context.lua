-- Read the live file and selection without entering or leaving Visual mode.
local M = {}
local recent

local function file_in(window)
  local buffer = vim.api.nvim_win_get_buf(window)
  local file = vim.api.nvim_buf_get_name(buffer)
  if vim.bo[buffer].buftype == '' and file ~= '' then
    return buffer, file
  end
end

function M.track()
  if recent then return end
  recent = {}
  local function remember()
    local window = vim.api.nvim_get_current_win()
    if file_in(window) then recent[window] = vim.uv.hrtime() end
  end
  vim.api.nvim_create_autocmd({ 'BufEnter', 'WinEnter' }, { callback = remember })
  vim.api.nvim_create_autocmd('WinClosed', {
    callback = function(event) recent[tonumber(event.match)] = nil end,
  })
  remember()
end

local function last_file_window()
  local alternate = vim.fn.win_getid(vim.fn.winnr('#'))
  local best, latest
  for _, window in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if file_in(window) and vim.api.nvim_win_get_config(window).relative == '' then
      local time = (recent and recent[window]) or (window == alternate and 1 or 0)
      if not latest or time > latest then best, latest = window, time end
    end
  end
  return best
end

function M.current(include_text)
  local active = vim.api.nvim_get_current_win()
  local window = active
  local buffer, file = file_in(window)
  if not buffer and vim.bo[vim.api.nvim_get_current_buf()].buftype == 'terminal' then
    window = last_file_window()
    if window then buffer, file = file_in(window) end
  end
  if not buffer then return { file = vim.NIL } end
  local cursor = vim.api.nvim_win_get_cursor(window)
  local context = { file = file, line = cursor[1], column = cursor[2] + 1, modified = vim.bo[buffer].modified }
  local mode = vim.api.nvim_get_mode().mode
  context.selection_active = window == active and (mode == 'v' or mode == 'V' or mode == '\22')
  if not context.selection_active then return context end

  local anchor = vim.fn.getpos('v')
  local endpoint = vim.fn.getpos('.')
  local selection = {
    mode = mode == 'v' and 'character' or mode == 'V' and 'line' or 'block',
    anchor = { line = anchor[2], column = anchor[3] },
    cursor = { line = endpoint[2], column = endpoint[3] },
  }
  context.selection = selection
  if not include_text then return context end
  if math.abs(anchor[2] - endpoint[2]) <= 2000 then
    local lines = vim.fn.getregion(anchor, endpoint, { type = mode, exclusive = vim.o.selection == 'exclusive' })
    local text = table.concat(lines, '\n')
    if #text <= 65536 then
      selection.text = text
      return context
    end
  end
  selection.text_omitted = true
  return context
end

return M
