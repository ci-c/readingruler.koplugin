local _ = require("gettext")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local MovableContainer = require("ui/widget/container/movablecontainer")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")

local Viewport = require("lib/navigation/viewport")

local ignore_events = {
    "hold",
    "hold_release",
    "hold_pan",
    "swipe",
    "touch",
    "pan",
    "pan_release",
}

---@class RulerUI
---@field ruler Ruler
---@field settings Settings
---@field ui table
---@field document table
---@field ruler_widget table
---@field movable_widget table
---@field on_enabled_changed? fun(enabled: boolean)
---@field _viewport_sig? string
---@field _restore_position? boolean
---@field _viewport_adapter? Viewport
local RulerUI = WidgetContainer:new()

function RulerUI:new(args)
    local o = WidgetContainer:new(args)
    setmetatable(o, self)
    self.__index = self

    o.ruler = args.ruler
    o.settings = args.settings
    o.ui = args.ui
    o.document = args.document
    o.on_enabled_changed = args.on_enabled_changed

    o:init()

    return o
end

function RulerUI:init()
    self.ruler_widget = nil
    self.movable_widget = nil
    self._viewport_adapter = nil
end

-- Paints every ruler segment with the same drawers core uses for
-- highlights (ReaderView:drawHighlightRect): underscore, strikeout,
-- invert, lighten. Segments are relative to the widget's own box.
-- Extends Widget: MovableContainer calls getSize() on its child.
local Widget = require("ui/widget/widget")
local RulerPaint = Widget:extend({})

local function paintDashed(bb, x, y, width, thickness, color)
    local dash_length, gap_length = 14, 10
    local cursor = x
    while cursor < x + width do
        bb:paintRect(cursor, y, math.min(dash_length, x + width - cursor), thickness, color)
        cursor = cursor + dash_length + gap_length
    end
end

function RulerPaint:paintTo(bb, x, y)
    local props = self.props or {}
    local thickness = props.thickness or 2
    for _, segment in ipairs(self.segments or {}) do
        local segment_x, segment_y = x + segment.x, y + segment.y
        local width, height = segment.w, segment.h
        if props.drawer == "invert" then
            bb:invertRect(segment_x, segment_y, width, height)
        elseif props.drawer == "lighten" then
            bb:darkenRect(segment_x, segment_y, width, height, props.intensity or 0.2)
        elseif props.drawer == "strikeout" then
            bb:paintRect(
                segment_x,
                segment_y + math.floor(height / 2),
                width,
                thickness,
                props.color
            )
        elseif props.style == "dashed" then
            paintDashed(bb, segment_x, segment_y + height - 1, width, thickness, props.color)
        else -- underscore
            bb:paintRect(segment_x, segment_y + height - 1, width, thickness, props.color)
        end
    end
end

-- Build the UI components needed, BUT not responsible for drawing them
-- drawing will be taken care of by the updateUI/repaint functions.
-- The reason is that, during initialization buildUI will be called.
-- In that flow, we will draw the UI in the onPageUpdate function.
-- @see RulerUI:setEnabled to see the flow of how the UI is built and drawn.
function RulerUI:buildUI()
    self.ruler_widget = RulerPaint:new({
        segments = {},
        props = {},
        dimen = Geom:new({ w = 0, h = 0 }),
    })
    self.movable_widget = MovableContainer:new({
        ignore_events = ignore_events,
        self.ruler_widget,
    })
end

-- Set positions and styling of the ruler, and repaint the UI to reflect changes.
function RulerUI:updateUI()
    if not self.movable_widget or not self.ruler_widget then
        return
    end
    local geometry = self.ruler:getRulerGeometry()
    if geometry.y == nil then
        return
    end

    -- Old region must be repainted too: capture it before overwriting.
    local previous_dimen = self.movable_widget.dimen and self.movable_widget.dimen:copy()
    self.movable_widget:setMovedOffset({ x = geometry.x, y = geometry.y })
    self.ruler_widget.dimen.w = geometry.w
    self.ruler_widget.dimen.h = geometry.h
    -- MovableContainer builds its own dimen once, at first paint, and
    -- afterwards only updates x/y. Keep it in sync here, otherwise a
    -- widget first painted at zero size keeps a 0x0 repaint region and
    -- the ruler never becomes visible again.
    self.movable_widget.dimen = Geom:new({
        x = geometry.x,
        y = geometry.y,
        w = geometry.w,
        h = geometry.h,
    })

    local segments = {}
    for _, segment in ipairs(geometry.segments or {}) do
        segments[#segments + 1] = {
            x = segment.x - geometry.x,
            y = segment.y - geometry.y,
            w = segment.w,
            h = segment.h,
        }
    end
    self.ruler_widget.segments = segments
    self.ruler_widget.props = self.ruler:getRulerProperties()

    self:repaint(previous_dimen)
