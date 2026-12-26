-- client/test/ui/ui_playtest_framework.lua：Studio 试玩自测框架。
-- 仅限 Studio：非 Studio 环境不初始化、不创建节点、不注册计时器。
local TF = {}
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return TF end

local function studio() if RunService == nil or not RunService:IsStudio() then error("NOT_STUDIO") end end

local initOk, initErr = pcall(function()
  ---@type any
  local players = assert(game:GetService("Players"), "NO_PLAYERS")
  ---@type any
  local lp = assert(players.LocalPlayer, "NO_LOCAL_PLAYER")
  ---@type any
  local eui = assert(assert(lp.PlayerGui, "NO_PLAYER_GUI").EuiManager, "NO_EUI_MANAGER")
  TF.localPlayer, TF.euiManager, TF.rootNode = lp, eui, eui:GetRootNode()
end)
if not initOk then print("[TEST:ERROR] framework_init | " .. tostring(initErr)) end

local rootNode, Runner = TF.rootNode, {}
Runner.__index = Runner

function Runner:assert(name, cond, detail)
  if cond then
    self.passed = self.passed + 1
    return print("[TEST:PASS] " .. name)
  end
  self.failed = self.failed + 1
  print("[TEST:FAIL] " .. name .. (detail and (" | " .. tostring(detail)) or ""))
end

function Runner:assertNotNil(name, v) self:assert(name, v ~= nil, "got nil") end

function Runner:assertEqual(name, a, e, d)
  self:assert(name, a == e, d or string.format("expected %s actual %s", tostring(e), tostring(a)))
end

function Runner:assertInRange(name, a, e, tol, d)
  tol = tol or 0.01
  self:assert(name, math.abs(a - e) <= tol, d or string.format("expected %s +/-%s actual %s", e, tol, a))
end

function Runner:finish()
  print(string.format("[TEST:END] %s | passed=%d failed=%d", self.suiteName, self.passed, self.failed))
end

for method, spec in pairs({
  assertVisible = { "Visible", true }, assertHidden = { "Visible", false },
  assertText = { "Text" }, assertTouchEnabled = { "TouchEnabled" },
}) do
  Runner[method] = function(self, name, node, expected)
    if node == nil then return self:assert(name, false, "node is nil") end
    local field, target = spec[1], spec[2]
    if target == nil then target = expected end
    self:assert(name, node[field] == target,
      string.format("expected %s=%s actual %s", field, tostring(target), tostring(node[field])))
  end
end

---创建试玩套件执行器，输出统一 `[TEST:*]` 协议日志。
---@param suiteName string
---@return table
function TF.createRunner(suiteName)
  studio()
  print("[TEST:BEGIN] " .. suiteName)
  return setmetatable({ suiteName = suiteName, passed = 0, failed = 0, shared = {} }, Runner)
end

-- 当前公开 UserInputService 无输入注入接口，直接派发 OnClicked 仅验证回调与业务状态。
function TF.dispatchClick(node)
  studio()
  if node == nil or node.OnClicked == nil then return false, node == nil and "node is nil" or "no OnClicked" end
  return pcall(function() node.OnClicked:Fire(TF.localPlayer) end)
end

function TF.findNode(name)
  studio()
  return rootNode:FindFirstChild(name, true)
end

function TF.findNodeOrFail(runner, name, prefix)
  local node = TF.findNode(name)
  runner:assertNotNil((prefix or name) .. "_exists", node)
  return node
end

function TF.safeClick(runner, name)
  local node = TF.findNode(name)
  if node == nil then return runner:assert(name .. "_click", false, name .. " not found") or false end
  local ok, err = TF.dispatchClick(node)
  runner:assert(name .. "_clicked", ok, err)
  return ok
end

-- ScreenGui 无公开 TakeScreenshot，只输出供外部 CLI 消费的检查点。
function TF.screenshot(label)
  studio()
  print("[TEST:SCREENSHOT_REQUEST] " .. (label or "unnamed"))
end

function TF.scene(name)
  return { name = "scene_" .. name, delay = 0, fn = function() print("[TEST:SCENE] === " .. name .. " ===") end }
end

function TF.screenshotStep(label)
  return { name = "ss_" .. (label or "unnamed"), delay = 0, fn = function() TF.screenshot(label) end }
end

function TF.runSteps(runner, steps) TF.runAsync(runner, steps, { sync = true, default_delay = 0 }) end

local function failed_need(needs, results)
  if type(needs) == "string" then return results[needs] == false and needs or nil end
  for _, name in ipairs(type(needs) == "table" and needs or {}) do
    if results[name] == false then return name end
  end
  return nil
end

-- 统一步骤调度器：支持同步 runSteps、异步 run/wait、needs 前置短路与安全兜底超时。
function TF.runAsync(runner, steps, opts)
  studio()
  ---@type any, any
  local timer, safety_timer = assert(game:GetService("TimerService"), "NO_TIMER_SERVICE"), nil
  opts = opts or {}
  local is_sync, finished, idx, results, ddelay = opts.sync == true, false, 1, {}, opts.default_delay or 0.05

  local function finish_once(fail_tag, fail_err)
    if finished then return end
    finished = true
    if fail_tag ~= nil then runner:assert(fail_tag, false, tostring(fail_err)) end
    if safety_timer ~= nil then pcall(function() safety_timer:Cancel() end) end
    if type(opts.on_finish) == "function" then pcall(opts.on_finish, runner) end
    if opts.call_finish ~= false then runner:finish() end
  end

  local function after(sec, fn)
    return timer:CreateTimer(1, sec, false, function()
      if finished then return end
      local ok, err = pcall(fn)
      if not ok then finish_once("core_timer_callback_pcall", err) end
    end)
  end

  local function next_step()
    if finished then return end
    local step = steps[idx]
    idx = idx + 1
    if step == nil then return finish_once() end
    local needs = step.needs
    if needs == nil and opts.auto_chain and idx > 2 then needs = steps[idx - 2].name end
    local need = failed_need(needs, results)
    if need ~= nil then
      results[step.name] = false
      runner:assert(step.name, false, "前置失败短路: " .. tostring(need))
      return next_step()
    end
    if step.kind == "wait" then
      local iv = step.interval_s or 0.2
      local polls, max_p = 0, math.max(1, math.ceil((step.timeout_s or 5) / iv))

      local function poll()
        if finished then return end
        if polls == 0 then print("[TEST:STEP] " .. tostring(step.name)) end
        polls = polls + 1
        local ok, res, detail = pcall(step.pred, runner.shared, polls)
        if not (ok and res == true) and polls < max_p then return after(iv, poll) end
        results[step.name] = ok and res == true
        runner:assert(step.name, results[step.name], ok and tostring(detail or "等待超时") or tostring(res))
        next_step()
      end
      return poll()
    end
    after(step.delay or ddelay, function()
      print("[TEST:STEP] " .. tostring(step.name))
      local before = runner.failed
      local ok, err = pcall(step.fn, runner, runner.shared)
      if not ok and is_sync then
        print("[TEST:ERROR] step=" .. tostring(step.name) .. " | " .. tostring(err))
        runner.failed = runner.failed + 1
      elseif not ok then
        runner:assert(step.name, false, tostring(err))
      end
      results[step.name] = ok and runner.failed == before
      next_step()
    end)
  end

  if (opts.safety_timeout_s or 0) > 0 then
    safety_timer = after(opts.safety_timeout_s, function() finish_once("core_suite_safety_timeout", "超过安全兜底时长") end)
  end
  local ok_s, err_s = pcall(next_step)
  if not ok_s then finish_once("core_suite_bootstrap", err_s) end
end

return TF
