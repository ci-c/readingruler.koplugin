-- Viewport adapter: every decision about moving the KOReader view lives
-- here, so the cursor and the flow stay free of viewport concerns.
--
--   panTo(line)     bring a target on screen: "moved" | "clamped"
--   turn(direction) change the page:       "changed" | "boundary"
--   navigate(...)   the clamped-pan policy: pan; if clamped try the
--                   following lines; only then turn the page.

local trace = require("lib/navigation/trace")

-- Required lazily: the ruler-only test harnesses do not load ui/event.
local function newEvent(name, arg)
    local Event = require("ui/event")
    return Event:new(name, arg)
end

---@class Viewport
---@field ruler Ruler
---@field ui table
---@field on_changed fun(): boolean?
local Viewport = {}
Viewport.__index = Viewport

---@param options { ruler: Ruler, ui: table, on_changed?: fun(): boolean? }
function Viewport:new(options)
    return setmetatable({
        ruler = options.ruler,
        ui = options.ui,
        on_changed = options.on_changed or function() end,
    }, Viewport)
end

-- Direction token for the legacy move* return value and GotoViewRel.
---@param ruler Ruler
---@param line? table
---@return "scroll_up"|"scroll_down"
function Viewport.tokenFor(ruler, line)
    if not line then
        return "scroll_down"
    end
    local top, left = ruler:viewportTop(), ruler:viewportLeft()
    if line.y + line.h <= top or line.x + line.w <= left then
        return "scroll_up"
    end
    return "scroll_down"
end

function Viewport:_changed()
    return self.on_changed()
end

-- Apply a pan and report whether the viewport actually moved.
-- ReaderView:PanningUpdate clamps inside page_area, so "no move" means
-- the requested shift is beyond the page edge.
function Viewport:_applyPan(dx, dy)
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

---@return "moved"|"clamped"
function Viewport:_panPaged()
    local moved = false
    for _ = 1, MAX_PAN_PASSES do
        local pan_x, pan_y = self.ruler:pendingPanDelta(true)
        if not pan_x then
            break
        end
        if self:_applyPan(pan_x, pan_y) then
            moved = true
        else
            local full_x, full_y = self.ruler:pendingPanDelta(false)
            if full_x and self:_applyPan(full_x, full_y) then
                moved = true
                break
            end
            -- The window cannot move further. Try the following lines
            -- in the same direction (51 unreachable -> 50 -> 49 ...);
            -- only when nothing is reachable may the page turn.
            local direction = self.ruler.pending and self.ruler.pending.direction
            local sign = direction == "prev" and -1 or 1
            if self.ruler:skipToReachable(sign) then
                moved = true
                break
            end
            self.ruler:clearPending()
            return "clamped"
        end
    end
    if not moved then
        -- Nothing actually panned (target already inside the window but
        -- not landable): do not claim progress the caller could trust.
        return "clamped"
    end
    self:_changed()
    return "moved"
end

-- Reflow scroll: bring the target line into view by scrolling exactly
-- the needed delta, not a whole page.
function Viewport:_scrollReflow()
    local _, dy = self.ruler:pendingPanDelta(true)
    if not dy or dy == 0 then
        return "clamped"
    end
    local before = self.ruler:creScrollPos()
    if not self.ruler:scrollReflow(dy) or self.ruler:creScrollPos() == before then
        return "clamped"
    end
    self:_changed()
    return "moved"
end

