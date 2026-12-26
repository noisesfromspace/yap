-- Attached-UI fold contract. Run: nvim --headless -u NONE -i NONE -n -l tests/yap_fold_ui.lua
-- The embedded editor uses scratch buffers only: no providers, sessions or user config.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local grid, frames = {}, {}

local function blank_row(width)
  local row = {}
  for col = 1, width do
    row[col] = " "
  end
  return row
end

local function redraw(events)
  for _, event in ipairs(events) do
    local name = event[1]
    for i = 2, #event do
      local a = event[i]
      if name == "flush" then
        -- grid_line is a partial update; only flush completes a frame.
        local frame = {}
        for row, cells in ipairs(grid) do
          frame[row] = table.concat(cells)
        end
        frames[#frames + 1] = frame
      elseif a[1] == 1 then
        if name == "grid_resize" then
          grid = {}
          for row = 1, a[3] do
            grid[row] = blank_row(a[2])
          end
        elseif name == "grid_clear" then
          for row, cells in ipairs(grid) do
            grid[row] = blank_row(#cells)
          end
        elseif name == "grid_line" then
          local row, col = grid[a[2] + 1], a[3] + 1
          for _, cell in ipairs(a[4]) do
            for _ = 1, cell[3] or 1 do
              row[col] = cell[1]
              col = col + 1
            end
          end
        elseif name == "grid_scroll" then
          local _, top, bottom, left, right, rows, cols = unpack(a)
          assert(cols == 0, "unexpected horizontal scrolling")
          local before = vim.deepcopy(grid)
          for row = top + 1, bottom do
            local src = row + rows
            for col = left + 1, right do
              grid[row][col] = src > top and src <= bottom and before[src][col] or " "
            end
          end
        end
      end
    end
  end
end

-- Use raw pipes so the frontend can consume redraw notifications addressed
-- to the UI client. Neovim's streaming decoder handles split and batched reads.
local decode = vim.mpack.Unpacker()
local serial, response, read_error, eof = 0, nil, nil, false
local function receive(data)
  local pos = 1
  while pos <= #data do
    local msg
    msg, pos = decode(data, pos)
    if msg then
      if msg[1] == 2 and msg[2] == "redraw" then
        redraw(msg[3])
      elseif msg[1] == 1 and msg[2] == serial then
        response = msg
      end
    end
  end
end

local child = vim.system({ vim.v.progpath, "--embed", "-u", "NONE", "-i", "NONE", "-n" }, {
  cwd = root,
  stdin = true,
  stdout = function(err, data)
    if err then
      read_error = err
    elseif not data then
      eof = true
    elseif not read_error then
      local ok, failure = xpcall(receive, debug.traceback, data)
      if not ok then
        read_error = failure
      end
    end
  end,
})

local function rpc(method, args)
  serial = serial + 1
  response = nil
  child:write(vim.mpack.encode({ 0, serial, method, args }))
  local ready = vim.wait(10000, function()
    return response ~= nil or read_error ~= nil or eof
  end, 1)
  assert(ready, "RPC timeout: " .. method)
  assert(not read_error, read_error)
  assert(response, "Neovim exited before RPC response: " .. method)
  assert(response[3] == vim.NIL, vim.inspect(response[3]))
  return response[4]
end

local function lua(source, args)
  return rpc("nvim_exec_lua", { source, args or {} })
end

local function check(source, hidden, visible, args)
  frames = {}
  lua(source .. "\nvim.cmd('redraw!')", args)
  -- Drain pending redraw notifications with another ordered RPC.
  lua("return true")
  assert(#frames > 0, "test did not observe a rendered frame")
  for _, frame in ipairs(frames) do
    local text = table.concat(frame, "\n")
    for _, needle in ipairs(hidden or {}) do
      assert(not text:find(needle, 1, true), ("Unfolded frame exposed %q:\n%s"):format(needle, text))
    end
  end
  local final = table.concat(frames[#frames], "\n")
  for _, needle in ipairs(visible or {}) do
    assert(final:find(needle, 1, true), ("Final frame lacks %q:\n%s"):format(needle, final))
  end
  return frames[#frames]
end

local function tool_header_row(frame)
  for row, line in ipairs(frame) do
    if line:find("tool: bash", 1, true) then
      return row
    end
  end
  error("No tool header found")
end

local function click(row)
  rpc("nvim_input_mouse", { "left", "press", "", 0, row - 1, 15 })
  rpc("nvim_input_mouse", { "left", "release", "", 0, row - 1, 15 })
end

local function run()
  rpc("nvim_ui_attach", { 100, 35, { ext_linegrid = true } })
  lua([[
vim.opt.rtp:prepend(vim.fn.getcwd())
vim.o.swapfile = false
vim.o.showmode = false
vim.o.laststatus = 0
vim.o.showtabline = 0
vim.o.cmdheight = 1
vim.o.scrolloff = 0
fold = require("harness.ui.fold")
badge = require("harness.ui.badge")
document = require("harness.model.document")
keys = setmetatable({ toggle_fold = "<Tab>" }, { __index = function() return "" end })
function fresh(view)
  buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.api.nvim_set_current_buf(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# @assistant", "", "" })
  fold.setup_buffer(buf, keys)
  fold.set_view_level(view or 2)
  vim.api.nvim_win_set_cursor(0, {1, 0})
end
function append(text) document.append_text(buf, text) end
function tab(line)
  vim.api.nvim_win_set_cursor(0, {line, 0})
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Tab>", true, false, true), "mtx", false)
end
fresh()
]])
  check([[append('<!-- yap:tool {"id":"a","name":"bash"} -->')]], { "<!-- yap:tool" }, { "tool: bash" })
  check([[append("\nCLOSED_A")]], { "CLOSED_A", "<!-- yap:tool" }, { "tool: bash" })
  check([[append("\nCLOSED_A_MORE")]], { "CLOSED_A", "CLOSED_A_MORE" })
  check("tab(3)", nil, { "CLOSED_A", "CLOSED_A_MORE" })
  check([[append("\nOPEN_A_GROWTH\n<!-- /yap:tool -->\n")]], nil, { "OPEN_A_GROWTH" })
  check([[append('<!-- yap:tool {"id":"b","name":"bash"} -->\nCLOSED_B\n<!-- /yap:tool -->\n')]],
    { "CLOSED_B" }, { "OPEN_A_GROWTH" })
  check([[
local other = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(other)
append('<!-- yap:tool {"id":"c","name":"bash"} -->\nHIDDEN_C\n<!-- /yap:tool -->\n')
vim.api.nvim_set_current_buf(buf)
]], { "CLOSED_B", "HIDDEN_C" }, { "OPEN_A_GROWTH" })

  -- Following a closed slot stays on the real tail at column zero, without
  -- moving the header from its existing screen row when the result arrives.
  local follow_frame = check([[
fresh()
append(('intro\n'):rep(12))
slots = require('harness.client.toolslots')
turn = { buf = buf }
slots.create(turn, { slot = 'follow', text = '<!-- yap:tool {"name":"bash"} -->\n<!-- /yap:tool -->\n\n' })
vim.api.nvim_win_set_cursor(0, {vim.api.nvim_buf_line_count(buf), 0})
followers, expected = document.following_windows(buf), {}
document.follow_windows(buf, followers, expected)
]], nil, { "tool: bash" })
  local follow_row = tool_header_row(follow_frame)
  assert(follow_row > 2, "following fold should start below the top row")
  follow_frame = check([[
document.sync_followers(buf, followers, expected)
slots.result(turn, 'follow', ('FOLLOW_HIDDEN\n'):rep(80))
document.follow_windows(buf, followers, expected)
]], { "FOLLOW_HIDDEN" }, { "tool: bash" })
  assert(tool_header_row(follow_frame) == follow_row, "following result moved the tool header")
  assert(lua([[return vim.deep_equal(vim.api.nvim_win_get_cursor(0),
    {vim.api.nvim_buf_line_count(buf), 0})]]), "result follower did not stay at column zero")

  -- Receiving a large result must not scroll a closed tool to the top. Each
  -- window keeps its viewport, including one parked below the insertion.
  local result_frame = check([[
fresh()
append(('intro\n'):rep(12))
slots = require('harness.client.toolslots')
turn = { buf = buf }
slots.create(turn, { slot = 'result', text = '<!-- yap:tool {"name":"bash"} -->\n<!-- /yap:tool -->\n\n' })
append(('after tool\n'):rep(45))
local region = require('harness.model.structure').parse(buf).regions[1]
result_start = region.start
vim.api.nvim_win_set_cursor(0, {result_start + 2, 0})
vim.cmd('normal! gg')
vim.api.nvim_win_set_cursor(0, {result_start + 2, 0})
result_win = vim.api.nvim_get_current_win()
result_view = vim.fn.winsaveview()
vim.cmd('vsplit')
parked_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_cursor(0, {vim.api.nvim_buf_line_count(buf), 0})
vim.cmd('normal! zt')
parked_view = vim.fn.winsaveview()
vim.api.nvim_set_current_win(result_win)
]], nil, { "tool: bash" })
  local result_row = tool_header_row(result_frame)
  assert(result_row > 2, "result fold should start below the top row")
  result_frame = check([[
slots.result(turn, 'result', ('HIDDEN_RESULT\n'):rep(80))
assert(vim.fn.foldclosed(result_start) == result_start)
assert(vim.fn.winsaveview().topline == result_view.topline, 'result scrolled the reader')
vim.api.nvim_win_call(parked_win, function()
  assert(vim.fn.winsaveview().topline == parked_view.topline + 80,
    'viewport below insertion did not track its original text')
end)
]], { "HIDDEN_RESULT" }, { "tool: bash" })
  assert(tool_header_row(result_frame) == result_row, "result moved the tool header")
  lua("vim.api.nvim_win_close(parked_win, true)")

  -- A no-op fold refresh must not move a follower hidden in a thinking fold
  -- to its header: that would look like user movement to the next tail sync.
  check([[
fresh()
vim.api.nvim_win_set_cursor(0, {vim.api.nvim_buf_line_count(buf), 0})
vim.cmd('normal! $')
followers, expected = document.following_windows(buf), {}
append('<!-- yap:thinking\nTHINKING_BODY')
document.follow_windows(buf, followers, expected)
]], { "THINKING_BODY" })
  check([[
fold.reconcile(buf)
document.sync_followers(buf, followers, expected)
assert(#followers == 1, 'fold refresh detached the tail follower')
append('\n-->\nANSWER_TEXT')
document.follow_windows(buf, followers, expected)
]], { "THINKING_BODY" }, { "ANSWER_TEXT" })
  assert(lua([[return vim.deep_equal(vim.api.nvim_win_get_cursor(0),
    {vim.api.nvim_buf_line_count(buf), 0})]]), "tail cursor did not stay at column zero")

  -- A click on a tall closed fold brings its header to the first usable row,
  -- so the expansion reads downwards from the top of the tool call instead of
  -- opening past the reader.
  local frame = check([[
fresh()
vim.o.mouse = 'a'
append(('intro\n'):rep(12) .. '<!-- yap:tool {"name":"bash"} -->\nFIRST_RESULT\n'
  .. ('more output\n'):rep(80) .. '<!-- /yap:tool -->\nAFTER_TOOL')
local tail = vim.api.nvim_buf_line_count(buf)
tool_start = vim.fn.foldclosed(tail - 1)
vim.api.nvim_win_set_cursor(0, {tail, 0})
]], { "FIRST_RESULT" }, { "tool: bash", "AFTER_TOOL" })
  local row = tool_header_row(frame)
  assert(row > 2, "the tall fold should not already sit on the top row")
  click(row)
  frame = check("", { "AFTER_TOOL" }, { "FIRST_RESULT" })
  assert(frame[1]:find("<!-- yap:tool", 1, true), "the tall fold did not move to the top row")
  assert(frame[2]:find("FIRST_RESULT", 1, true), "the header is not followed by its output")
  assert(lua("return vim.api.nvim_win_get_cursor(0)[1] == tool_start"), "cursor not on the fold header")

  -- A short fold low in the window already fits below its header: opening it
  -- must not move the window at all.
  frame = check([[
fresh()
append(('intro\n'):rep(26) .. '<!-- yap:tool {"name":"bash"} -->\nSHORT_RESULT\n<!-- /yap:tool -->\n'
  .. ('tail\n'):rep(2))
short_start = vim.fn.foldclosed(vim.fn.search('<!-- yap:tool', 'nw'))
vim.api.nvim_win_set_cursor(0, {short_start, 0})
saved_view = vim.fn.winsaveview()
]], { "SHORT_RESULT" }, { "tool: bash" })
  row = tool_header_row(frame)
  click(row)
  frame = check("", nil, { "SHORT_RESULT" })
  assert(frame[row]:find("<!-- yap:tool", 1, true), "a fitting fold should not scroll")
  assert(frame[row + 1]:find("SHORT_RESULT", 1, true), "the output is not below its header")
  assert(lua("return vim.fn.winsaveview().topline == saved_view.topline"), "a fitting fold scrolled the window")

  -- ]t lands on the first usable row, then opens the region underneath it.
  frame = check([[
fresh()
append(('intro\n'):rep(10) .. '<!-- yap:tool {"name":"bash"} -->\n'
  .. ('output\n'):rep(40) .. '<!-- /yap:tool -->\n')
local tool = require('harness.ui.fold')
tool.set_view_level(2)
vim.api.nvim_win_set_cursor(0, {1, 0})
assert(tool.next_tool() ~= 0)
tool.open(vim.api.nvim_win_get_cursor(0)[1], 'header')
]], nil, { "output" })
  assert(frame[1]:find("<!-- yap:tool", 1, true), "]t did not anchor the region at the top row")

  -- A view change must not leave the cursor inside a fold it just closed.
  check([[
fresh()
append(('BODYTEXT\n'):rep(40))
vim.api.nvim_win_set_cursor(0, {30, 0})
fold.set_view_level(1)
]])
  assert(lua([[return vim.fn.line(".") == 1]]), "the cursor stayed inside the closed message fold")
  assert(lua("return vim.fn.foldclosed(1) == 1"), "the message fold did not close")
  check("", nil, { "@assistant" })

  -- A programmatic reveal keeps the reader's place (skill merge into the
  -- folded system block) instead of moving the cursor to the header.
  check([[
fresh()
append('<!-- yap:tool {"name":"bash"} -->\nREADER_STAYS\n<!-- /yap:tool -->\nAFTER')
vim.api.nvim_win_set_cursor(0, {vim.api.nvim_buf_line_count(0), 0})
fold.open(3)
]], nil, { "READER_STAYS" })
  assert(lua([[return vim.fn.line(".") == vim.api.nvim_buf_line_count(0)]]), "a programmatic open moved the cursor")

  -- View 1 is also closed from its first frame and supports native opening.
  check([[fresh(1); append("summary\nVIEW_ONE_HIDDEN")]], { "VIEW_ONE_HIDDEN" })
  check([[vim.api.nvim_win_set_cursor(0,{1,0}); vim.cmd("normal zo")]], nil, { "VIEW_ONE_HIDDEN" })
  check([[append("\nVIEW_ONE_GROWTH")]], nil, { "VIEW_ONE_HIDDEN", "VIEW_ONE_GROWTH" })

  -- The same prefix splitting used by the real stdout flush prevents an
  -- incomplete marker from painting as ordinary prose on earlier frames.
  lua([[fresh(); pending = ""]])
  for _, part in ipairs({ "<", "!-- ya", "p:thinking", "\n", "PREFIX_HIDDEN", "\n-->\n" }) do
    check([[
local ready
ready, pending = document.split_stream_tail(buf, pending .. ...)
append(ready)
]], { "<!", "PREFIX_HIDDEN" }, nil, { part })
  end

  -- Guard decisions stream inside the tool region and update its closed
  -- label's sign-column badge.
  check([[
fresh()
append('<!-- yap:tool {"id":"a","name":"bash"} -->\nGUARDED_RESULT\n')
]], { "GUARDED_RESULT", "" }, { "tool: bash" })
  check([[
append('<!-- yap:event {"type":"guard_decision","outcome":"auto-approved",')
]], { "GUARDED_RESULT", "" })
  check([[
append('"ts":"2025-09-29T19:22:33.125Z"} -->\n<!-- /yap:tool -->\n\n')
]], { "GUARDED_RESULT", "<!-- yap:event" }, { "", "tool: bash", "2025-09-29 19:22:33 UTC" })
  check([[
append([=[<!-- yap:tool {"id":"b","name":"read"} -->
```
<!-- yap:event {"type":"guard_decision","outcome":"approved"} -->
```
<!-- yap:event {"type":"guard_decision","outcome":"denied"} -->
<!-- yap:event {"type":"guard_decision","outcome":"timeout"} -->
<!-- yap:event {"type":"guard_decision","outcome":"denied"} -->
<!-- /yap:tool -->

]=])
local tools = require('harness.model.structure').parse(buf).regions
local bash = badge.sign(buf, tools[1].start, tools[1].finish)
assert(bash.text == require('harness').config.icons.auto_accept and bash.hl == 'YapBadgeComment')
local read = badge.sign(buf, tools[2].start, tools[2].finish)
assert(read.text == '󰗎' and read.hl == 'YapBadgeError')
]], { "<!-- yap:event" }, { "", "󰗎", "tool: bash", "tool: read" })
  -- View 1 folds the assistant message, so its tool badges hide with it;
  -- the message heading itself carries no badge.
  check("fold.set_view_level(1)", { "GUARDED_RESULT", "2025-09-29", "", "", "󰗎" }, { "▸ @assistant" })
  check("fold.set_view_level(3)", nil, { "GUARDED_RESULT", "", "󰗎" })
end

local ok, failure = xpcall(run, debug.traceback)
if ok then
  -- A notification lets the child quit without waiting for a reply.
  child:write(vim.mpack.encode({ 2, "nvim_command", { "qa!" } }))
else
  child:write(nil)
end
local result = child:wait(5000)
if not ok then
  error(failure .. ((result.stderr ~= "") and ("\nChild stderr:\n" .. result.stderr) or ""), 0)
end
assert(result.code == 0, ("Embedded Neovim exited with status %d:\n%s"):format(result.code, result.stderr))
print("OK fold_ui: streaming folds, mouse opening, hidden return, and guard badges verified")
