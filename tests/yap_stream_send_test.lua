-- yap-test: mock_fast
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK, notify_done = false })
local stream = require("harness.client.stream")
local state = require("harness.state")
local document = require("harness.model.document")
local guard = require("harness.client.costguard")

local function fresh()
  local buf = yap.new()
  vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "send exactly once" })
  th.wait_until(function()
    local clients = vim.lsp.get_clients({ bufnr = buf, name = "yap" })
    return clients[1] and clients[1].initialized
  end, "LSP did not attach")
  return buf
end

local function during_query(buf, action)
  local client = vim.lsp.get_clients({ bufnr = buf, name = "yap" })[1]
  local request = client.request_sync
  client.request_sync = function(self, method, ...)
    if method == "yap/messages" then
      client.request_sync = request
      local ran = false
      vim.schedule(function()
        action()
        ran = true
      end)
      local result = request(self, method, ...)
      assert(
        vim.wait(1000, function()
          return ran
        end),
        "scheduled reentry never ran"
      )
      return result
    end
    return request(self, method, ...)
  end
end

local buf = fresh()
local nested
local disposition = { error = "previous failure" }
state.errors[buf] = disposition.error
local check = guard.check
local queried = false
guard.check = function()
  queried = true
  return false
end
during_query(buf, function()
  nested = stream.send(buf)
  assert(not state.running[buf], "preflight masqueraded as a running turn")
end)
assert(stream.send(buf) == false)
assert(nested == false and queried, "reentrant send was not excluded")
assert(state.errors[buf] == disposition.error, "refused send changed disposition")
assert(not th.lines(buf):find("# @assistant", 1, true))
guard.check = check
assert(stream.send(buf), "reservation survived a refused send")
th.wait_until(function()
  return not yap.is_running(buf)
end, "turn did not finish")
local _, headings = th.lines(buf):gsub("# @assistant", "")
assert(headings == 1, "reentrant query dispatched twice")

local wiped = fresh()
during_query(wiped, function()
  vim.api.nvim_buf_delete(wiped, { force = true })
end)
local ok, sent = pcall(stream.send, wiped)
assert(ok and sent == false, "wiped query resumed: " .. tostring(sent))
assert(not state.running[wiped] and not state.servers[wiped], "wipe left send ownership")

local stopped = fresh()
during_query(stopped, function()
  stream.stop(stopped)
end)
assert(stream.send(stopped) == false, "stopped preflight resumed")
assert(stream.send(stopped), "stop did not release preflight")
th.wait_until(function()
  return not yap.is_running(stopped)
end, "retry did not finish")

local superseded = fresh()
local replacement
during_query(superseded, function()
  stream.stop(superseded)
  assert(stream.send(superseded), "replacement send did not start")
  replacement = state.running[superseded]
end)
assert(stream.send(superseded) == false, "stale query resumed after replacement")
assert(state.running[superseded] == replacement, "stale query overwrote replacement ownership")
th.wait_until(function()
  return not yap.is_running(superseded)
end, "replacement did not finish")

local context = require("harness.model.context")
local context_wipe = fresh()
context.register(function()
  vim.api.nvim_buf_delete(context_wipe, { force = true })
end)
local context_ok, context_sent = pcall(stream.send, context_wipe)
context.reset()
assert(context_ok and context_sent == false, "wiped context snapshot resumed: " .. tostring(context_sent))

local failed = fresh()
local messages = document.messages
document.messages = function()
  error("query failed")
end
assert(not pcall(stream.send, failed), "query exception was hidden")
document.messages = messages
assert(stream.send(failed), "query exception leaked reservation")
th.wait_until(function()
  return not yap.is_running(failed)
end, "retry did not finish")
print("OK stream preflight reentry, wipe, stop and exception")
