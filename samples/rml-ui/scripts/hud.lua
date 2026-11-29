-- In-game HUD using the NATIVE ember.ui bindings registered in the engine.
-- No RmlLua table, no dofile and no Lua callback is kept by the game: every
-- call is a documented engine binding under the `ui` module.
-- Keep the frame interpretable so the source debugger can read locals.
if type(jit) == "table" and jit.off then jit.off() end

local M = {}

function M:start()
  self.t = 0
  self.hp = 100
  local loaded = ui.rml_load("samples/rml-ui/hud.rml")
  if not loaded then loaded = ui.rml_load("hud.rml") end
  if not loaded then log.warn("ember.ui: HUD document could not be loaded") end
end

function M:update(dt)
  self.t = self.t + dt
  if ui.rml_click("btn_pause") then
    self.hp = math.max(0, self.hp - 10)
    log.info("ember.ui: damage button -> hp " .. tostring(self.hp))
  end
  ui.rml_text("score", string.format("SCORE %04d", math.floor(self.t * 10)))
  ui.rml_style("hp_fill", "width", tostring(self.hp * 2.4) .. "px")
  ui.rml_text("hint", "HP " .. tostring(self.hp) .. " / 100  |  click Damage -10")
end

return M
