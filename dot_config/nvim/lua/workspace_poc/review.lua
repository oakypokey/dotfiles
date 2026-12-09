-- Loaded by RPC in the child that owns the selected worktree.
local folder = vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2))
local probe = assert(loadfile(vim.fs.joinpath(folder, 'probe.lua')))()
local git = assert(loadfile(vim.fs.joinpath(folder, 'git.lua')))(probe)

return function(path)
  git.review(path, function(report, err)
    if not report then return vim.notify(err, vim.log.levels.ERROR) end
    local status = report.status
    local lines = {
      'Git review for ' .. vim.fn.strtrans(path),
      string.format('%d staged, %d unstaged, %d untracked, %d conflicted',
        status.staged, status.unstaged, status.untracked, status.conflicted),
      'Enter opens a listed file · q closes review',
    }
    local files = {}
    for _, file in ipairs(status.files) do
      local name = vim.fn.strtrans(file.path)
      if file.original_path then name = vim.fn.strtrans(file.original_path) .. ' → ' .. name end
      lines[#lines + 1] = file.status .. ' ' .. name
      files[#lines] = file.path
    end
    for _, section in ipairs({
      { 'Staged changes', report.staged_diff },
      { 'Unstaged changes', report.unstaged_diff },
    }) do
      if section[2] and section[2] ~= '' then
        lines[#lines + 1] = ''
        lines[#lines + 1] = section[1]
        vim.list_extend(lines, vim.split(section[2], '\n', { plain = true }))
      end
    end
    local buffer = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
    vim.bo[buffer].bufhidden = 'wipe'
    vim.bo[buffer].modifiable = false
    vim.bo[buffer].filetype = 'diff'
    vim.keymap.set('n', 'q', function() vim.cmd.close() end, { buffer = buffer, desc = 'Close Git review' })
    vim.keymap.set('n', '<CR>', function()
      local selected = files[vim.api.nvim_win_get_cursor(0)[1]]
      if not selected then return end
      local filename = vim.fs.joinpath(report.root, selected)
      local stat = vim.uv.fs_stat(filename)
      if not stat or stat.type ~= 'file' then
        return vim.notify('File is unavailable: ' .. vim.fn.strtrans(selected), vim.log.levels.WARN)
      end
      local file = vim.fn.bufadd(filename)
      vim.cmd('botright split')
      vim.api.nvim_win_set_buf(0, file)
    end, { buffer = buffer, desc = 'Open file from Git review' })
    vim.cmd('botright split')
    vim.api.nvim_win_set_buf(0, buffer)
  end)
end
