-- 开发期 GM 面板视图模型：只保存抽屉开关、当前 Tab 与回显文案，不持有任何权威状态。
local ReadOnly = require("client.arena_panels.read_only")
local GmConfig = require("client.arena_panels.gm_config")

---@class ClientGmModel
---@field _backing table
---@field _view table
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
    _backing = backing,
    _view = ReadOnly.wrap(backing),
  }, GmModel)
end

---@return boolean
function GmModel:is_open()
  return self._backing.open == true
end

---@param open boolean
function GmModel:set_open(open)
  self._backing.open = open == true
end

---@return boolean
function GmModel:toggle()
  self._backing.open = not self._backing.open
  return self._backing.open
end

---@param tab_id string
function GmModel:set_tab(tab_id)
  self._backing.tab = tab_id
end

---@return string
function GmModel:tab()
  return self._backing.tab
end

---@param status string
function GmModel:set_status(status)
  if type(status) == "string" and #status > 0 then
    self._backing.status = status
  end
end

---@return string
function GmModel:status()
  return self._backing.status
end

---@return table
function GmModel:view()
  return self._view
end

return GmModel
