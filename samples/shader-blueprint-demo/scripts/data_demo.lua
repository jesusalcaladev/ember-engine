-- data_demo.lua — gameplay data from .ember resources (F8).
-- Load once in start(), keep the tables in self, read them for free after.
local M = {}

function M:start()
    self.fox = data.get("data/animals/fox.ember")
    self.quest = data.get("data/missions/first_steps.ember")
    if self.fox then
        log.info("fox: " .. self.fox.name .. " speed " .. tostring(self.fox.stats.speed))
    end
    if self.quest then
        log.info("quest: " .. self.quest.title .. " (" .. tostring(#self.quest.steps) .. " steps)")
    end
end

function M:update(dt)
    if self.fox and self.fox.stats then
        local speed = self.fox.stats.speed * 20
        actor.move_by(self, speed * dt, 0)
    end
end

return M
