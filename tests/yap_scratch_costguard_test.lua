-- yap-test: mock_fast
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK, notify_done = false })
local config = require("harness.config")
local state = require("harness.state")
local scratchmod = require("harness.client.scratch")
local price = config.model_price
config.model_price = function(combo)
  if combo == "mock/m1" then
    return { input = 10 }
  end
  return price(combo)
end
config.price_guard = { enabled = true, max_usd = 1 }
local answer
vim.ui.select = function(_, _, cb)
  assert(not answer, "duplicate cost prompt")
  answer = cb
end

local function prepare(section)
  vim.cmd("only!")
  answer = nil
  local owner = yap.new()
  vim.api.nvim_buf_set_lines(owner, -1, -1, false, { "old conversation" })
  state.last_turn[owner] = { context_prompt = 240000 }
  yap.scratch_toggle(owner)
  local scratch = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(scratch, 0, -1, false, {
    "# @steer",
    section == "steer" and "authorized task" or "",
    "",
    "# @queue",
    section == "queue" and "authorized task" or "",
  })
  vim.api.nvim_win_set_cursor(0, { section == "queue" and 5 or 2, 0 })
  yap.scratch_send(scratch)
  assert(answer, "expensive scratch dispatch did not ask")
  assert(not yap.is_running(owner), "unapproved turn started")
  assert(not th.lines(owner):find("authorized task", 1, true), "parked task was not rolled back")
  assert(scratchmod.section_text(scratch, section) == "authorized task", "park consumed task")
  return owner, scratch, answer
end

for _, section in ipairs({ "queue", "steer" }) do
  local owner, scratch, approve = prepare(section)
  approve("Send anyway")
  th.wait_until(function()
    return th.lines(owner):find("# @assistant", 1, true)
  end, "approved operation did not resume")
  assert(scratchmod.section_text(scratch, section) == "", "approved task not consumed")
  local text = th.lines(owner)
  local _, copies = text:gsub("authorized task", "")
  assert(copies == 1, "approval sent old conversation or duplicated task: " .. text)
  assert(th.event(text, "session_prelude").cost, "approval lost cost marker")
  local saved = table.concat(vim.fn.readfile(require("harness.path").notes_path(owner)), "\n")
  assert(not saved:find("authorized task", 1, true), "consumption was not saved")
  approve("Send anyway") -- a misbehaving UI must not dispatch the operation twice
  th.wait_until(function()
    return not yap.is_running(owner)
  end, "approved turn did not finish")
  local _, headings = th.lines(owner):gsub("# @assistant", "")
  assert(headings == 1, "approval was reused")
end

-- A follow-up armed during a real turn must resume the queue, not its
-- completed conversation, when its later cost confirmation is answered.
vim.cmd("only!")
answer = nil
local queued_owner = yap.new()
vim.api.nvim_buf_set_lines(queued_owner, -1, -1, false, { "initial queued turn" })
config.price_guard.enabled = false
assert(yap.send(queued_owner))
yap.scratch_toggle(queued_owner)
local queued_scratch = vim.api.nvim_get_current_buf()
vim.api.nvim_buf_set_lines(queued_scratch, 0, -1, false, { "# @steer", "", "# @queue", "deferred follow-up" })
vim.api.nvim_win_set_cursor(0, { 4, 0 })
yap.scratch_send(queued_scratch)
assert(vim.b[queued_scratch].yap_queue_armed)
config.price_guard.enabled = true
config.price_guard.max_usd = 0.00000001
th.wait_until(function()
  return answer ~= nil
end, "armed follow-up did not ask for approval")
assert(not th.lines(queued_owner):find("deferred follow-up", 1, true), "parked follow-up was not rolled back")
answer("Send anyway")
th.wait_until(function()
  return scratchmod.section_text(queued_scratch, "queue") == ""
end, "approved follow-up not consumed")
assert(th.lines(queued_owner):find("deferred follow-up", 1, true), "approval sent completed conversation")
th.wait_until(function()
  return not yap.is_running(queued_owner)
end, "follow-up did not finish")
config.price_guard.max_usd = 1

for _, outcome in ipairs({ "cancel", "edit", "owner_edit", "scratch_wipe", "owner_wipe", "stop", "supersede" }) do
  local owner, scratch, approve = prepare("queue")
  if outcome == "edit" then
    vim.api.nvim_buf_set_lines(scratch, 4, -1, false, { "revised task" })
  elseif outcome == "owner_edit" then
    vim.api.nvim_buf_set_lines(owner, -1, -1, false, { "new unsent draft" })
  elseif outcome == "scratch_wipe" then
    vim.api.nvim_buf_delete(scratch, { force = true })
  elseif outcome == "owner_wipe" then
    vim.api.nvim_buf_delete(owner, { force = true })
  elseif outcome == "stop" then
    yap.stop(owner)
  elseif outcome == "supersede" then
    -- A newer send cancels the older continuation, even if it too is parked.
    local old = approve
    answer = nil
    assert(yap.send(owner) == false)
    approve = old
  end
  approve(outcome == "cancel" and "Cancel" or "Send anyway")
  vim.wait(100, function()
    return false
  end)
  assert(not yap.is_running(owner), outcome .. " resumed stale scratch operation")
  if vim.api.nvim_buf_is_loaded(owner) then
    assert(not th.lines(owner):find("# @assistant", 1, true), outcome .. " sent old conversation")
    assert(not th.lines(owner):find("authorized task", 1, true), outcome .. " left appended task")
  end
  if vim.api.nvim_buf_is_loaded(scratch) then
    assert(scratchmod.section_text(scratch, "queue") ~= "", outcome .. " consumed draft")
  end
end

-- Inline UI callbacks still wait until the failed attempt has rolled back.
local owner, scratch = prepare("steer")
answer("Cancel")
vim.wait(50, function()
  return false
end)
vim.ui.select = function(_, _, cb)
  cb("Send anyway")
  vim.wait(50, function()
    return false
  end)
  assert(not yap.is_running(owner), "inline approval resumed before scratch rollback")
end
yap.scratch_send(scratch)
th.wait_until(function()
  return th.lines(owner):find("# @assistant", 1, true)
end, "inline approval lost operation")
assert(scratchmod.section_text(scratch, "steer") == "")
assert(th.lines(owner):find("authorized task", 1, true))
th.wait_until(function()
  return not yap.is_running(owner)
end, "inline turn did not finish")
print("OK scratch deferred cost approval, rejection, edits, teardown and inline approval")