end

-- Refresh only select region of the screen where the ruler has or will be drawn.
---@param previous_dimen? table region painted before the move
function RulerUI:repaint(previous_dimen)
    if not self.movable_widget then
        return
    end

    local orig_dimen = previous_dimen

    -- The callback runs in the next tick, so movable_widget here is
    -- already at the new position.
    UIManager:setDirty("all", function()
        -- If widget is already drawn, combine the original dimen with the new one
        local current_dimen = self.movable_widget.dimen
        local update_region = orig_dimen and orig_dimen:combine(current_dimen) or current_dimen
        logger.dbg("ReadingRuler: refresh region", update_region)
        return "ui", update_region
    end)
end

-- We'll delegate the drawing of the movable container to MovableContainer widget.
function RulerUI:paintTo(bb, x, y)
    if not self.settings:isEnabled() then
        return
    end

    if self.movable_widget then
        self.movable_widget:paintTo(bb, x, y)
    end
end

-- Ask the next page update to restore the position saved in the book's
-- sidecar before falling back to normal landing.
function RulerUI:requestPositionRestore()
    self._restore_position = true
end

-- In each page update, we need to calculate the coordinates of the ruler line
-- based on each page text lines and navigation direction (next, prev, jump).
function RulerUI:onPageUpdate(new_page)
    if not self.settings:isEnabled() then
        return
    end

    if self._restore_position then
        self._restore_position = false
        if self.ruler:restorePosition() then
            self:updateUI()
            self._viewport_sig = self.ruler:viewportSignature()
            return
        end
    end

    -- This will only calculate the ruler position
    self.ruler:setInitialPositionOnPage(new_page)

    -- After calculating the position, we need to update the UI
    self:updateUI()
    self._viewport_sig = self.ruler:viewportSignature()
end

-- Viewport shifted without a page change (fragment pan, zoom, CRE
-- scroll): keep the ruler on its line at the new screen position, or
-- land a pending scroll target that just came on screen. Deduplicated
-- by viewport signature: one shift often emits several events, and a
-- nested ViewRecalculate during PageUpdate must not re-land.
function RulerUI:onViewportChanged()
    if not self.settings:isEnabled() then
        return false
    end
    if not self.ruler.current_line and not self.ruler.pending then
        return false
    end
    local sig = self.ruler:viewportSignature()
    if sig == self._viewport_sig then
        return false
    end
    self._viewport_sig = sig
    if self.ruler:restoreAnchor() then
        self:updateUI()
        return true
    end
    return false
end

-- Viewport adapter: all pan/turn policy lives in lib/navigation/viewport.
function RulerUI:_viewport()
    if not self._viewport_adapter then
        self._viewport_adapter = Viewport:new({
            ruler = self.ruler,
            ui = self.ui,
            on_changed = function()
                return self:onViewportChanged()
            end,
        })
    end
    return self._viewport_adapter
end

--- Handle navigation between lines or pages, returns true if handled
---@param direction string "next" or "prev" to indicate navigation direction
---@return boolean
-- Cycle detector: within one direction of travel a navigation state
-- (page, flow index, line anchor, viewport, pending target) must never
-- repeat. A repeat means the sequence is looping, which is a bug by
-- definition - fail with a traceback instead of looping silently.
function RulerUI:handleLineNavigation(direction)
    -- One set per direction: a next/prev round trip legitimately returns
    -- to the same state, a repeat inside one direction is a cycle.
    if self._visited_direction ~= direction then
        self._visited_direction = direction
        self._visited = {}
    end
    self._visited = self._visited or {}
    local result = self:_navigateLines(direction)
    if result then
        local line = self.ruler.current_line
        local view = self.ui.view
        local visible_area = view and view.visible_area or {}
        local pending = self.ruler.pending
        local key = table.concat({
            tostring(self.ruler:currentPageNumber()),
            tostring(self.ruler.current_index),
            tostring(line and line.native_x),
            tostring(line and line.native_y),
            tostring(visible_area.x),
            tostring(visible_area.y),
            tostring(view and view.state and view.state.zoom),
            tostring(pending and pending.index),
            tostring(pending and pending.direction),
        }, "|")
        if self._visited[key] then
            error("ReadingRuler: navigation cycle detected (" .. direction .. "): " .. key)
        end
        self._visited[key] = true
    end
    return result