---@param line? table target line, when the caller already knows it
---@return "moved"|"clamped"|"blocked"
function Viewport:panTo(line)
    local is_cre = self.ui.rolling ~= nil
    local page_scroll = self.ui.view and self.ui.view.page_scroll
    if not is_cre and not page_scroll then
        return self:_panPaged()
    end
    if is_cre and self.ruler:creScrollPos() then
        return self:_scrollReflow()
    end
    -- CRE page mode: GotoViewRel turns the page, so from the middle of the
    -- flow it would skip lines. Only page at a flow boundary; otherwise
    -- land inside the pending column like a clamped pan.
    local direction = self.ruler.pending and self.ruler.pending.direction
    if direction and not self.ruler:isAtFlowBoundary(direction) then
        trace("pan page-mode turn blocked mid-flow")
        if self.ruler:landNearestInPendingColumn() then
            self:_changed()
            return "moved"
        end
        return "blocked"
    end
    local before = self.ruler:viewportSignature()
    local before_page = self.ruler:currentPageNumber()
    local token = Viewport.tokenFor(self.ruler, line)
    self.ui:handleEvent(newEvent("GotoViewRel", token == "scroll_down" and 1 or -1))
    local moved = self.ruler:viewportSignature() ~= before
        or self.ruler:currentPageNumber() ~= before_page
    self:_changed()
    return moved and "moved" or "clamped"
end

-- Genuine page turn at semantic exhaustion. GotoPageRel is the event
-- mupdftwopage marks as a real turn (GotoRelativePage lands unmarked
-- and snaps back to the same spread side); reflow and page-scroll keep
-- GotoViewRel for their end-of-page positioning.
---@param direction "next"|"prev"
---@return "changed"|"boundary"
function Viewport:turn(direction)
    local sign = direction == "next" and 1 or -1
    local is_cre = self.ui.rolling ~= nil
    local page_scroll = self.ui.view and self.ui.view.page_scroll
    -- Paged and CRE page mode turn a page; CRE scroll and page scroll
    -- only move the viewport.
    local is_page_turn = (not is_cre and not page_scroll)
        or (is_cre and not self.ruler:creScrollPos())
    local before_page = self.ruler:currentPageNumber()
    local before = self.ruler:viewportSignature()
    trace("turn", "sign=" .. tostring(sign), "page=" .. tostring(before_page))
    if is_cre or page_scroll then
        self.ui:handleEvent(newEvent("GotoViewRel", sign))
    else
        self.ui:handleEvent(newEvent("GotoPageRel", sign))
    end
    local page = self.ruler:currentPageNumber()
    if is_page_turn and page ~= before_page then
        self:_changed()
        return "changed"
    end
    -- No page change. At the document edge that is a legitimate no-op,
    -- but core's GotoPageRel still moves visible_area there, so the
    -- viewport signature alone would report a change and hide the edge.
    local page_count = nil
    if self.ui.document and self.ui.document.getPageCount then
        local ok, count = pcall(function()
            return self.ui.document:getPageCount()
        end)
        if ok then
            page_count = count
        end
    end
    local at_book_end = page_count ~= nil
        and page ~= nil
        and ((sign > 0 and page >= page_count) or (sign < 0 and page <= 1))
    if at_book_end and (is_page_turn or self.ruler:viewportSignature() == before) then
        -- Core emits EndOfBook itself on a forward no-op at the document
        -- end (paged, scroll and CRE page mode), so do not emit it again;
        -- ReadingRuler:onEndOfBook stops autoturn from that event.
        trace("turn no-op at book boundary")
        return "boundary"
    end
    if is_page_turn or self.ruler:viewportSignature() == before then
        -- A no-op turn mid-book is a bug, never a silent stop: surface
        -- it as a traceback instead of pretending nothing happened.
        error(
            string.format(
                "ReadingRuler: page turn made no progress (sign=%d page=%s of %s)",
                sign,
                tostring(page),
                tostring(page_count)
            )
        )
    end
    self:_changed()
    return "changed"
end

---@param line? table
---@param direction "next"|"prev"
---@return "moved"|"turned"|"boundary"
function Viewport:navigate(line, direction)
    local pan = self:panTo(line)
    if pan == "moved" then
        return "moved"
    end
    if pan == "blocked" then
        -- The page turn was refused mid-flow; do not retry it here.
        return "boundary"
    end
    if self:turn(direction) == "changed" then
        return "turned"
    end
    return "boundary"
end

return Viewport
