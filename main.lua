local _ = require("gettext")
local Device = require("device")
local Screen = require("device").screen
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local Event = require("ui/event")
local InputContainer = require("ui/widget/container/inputcontainer")

local Settings = require("lib/settings")
local Ruler = require("lib/ruler")
local RulerUI = require("lib/ui/ruler_ui")
local Menu = require("lib/ui/menu")
local Dispatcher = require("dispatcher")

local ReadingRuler = InputContainer:extend({
    name = "readingruler",
    is_doc_only = true,
})

function ReadingRuler:init()
    self.settings = Settings:new()

    self.ruler = Ruler:new({
        settings = self.settings,
        ui = self.ui,
        view = self.view,
        document = self.document,
    })

    self.ruler_ui = RulerUI:new({
        settings = self.settings,
        ruler = self.ruler,
        ui = self.ui,
        document = self.document,
        on_enabled_changed = function(enabled)
            self:_setCoreKeysActive(not enabled)
        end,
    })

    self.menu = Menu:new({
        settings = self.settings,
        ruler = self.ruler,
        ruler_ui = self.ruler_ui,
        ui = self.ui,
    })

    --- Register to main menu so that `addToMainMenu` is called
    self.ui.menu:registerToMainMenu(self.menu)

    -- Register to UIManager
    self.view:registerViewModule("reading_ruler", self)

    -- Register gesture events so we can handle them
    self:registerGestures()

    -- Register actions (custom gesture by user)
    self:registerActions()

    -- Register key bindings (arrows / page keys move the ruler)
    self:registerKeyEvents()

    -- Initialize UI if enabled
    if self.settings:isEnabled() then
        self:_setCoreKeysActive(false)
        -- NOTE: only build the UI here, positioning is set in onPageUpdate
        self.ruler_ui:buildUI()
        self.ruler_ui:requestPositionRestore()
    end
end

-- Register gestures, define the zones that we want to listen to
function ReadingRuler:registerGestures()
    local screen = Screen:getSize()
    local offset_ratio = 0.125
    local offset_ratio_end = 1 - offset_ratio * 2

    -- Set up gesture ranges for different parts of the screen
    if Device:isTouchDevice() then
        local range = Geom:new({
            x = offset_ratio * screen.w,
            y = offset_ratio * screen.h,
            w = offset_ratio_end * Screen:getWidth(),
            h = offset_ratio_end * Screen:getHeight(),
        })

        self.ges_events = {
            Tap = {
                GestureRange:new({
                    ges = "tap",
                    range = range,
                }),
            },
            Swipe = {
                GestureRange:new({
                    ges = "swipe",
                    range = range,
                }),
            },
        }
    end
end

-- While the ruler is enabled the arrow and page keys move it, and the
-- modifier keeps core's paging behaviour. Core binds those keys in
-- ReaderPaging, which sits earlier in the event chain, so its bindings
-- are marked inactive and equivalent modified bindings re-emit the
-- core events. Physical Ctrl arrives as "Alt" on SDL builds.
local RULER_KEYS = {
    { "Right" },
    { "Down" },
    { "RPgFwd" },
    { "LPgFwd" },
}
local RULER_KEYS_BACK = {
    { "Left" },
    { "Up" },
    { "RPgBack" },
    { "LPgBack" },
}

function ReadingRuler:registerKeyEvents()
    self.key_events.RulerNextLine = {
        RULER_KEYS[1],
        RULER_KEYS[2],
        RULER_KEYS[3],
        RULER_KEYS[4],
        event = "ReadingRulerNextLine",
    }
    self.key_events.RulerPreviousLine = {
        RULER_KEYS_BACK[1],
        RULER_KEYS_BACK[2],
        RULER_KEYS_BACK[3],
        RULER_KEYS_BACK[4],
        event = "ReadingRulerPreviousLine",
    }
    -- Modified variants: default behaviour, delegated to core.
    self.key_events.RulerDefaultNext = {
        { "Alt", "Right" },
        { "Alt", "Down" },
        { "Alt", "RPgFwd" },
        { "Alt", "LPgFwd" },
        { "Ctrl", "Right" },
        { "Ctrl", "Down" },
        { "Ctrl", "RPgFwd" },
        { "Ctrl", "LPgFwd" },
        event = "ReadingRulerDefaultNext",
    }
    self.key_events.RulerDefaultPrevious = {
        { "Alt", "Left" },
        { "Alt", "Up" },
        { "Alt", "RPgBack" },
        { "Alt", "LPgBack" },
        { "Ctrl", "Left" },
        { "Ctrl", "Up" },
        { "Ctrl", "RPgBack" },
        { "Ctrl", "LPgBack" },
        event = "ReadingRulerDefaultPrevious",
    }
