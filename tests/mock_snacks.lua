local M = { picker = {} }

function M.setup(opts)
  assert(opts.input and opts.picker, 'parent did not enable Snacks input and picker')
end

function M.input(opts, callback)
  _G.workspace_poc_test_input = { opts = opts, callback = callback }
end

function M.picker.select(choices, opts, callback)
  _G.workspace_poc_test_picker = { choices = choices, opts = opts, callback = callback }
end

return M