end

function RulerUI:_navigateLines(direction)
    local sign = direction == "next" and 1 or -1
    -- Plain if: `sign > 0 and next() or prev()` would call prev() when
    -- next() returns false (the Lua and/or idiom), reversing direction
    -- exactly at a page boundary.
    local res, line
    if sign > 0 then
        res, line = self.ruler:moveToNextLine()
    else
        res, line = self.ruler:moveToPreviousLine()
    end
    if res == true then
        self:updateUI()
        return true
    end
    if res == "scroll_up" or res == "scroll_down" then
        return self:_viewport():navigate(line, direction) ~= "boundary"
    end
    -- No line step: the sequence boundary, an empty flow, or a reflow
    -- scroll that could not move. Only a real boundary may turn the
    -- page, otherwise the turn would skip lines still ahead.
    if not self.ruler:isAtFlowBoundary(direction) then
        return false
    end
    return self:_viewport():turn(direction) == "changed"
end

-- Ruler enabled state --
function RulerUI:setEnabled(enabled)
    if enabled then
        self.settings:enable()
        self:buildUI()
        self:requestPositionRestore()
        self.ruler:setInitialPositionOnPage(
            (self.document.getCurrentPage and self.document:getCurrentPage())
                or (self.ui.view and self.ui.view.state and self.ui.view.state.page)
        )
        self:updateUI()
        self:displayNotification(_("Reading ruler enabled"))
    else
        self.settings:disable()
        self:repaint()
        self:displayNotification(_("Reading ruler disabled"))
    end
    -- Observers run after the setting is stored so they can start or stop
    -- subsystems based on the new state.
    if self.on_enabled_changed then
        self.on_enabled_changed(enabled)
    end
end

function RulerUI:toggleEnabled()
    self:setEnabled(not self.settings:isEnabled())
end

-- Gesture handling --
function RulerUI:onTap(_, ges)
    if not self.settings:isEnabled() then
        return false
    end

    local is_tap_to_move = self.ruler:isTapToMoveMode()
    -- movable_widget.dimen is in screen coordinates; the paint widget's
    -- own dimen is relative to its box.
    local is_tap_on_ruler = self.movable_widget ~= nil
        and self.movable_widget.dimen ~= nil
        and ges.pos:intersectWith(self.movable_widget.dimen)

    if is_tap_on_ruler then
        if is_tap_to_move then
            self.ruler:exitTapToMoveMode()
        else
            self.ruler:enterTapToMoveMode()
            self:notifyTapToMove()
        end

        self:updateUI()
        return true
    end

    if is_tap_to_move then
        self.ruler:moveToNearestLine(ges.pos.y, ges.pos.x)
        self.ruler:exitTapToMoveMode()
        self:updateUI()
        return true
    end

    if self.settings:get("navigation_mode") == "tap" then
        return self:handleLineNavigation("next")
    end

    return false
end

function RulerUI:onSwipe(_, ges)
    if not self.settings:isEnabled() then
        return false
    end

    local navigation_mode = self.settings:get("navigation_mode")

    if navigation_mode == "swipe" or navigation_mode == "tap" then
        -- Swipe up will move to previous line either way
        if ges.direction == "north" then
            return self:handleLineNavigation("prev")
        end

        -- only move down if swipe to south and navigation_mode is swipe
        if navigation_mode == "swipe" and ges.direction == "south" then
            return self:handleLineNavigation("next")
        end
    end

    return false
end

-- Notifications --
function RulerUI:displayNotification(text)
    -- Only show notifications if enabled in settings
    if not self.settings:get("notification") then
        return
    end

    UIManager:show(Notification:new({
        text = text,
        timeout = 2,
    }))
end

function RulerUI:notifyTapToMove()
    UIManager:show(Notification:new({
        face = Font:getFace("xx_smallinfofont"),
        text = _("Tap anywhere to move ruler or tap the ruler again to exit."),
        timeout = 3,
    }))
end

return RulerUI