end

-- Toggle core's own bindings for the keys we take over. Reversible and
-- idempotent; the original tables are never replaced.
function ReadingRuler:_setCoreKeysActive(active)
    local paging = self.ui and self.ui.paging
    if not paging or not paging.key_events then
        return
    end
    for _, name in ipairs({ "GotoNextPage", "GotoPrevPage", "GotoNextPos", "GotoPrevPos" }) do
        local binding = paging.key_events[name]
        if binding then
            binding.is_inactive = not active
        end
    end
end

function ReadingRuler:onReadingRulerNextLine()
    if not self.settings:isEnabled() then
        return false
    end
    self.ruler_ui:handleLineNavigation("next")
    return true
end

function ReadingRuler:onReadingRulerPreviousLine()
    if not self.settings:isEnabled() then
        return false
    end
    self.ruler_ui:handleLineNavigation("prev")
    return true
end

function ReadingRuler:onReadingRulerDefaultNext()
    if not self.settings:isEnabled() then
        return false
    end
    self.ui:handleEvent(Event:new("GotoViewRel", 1))
    return true
end

function ReadingRuler:onReadingRulerDefaultPrevious()
    if not self.settings:isEnabled() then
        return false
    end
    self.ui:handleEvent(Event:new("GotoViewRel", -1))
    return true
end

function ReadingRuler:onCloseWidget()
    self:_setCoreKeysActive(true)
end

-- Register actions so that user can bind them to gestures
function ReadingRuler:registerActions()
    Dispatcher:registerAction("reading_ruler_move_to_next_line", {
        category = "none",
        event = "ReadingRulerMoveToNextLine",
        title = _("Reading Ruler: Move to next line"),
        general = true,
    })

    Dispatcher:registerAction("reading_ruler_move_to_previous_line", {
        category = "none",
        event = "ReadingRulerMoveToPreviousLine",
        title = _("Reading Ruler: Move to previous line"),
        general = true,
    })

    -- Register state management actions
    Dispatcher:registerAction("reading_ruler_set_state", {
        category = "string",
        event = "ReadingRulerSetState",
        title = _("Reading Ruler"),
        general = true,
        args = { true, false },
        toggle = { _("enable"), _("disable") },
    })

    Dispatcher:registerAction("reading_ruler_toggle", {
        category = "none",
        event = "ReadingRulerToggle",
        title = _("Reading Ruler: toggle"),
        general = true,
    })
end

function ReadingRuler:addToMainMenu(menu_items)
    self.menu:addToMainMenu(menu_items)
end

function ReadingRuler:paintTo(bb, x, y)
    self.ruler_ui:paintTo(bb, x, y)
end

-- Document Events --
function ReadingRuler:onPageUpdate(new_page)
    return self.ruler_ui:onPageUpdate(new_page)
end

-- Viewport shifts that keep the same page (fragment pan, zoom, CRE
-- scroll) emit none of PageUpdate; without these the ruler stays at
-- stale screen coordinates and pending column switches never land.
function ReadingRuler:onViewRecalculate()
    return self.ruler_ui:onViewportChanged()
end

function ReadingRuler:onZoomUpdate()
    return self.ruler_ui:onViewportChanged()
end

function ReadingRuler:onPosUpdate()
    return self.ruler_ui:onViewportChanged()
end

function ReadingRuler:onRotationUpdate()
    self.ruler:updateScreenSize()
    return self.ruler_ui:onViewportChanged()
end

function ReadingRuler:onSetDimensions()
    self.ruler:updateScreenSize()
    return self.ruler_ui:onViewportChanged()
end

-- Gesture Events --
function ReadingRuler:onSwipe(arg, ges)
    return self.ruler_ui:onSwipe(arg, ges)
end

function ReadingRuler:onTap(arg, ges)
    return self.ruler_ui:onTap(arg, ges)
end

-- Custom Events (Actions) --
function ReadingRuler:onReadingRulerMoveToNextLine()
    self.ruler_ui:handleLineNavigation("next")
end

function ReadingRuler:onReadingRulerMoveToPreviousLine()
    self.ruler_ui:handleLineNavigation("prev")
end

function ReadingRuler:onReadingRulerSetState(state)
    self.ruler_ui:setEnabled(state)
end

function ReadingRuler:onReadingRulerToggle()
    self.ruler_ui:setEnabled(not self.settings:get("enabled"))
end

return ReadingRuler
