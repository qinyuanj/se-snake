-- 开发期 GM 面板视图模型：只保存抽屉开关、当前 Tab 与回显文案，不持有任何权威状态。
local ReadOnly = require("client.arena_panels.read_only")
local GmConfig = require("client.arena_panels.gm_config")
local Spoke = require("common.packages.spoke.api")

---@class ClientGmModel
---@field _backing table
---@field _view table
---@field open SpokeState
---@field tab SpokeState
---@field status SpokeState
local GmModel = {}
GmModel.__index = GmModel

---@return ClientGmModel
function GmModel.new()
  local backing = {
    open = false,
    tab = GmConfig.TABS[1].id,
    status = GmConfig.IDLE_STATUS,
  }
  return setmetatable({
    open = Spoke.State.new(backing.open),
    tab = Spoke.State.new(backing.tab),
    status = Spoke.State.new(backing.status),
    _backing = backing,
    _view = ReadOnly.wrap(backing),
  }, GmModel)
end

---@param open boolean
function GmModel:set_open(open)
  local expanded = open == true
  self._backing.open = expanded
  self.open:set(expanded)
end

---@param tab_id string
function GmModel:set_tab(tab_id)
  self._backing.tab = tab_id
  self.tab:set(tab_id)
end

---@param status string
function GmModel:set_status(status)
  if type(status) == "string" and #status > 0 then
    self._backing.status = status
    self.status:set(status)
  end
end

---@return table
function GmModel:view()
  return self._view
end

return GmModel
