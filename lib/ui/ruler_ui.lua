local _ = require("gettext")
local Event = require("ui/event")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local MovableContainer = require("ui/widget/container/movablecontainer")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")

local function trace(...)
    if logger.LvDEBUG then
        logger.LvDEBUG("ReadingRuler", ...)
    end
end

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
    self.touch_container_widget = nil
    self.movable_widget = nil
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

    self.movable_widget:setMovedOffset({ x = geometry.x, y = geometry.y })
    -- Mutate in place: the movable container may hold a reference to
    -- this very dimen table.
    self.ruler_widget.dimen.w = geometry.w
    self.ruler_widget.dimen.h = geometry.h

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

    self:repaint()
end

-- Refresh only select region of the screen where the ruler has or will be drawn.
function RulerUI:repaint()
    if not self.movable_widget then
        return
    end

    local orig_dimen = nil
    -- If widget is already drawn, get the dimen before move
    if self.movable_widget.dimen then
        orig_dimen = self.movable_widget.dimen:copy()
    end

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
    if not self.ruler.current_sbox and not self.ruler.pending then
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

-- Apply a pan and report whether the viewport actually moved.
-- ReaderView:PanningUpdate clamps inside page_area, so "no move" means
-- the requested shift is beyond the page edge.
function RulerUI:_applyPan(dx, dy)
    local before = self.ruler:viewportSignature()
    self.ui.view:PanningUpdate(dx, dy)
    local moved = self.ruler:viewportSignature() ~= before
    trace("pan", "d=" .. tostring(dx) .. "," .. tostring(dy), "moved=" .. tostring(moved))
    return moved
end

-- Panorama order: finish the vertical cycle inside the current
-- horizontal window first, then shift right toward a column outside it.
-- A clamped vertical pass retries with the suppressed horizontal part
-- before concluding the target is unreachable, so a cross-column step
-- is never mistaken for a page turn.
--
-- Termination: each pass either resolves the pending, moves the
-- viewport closer to the target, or clamps. A move strictly reduces the
-- remaining delta or exhausts the page slack (PanningUpdate clamps to
-- page_area), so after at most two moves per axis a pass clamps. A
-- clamp ends in skipToReachable, which lands on a strictly later line
-- or returns false, and false turns the page. Hence a tap always
-- terminates and always changes something.
local MAX_PAN_PASSES = 4

function RulerUI:_panPaged()
    for _ = 1, MAX_PAN_PASSES do
        local pan_x, pan_y = self.ruler:pendingPanDelta(true)
        if not pan_x then
            break
        end
        if not self:_applyPan(pan_x, pan_y) then
            local full_x, full_y = self.ruler:pendingPanDelta(false)
            if full_x and self:_applyPan(full_x, full_y) then
                break
            end
            local direction = self.ruler.pending and self.ruler.pending.direction
            local sign = direction == "prev" and -1 or 1
            if self.ruler:skipToReachable(sign) then
                break
            end
            self.ruler.pending = nil
            return self:_turnPage(sign)
        end
    end
    self:onViewportChanged()
    return true
end

-- Reflow scroll: bring the target line into view by scrolling exactly
-- the needed delta, not a whole page.
function RulerUI:_scrollReflow()
    local _, dy = self.ruler:pendingPanDelta(true)
    if dy and dy ~= 0 then
        self.ruler:scrollReflow(dy)
    end
    self:onViewportChanged()
    return true
end

function RulerUI:_panTowardPending(token)
    local is_cre = self.ui.rolling ~= nil
    local page_scroll = self.ui.view and self.ui.view.page_scroll
    if not is_cre and not page_scroll then
        return self:_panPaged()
    end
    if is_cre and self.ruler:creScrollPos() then
        return self:_scrollReflow()
    end
    self.ui:handleEvent(Event:new("GotoViewRel", token == "scroll_down" and 1 or -1))
    self:onViewportChanged()
    return true
end

-- Genuine page turn at semantic exhaustion. GotoPageRel is the event
-- mupdftwopage marks as a real turn (GotoRelativePage lands unmarked
-- and snaps back to the same spread side); reflow and page-scroll keep
-- GotoViewRel for their end-of-page positioning.
function RulerUI:_turnPage(sign)
    local is_cre = self.ui.rolling ~= nil
    local page_scroll = self.ui.view and self.ui.view.page_scroll
    local before = self.ruler:viewportSignature()
    trace("turn", "sign=" .. tostring(sign), "page=" .. tostring(self.ruler:currentPageNumber()))
    if is_cre or page_scroll then
        self.ui:handleEvent(Event:new("GotoViewRel", sign))
    else
        self.ui:handleEvent(Event:new("GotoPageRel", sign))
    end
    if self.ruler:viewportSignature() == before then
        -- Document boundary: nothing to turn to. Stop here, otherwise
        -- the next tap would repeat the same no-op forever.
        trace("turn no-op at boundary")
        return false
    end
    self:onViewportChanged()
    return true
end

--- Handle navigation between lines or pages, returns true if handled
---@param direction string "next" or "prev" to indicate navigation direction
---@return boolean
function RulerUI:handleLineNavigation(direction)
    local sign = direction == "next" and 1 or -1
    -- Plain if: `sign > 0 and next() or prev()` would call prev() when
    -- next() returns false (the Lua and/or idiom), reversing direction
    -- exactly at a page boundary.
    local res
    if sign > 0 then
        res = self.ruler:moveToNextLine()
    else
        res = self.ruler:moveToPreviousLine()
    end
    if res == true then
        self:updateUI()
        return true
    end
    if res == "scroll_up" or res == "scroll_down" then
        return self:_panTowardPending(res)
    end
    -- false means the document boundary (next = i+1 by construction),
    -- so the page turn here is always legitimate.
    return self:_turnPage(sign)
end

-- Ruler enabled state --
function RulerUI:setEnabled(enabled)
    if self.on_enabled_changed then
        self.on_enabled_changed(enabled)
    end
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
    local is_tap_on_ruler = ges.pos:intersectWith(self.touch_container_widget.dimen)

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
