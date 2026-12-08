local ok, err = xpcall(function() dofile(assert(vim.env.WORKSPACE_POC_TEST_FILE)) end, debug.traceback)
if not ok then
  io.stderr:write(err .. '\n')
  vim.cmd.cquit(1)
end
vim.cmd.qa { bang = true }
