-- ember.ui — the curated Lua facade over RmlUI's GameContext.
-- No raw Rml::* type is needed by game logic: documents are loaded by path and
-- elements are addressed by their stable ids. RmlLua is attached to the same
-- lua_State by the engine before any behavior runs.
-- The sample's hud.lua inlines this module because behavior chunks are
-- sandboxed without dofile; copy these functions into a game script, or load
-- this file from a project that whitelists dofile.
local M = {}

local doc = nil

function M.context()
  if not rmlui or not rmlui.contexts then return nil end
  return rmlui.contexts["game"]
end

function M.load(path)
  local ctx = M.context()
  if not ctx then log.warn("ember.ui: no game context"); return false end
  doc = ctx:LoadDocument(path)
  if not doc then log.warn("ember.ui: could not load " .. tostring(path)); return false end
  doc:Show()
  log.info("ember.ui: loaded " .. tostring(path))
  return true
end

function M.element(id)
  if not doc then return nil end
  return doc:GetElementById(id)
end

function M.text(id, value)
  local el = M.element(id)
  if el then el.inner_rml = tostring(value) end
end

function M.attribute(id, name, value)
  local el = M.element(id)
  if el then el:SetAttribute(name, tostring(value)) end
end

function M.class(id, name, on)
  local el = M.element(id)
  if el then el:SetClass(name, on and true or false) end
end

function M.style(id, property, value)
  local el = M.element(id)
  if el then el.style[property] = tostring(value) end
end

function M.visible(id, on)
  M.style(id, "display", on and "block" or "none")
end

function M.on_click(id, fn)
  local el = M.element(id)
  if el and fn then el:AddEventListener("click", fn) end
end

return M
