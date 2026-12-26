local M = {}

local state = require("harness.state")
local config = require("harness.config")

-- Steps assumed per turn: one tool round trip, the common shape. A longer
-- agentic turn costs more than the estimate; the winbar and audit report what
-- was actually spent.
local STEPS = 2

-- The approval lives in a buffer variable, so it dies with the buffer instead
-- of leaking into a reused buffer number.
local APPROVED = "yap_cost_approved"

--- Worst-case US-dollar cost of one turn with `ctx` tokens of context on
--- `combo`, or nil when the catalog has no entry (never guess a price).
function M.estimate(combo, ctx)
  local info = config.model_price(combo)
  local input = info and tonumber(info.input) or 0
  if input <= 0 or not ctx or ctx <= 0 then
    return nil
  end
  return ctx * STEPS * input / 1e6
end

--- Context size to price: the larger of the last turn's real prompt and a byte
--- estimate of what is about to be sent. The message list is the same one
--- `send()` already asked the backend for.
function M.context_tokens(buf, messages)
  local last = state.last_turn[buf]
  local known = last and tonumber(last.context_prompt) or 0
  local chars = 0
  for _, m in ipairs(messages or {}) do
    chars = chars + #(m.content or "")
  end
  return math.max(known, math.floor(chars / 4))
end

--- True when this send may proceed. False parks it: `ask` has already opened
--- the confirmation. `resume` receives the approved override, or nil on cancel.
--- Without it, approval re-enters stream.send().
--- `unattended` is true for a subagent, which is never blocked.
function M.check(buf, combo, messages, unattended, resume)
  local cfg = config.price_guard or {}
  if unattended or cfg.enabled == false then
    return true
  end
  local limit = tonumber(cfg.max_usd) or 0
  if limit <= 0 then
    return true
  end
  local ctx = M.context_tokens(buf, messages)
  local cost = M.estimate(combo, ctx)
  if not cost or cost < limit then
    return true
  end
  if vim.b[buf][APPROVED] == combo then
    return true
  end
  M.ask(buf, combo, ctx, cost, resume)
  return false
end

--- Ask about one turn. "Send anyway" covers the rest of the session for this
--- model, so a repeated expensive turn does not nag; switching model re-arms
--- the guard, because the approval is keyed by combo.
function M.ask(buf, combo, ctx, cost, resume)
  local question =
    string.format("%s · %s context × %d steps ≈ $%.2f", combo, require("harness.util").fmt_tokens(ctx), STEPS, cost)
  local answered = false
  vim.ui.select({ "Send anyway", "Switch model…", "Cancel" }, { prompt = question }, function(choice)
    if answered then
      return
    end
    answered = true
    if not vim.api.nvim_buf_is_loaded(buf) then
      if resume then
        resume(nil)
      end
      return
    end
    if choice == "Send anyway" then
      vim.b[buf][APPROVED] = combo
      local override = { combo = combo, cost = cost }
      if resume then
        resume(override)
      else
        require("harness.client.stream").send(buf, override)
      end
    else
      if resume then
        resume(nil)
      end
      if choice == "Switch model…" then
        require("harness").change_model(nil)
      end
    end
  end)
end

return M
