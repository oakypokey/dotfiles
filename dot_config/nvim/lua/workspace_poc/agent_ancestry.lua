local M = {}

function M.reaches_root(state, id)
  if type(state.session_id) ~= 'string' or type(id) ~= 'string' then return false end
  if id == state.session_id then return false end
  local seen = { [id] = true }
  local child = (state.subagents or {})[id]
  local parent = type(child) == 'table' and child.parent_id
  if type(parent) ~= 'string' then return false end
  while parent ~= state.session_id do
    if seen[parent] then return false end
    seen[parent] = true
    local ancestor = (state.subagents or {})[parent]
    if type(ancestor) ~= 'table' or type(ancestor.parent_id) ~= 'string' then return false end
    parent = ancestor.parent_id
  end
  return true
end

return M
