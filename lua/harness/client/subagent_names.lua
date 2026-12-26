local M = {}

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h:h:h")

function M.new_path(dir, parent_name)
  local words = {}
  for _, line in ipairs(vim.fn.readfile(root .. "/data/subagent-names.txt")) do
    local word = vim.trim(line)
    if word:match("^[a-z]+$") then
      words[#words + 1] = word
    end
  end
  assert(#words > 0, "yap: subagent word list is empty")
  local names = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    names[#names + 1] = vim.api.nvim_buf_get_name(buf):lower()
  end
  require("harness.path").ensure_session_dir(dir)
  local a, b, c, d = assert(vim.uv.random(4)):byte(1, 4)
  local start = ((a * 256 + b) * 256 * 256 + c * 256 + d) % #words + 1
  local round = 1
  while true do
    for i = 0, #words - 1 do
      local word = words[(start + i - 1) % #words + 1] .. (round == 1 and "" or tostring(round))
      local used = false
      for _, name in ipairs(names) do
        if name:find(word, 1, true) then
          used = true
          break
        end
      end
      if not used then
        local path = dir .. "/" .. parent_name .. "-" .. word
        local ok, err = vim.uv.fs_mkdir(path, 448)
        if ok then
          return path .. "/session.md"
        end
        if not err or not err:match("^EEXIST") then
          error("yap: cannot create subagent directory " .. path .. ": " .. tostring(err))
        end
      end
    end
    round = round + 1
  end
end

return M
