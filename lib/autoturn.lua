-- Autoturn: advance the reading ruler one line on a timer.
--
-- Modelled on KOReader's own autoturn plugin
-- (plugins/autoturn.koplugin/main.lua): the same settings-driven
-- start/stop, UIManager scheduling, pause policy and input handling, with
-- one difference: a tick steps the ruler instead of turning a page. The
-- ruler's navigation layers already turn the page when a line step reaches
-- the end of the flow, so autoturn never turns pages itself.

local UIManager = require("ui/uimanager")
local time = require("ui/time")
local T = require("ffi/util").template
local _ = require("gettext")
local trace = require("lib/navigation/trace")

---@class Autoturn
---@field settings Settings
---@field ruler_ui RulerUI
---@field task fun()
---@field scheduled boolean
---@field last_action_time number
---@field epoch integer
local Autoturn = {}
Autoturn.__index = Autoturn

---@param args { settings: Settings, ruler_ui: RulerUI }
---@return Autoturn
function Autoturn:new(args)
    local o = setmetatable({}, self)
    o.settings = args.settings
    o.ruler_ui = args.ruler_ui
    o.scheduled = false
    o.last_action_time = 0
    -- Bumped by start/stop: a tick compares it after acting to notice that
    -- the action already changed the timer state (stopped, restarted).
    o.epoch = 0
    o.task = function()
        o:_schedule()
    end
    return o
end

---@return number
function Autoturn:_interval()
    return self.settings:get("autoturn_interval") or 0
end

---@return boolean
function Autoturn:_enabled()
    return self.settings:get("autoturn_enabled") == true and self:_interval() > 0
end

-- A tick may act only while the ruler is enabled and no menu or dialog
-- covers the reader; core autoturn uses the same topmost-widget check.
---@return boolean
function Autoturn:_canAct()
    if not self.settings:isEnabled() then
        return false
    end
    if UIManager.getTopmostVisibleWidget then
        local top_widget = UIManager:getTopmostVisibleWidget() or {}
        if top_widget.name ~= "ReaderUI" then
            return false
        end
    end
    return true
end

function Autoturn:_unschedule()
    if self.scheduled then
        UIManager:unschedule(self.task)
        self.scheduled = false
    end
end

function Autoturn:_schedule()
    if not self:_enabled() then
        -- Interval dropped to zero (or autoturn was disabled): drop the
        -- pending timer instead of leaving a stale scheduled flag behind.
        self:_unschedule()
        return
    end
    local interval = self:_interval()
    local delay = self.last_action_time + time.s(interval) - UIManager:getElapsedTimeSinceBoot()
    if delay <= 0 then
        local epoch = self.epoch
        if self:_canAct() then
            trace("autoturn tick")
            self.ruler_ui:handleLineNavigation("next")
            self.last_action_time = UIManager:getElapsedTimeSinceBoot()
            -- The action runs synchronously and may stop, disable or close
            -- the ruler (EndOfBook closes the document). Only reschedule if
            -- it did not change the timer state itself.
            if self.epoch ~= epoch then
                return
            end
        else
            trace("autoturn tick paused")
        end
        UIManager:scheduleIn(interval, self.task)
        self.scheduled = true
    else
        UIManager:scheduleIn(time.to_number(delay), self.task)
        self.scheduled = true
    end
end

function Autoturn:start()
    if not self:_enabled() or not self.settings:isEnabled() then
        return
    end
    trace("autoturn start interval=" .. tostring(self:_interval()))
    self.epoch = self.epoch + 1
    self:_unschedule()
    self.last_action_time = UIManager:getElapsedTimeSinceBoot()
    self:_schedule()
    self.ruler_ui:displayNotification(
        T(_("Autoturn: advancing the ruler every %1 s"), self:_interval())
    )
end

function Autoturn:stop()
    if not self.scheduled then
        return
    end
    trace("autoturn stop")
    self.epoch = self.epoch + 1
    self:_unschedule()
end

-- User activity restarts the countdown so autoturn never advances right
-- after a tap or key press.
function Autoturn:onInputEvent()
    self.last_action_time = UIManager:getElapsedTimeSinceBoot()
end

return Autoturn
