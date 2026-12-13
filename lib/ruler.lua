local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local logger = require("logger")
local Cursor = require("lib/navigation/cursor")
local Flow = require("lib/navigation/flow")
local Viewport = require("lib/navigation/viewport")
local trace = require("lib/navigation/trace")
local PositionStore = require("lib/position_store")

---@class Ruler
---@field settings Settings
---@field ui table
---@field view table
---@field document table
---@field cursor Cursor
---@field current_index? integer
---@field current_line? table
---@field current_column? integer
---@field current_line_y? number
---@field current_line_x? number
---@field pending? table
---@field last_page integer
---@field tap_to_move boolean
---@field line_style? string
---@field screen_width integer
---@field screen_height integer
---@field cached_texts? table
---@field cached_texts_page? string
---@field _position_store? PositionStore
local Ruler = {}

function Ruler:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self

    o.current_line_y = nil
    o.current_line_x = nil
    o.current_index = nil -- index into the canonical reading flow
    o.screen_height = Device.screen:getHeight()
    o.screen_width = Device.screen:getWidth()
    o.cached_texts = nil
    o.cached_texts_page = nil
    o.last_page = 0
    o.tap_to_move = false
    o.pending = nil
    o.cursor = Cursor:new(o)

    return o
end

-- KOReader's own Direction (bottom menu, zoom tab) has 8 variants,
-- values 7..0 in frontend/ui/data/koptoptions.lua, each combining
-- right_to_left, zoom_bottom_to_top and zoom_direction_vertical; the
-- mapping lives in ReaderZooming.zoom_direction_settings. Mirror it
-- here as fallback when the zooming module table is unreachable.
local ZOOM_DIRECTION_SETTINGS = {
    [7] = { right_to_left = false, zoom_bottom_to_top = false, zoom_direction_vertical = false },
    [6] = { right_to_left = false, zoom_bottom_to_top = false, zoom_direction_vertical = true },
    [5] = { right_to_left = false, zoom_bottom_to_top = true, zoom_direction_vertical = false },
    [4] = { right_to_left = false, zoom_bottom_to_top = true, zoom_direction_vertical = true },
    [3] = { right_to_left = true, zoom_bottom_to_top = true, zoom_direction_vertical = true },
    [2] = { right_to_left = true, zoom_bottom_to_top = true, zoom_direction_vertical = false },
    [1] = { right_to_left = true, zoom_bottom_to_top = false, zoom_direction_vertical = true },
    [0] = { right_to_left = true, zoom_bottom_to_top = false, zoom_direction_vertical = false },
}

function Ruler:directionFromZoomValue(value)
    local variants = ZOOM_DIRECTION_SETTINGS
    local zooming = self.ui and self.ui.zooming
    if zooming and zooming.zoom_direction_settings then
        variants = zooming.zoom_direction_settings
    end
    local s = variants[value] or variants[7]
    -- zoom_direction_vertical (column vs row primary) selects the
    -- viewport paging axis in KOReader; the ruler always reads text
    -- columns column-major, so only rtl and bottom-to-top apply here.
    return {
        col_reverse = s.right_to_left == true,
        page_reverse = s.right_to_left == true,
        btt = s.zoom_bottom_to_top == true,
        vertical = s.zoom_direction_vertical == true,
    }
end

-- Effective reading direction: {col_reverse, page_reverse, btt, vertical}.
-- Manual pref is "auto", a zoom_direction value 0..7, or legacy
-- "ltr"/"rtl". Auto for paged native docs follows KOReader's zoom
-- Direction (configurable.zoom_direction, else the global
-- kopt_zoom_direction, else 7); spread page order additionally
-- follows inverse_reading_order. CRE/reflow has no zoom_direction
-- option, so it keeps physical layout order flipped only by
-- inverse_reading_order.
function Ruler:readingDirection()
    local pref = self.settings and self.settings:get("direction")
    if pref == "ltr" then
        return { col_reverse = false, page_reverse = false, btt = false, vertical = true }
    end
    if pref == "rtl" then
        return { col_reverse = true, page_reverse = true, btt = false, vertical = true }
    end
    if type(pref) == "number" then
        return self:directionFromZoomValue(pref)
    end

    local is_cre = self.ui and self.ui.rolling ~= nil
    local is_reflow = self.document.configurable and self.document.configurable.text_wrap == 1
    local inverse = self.view and self.view.inverse_reading_order == true
    if not is_cre and not is_reflow then
        local value = self.document.configurable and self.document.configurable.zoom_direction
        if value == nil then
            local grs = rawget(_G, "G_reader_settings")
            if grs and grs.readSetting then
                value = grs:readSetting("kopt_zoom_direction")
            end
        end
        local direction = self:directionFromZoomValue(value or 7)
        if inverse then
            direction.page_reverse = true
        end
        return direction
    end
    return {
        col_reverse = inverse,
        page_reverse = inverse,
        btt = false,
        vertical = true,
    }
end

-- Flat navigation sequence: columns in reading order, lines top-to-bottom
-- (or bottom-to-top) inside each column. Column positions are geometric;
-- the direction axis only permutes columns and flips line order. Zoom and
-- viewport never change the sequence. Page order is explicit, never taken
-- from a cross-page selection (which does not work in PDF).
function Ruler:isWordMode()
    return self.settings and self.settings:get("unit") == "word"
end

function Ruler:flow()
    local texts = self:getTexts()
    local zoom = (self.view and self.view.state and self.view.state.zoom) or 1
    return Flow.build(texts.lines or {}, {
        page_width = self.screen_width,
        tolerance = math.max(18, 30 * zoom),
        direction = self:readingDirection(),
        word_mode = self:isWordMode(),
    })
end

function Ruler:currentLineIndex(flow)
    return self.cursor:currentIndex(flow)
end

function Ruler:runOf(flow, i)
    for ri, run in ipairs(flow.runs) do
        if i >= run.first and i <= run.last then
            return ri
        end
    end
    return 1
end

function Ruler:remapCurrent()
    self.cursor:remap()
end

function Ruler:lineOnScreen(line)
    return line ~= nil
        and line._visible ~= false
        and line.y + line.h > self:viewportTop()
        and line.y < self:viewportBottom()
        and line.x + line.w > self:viewportLeft()
        and line.x < self:viewportRight()
end

function Ruler:_setCurrentLine(i, line)
    return self.cursor:land(i, line)
end

-- Reading position persisted in the book's sidecar directory through
-- PositionStore (sync-friendly per-device text files).
function Ruler:positionStore()
    if not self._position_store then
        self._position_store = PositionStore:new(self.ui and self.ui.doc_settings)
    end
    return self._position_store
end

function Ruler:savePosition(line)
    if not line then
        return
    end
    self:positionStore():save({
        page = line._page,
        native_x = line.native_x,
        native_y = line.native_y,
        document_y = line.document_y,
    })
end

function Ruler:restorePosition()
    local saved = self:positionStore():load()
    if not saved then
        return false
    end
    local flow = self:flow()
    local reference = { _page = saved.page }
    if saved.document_y then
        -- Reflow: screen y is unstable, document y is the identity.
        reference.document_y = saved.document_y
    else
        reference.native_x = saved.native_x
        reference.native_y = saved.native_y
    end
    local index = Flow.findIndex(flow, reference)
    if not index then
        return false
    end
    return self:_setCurrentLine(index, flow.lines[index])
end

-- A page turn is legal only from a flow boundary. The UI re-checks
-- this before turning, so a false from move* can never silently mean
-- "turn the page" in the middle of a page.
function Ruler:isAtFlowBoundary(direction)
    return self.cursor:atBoundary(direction)
end

-- Identity of the current viewport (page(s), zoom, fragment, CRE pos).
-- Used for the getTexts cache key and to deduplicate viewport-change
-- handling when several events fire for one shift.
function Ruler:viewportSignature()
    local state = self.view and self.view.state or {}
    local va = self.view and self.view.visible_area or {}
    local pages = ""
    if self.view and self.view.getCurrentPageList then
        local list = self.view:getCurrentPageList()
        if list then
            pages = table.concat(list, ",")
        end
    end
    local pos = ""
    if self.document and self.document.getCurrentPos then
        local ok, p = pcall(function()
            return self.document:getCurrentPos()
        end)
        if ok then
            pos = tostring(p)
        end
    end
    return table.concat({
        pages,
        tostring(state.page),
        tostring(state.zoom),
        tostring(state.rotation),
        tostring(va.x),
        tostring(va.y),
        tostring(va.w),
        tostring(va.h),
        tostring(state.offset and state.offset.x),
        tostring(state.offset and state.offset.y),
        pos,
        tostring(self.view and self.view.page_states and #self.view.page_states),
        tostring(self.screen_width),
        tostring(self.screen_height),
    }, "|")
end

function Ruler:updateScreenSize()
    self.screen_width = Device.screen:getWidth()
    self.screen_height = Device.screen:getHeight()
end

-- Usable viewport edges in screen space. Transformed lines live in
-- [offset, offset + visible_area) on screen: paging reserves the
-- footer strip (visible_area shorter than the screen), and a fitted
-- page is centred by offset, so both edges need the offset term —
-- va.h alone strands bottom lines on fit-page layouts. Scroll mode
-- stacks page_states over the full screen, and rolling uses the full
-- dimen; both keep the physical screen edges.
function Ruler:viewportLeft()
    if self.view and self.view.page_scroll then
        return 0
    end
    local off = self.view and self.view.state and self.view.state.offset
    return off and off.x or 0
end

function Ruler:viewportTop()
    if self.view and self.view.page_scroll then
        return 0
    end
    local off = self.view and self.view.state and self.view.state.offset
    return off and off.y or 0
end

function Ruler:viewportBottom()
    if self.view and self.view.page_scroll then
        return self.screen_height
    end
    local va = self.view and self.view.visible_area
    if va and va.h and va.h > 0 then
        return self:viewportTop() + va.h
    end
    return self.screen_height
end

function Ruler:viewportRight()
    if self.view and self.view.page_scroll then
        return self.screen_width
    end
    local va = self.view and self.view.visible_area
    if va and va.w and va.w > 0 then
        return self:viewportLeft() + va.w
    end
    return self.screen_width
end

function Ruler:clearPending()
    self.cursor:clear()
end

function Ruler:resolvePending()
    return self.cursor:resolve() == "landed"
end

function Ruler:landNearestInPendingColumn()
    return self.cursor:landNearestInPendingColumn()
end

-- Exact intrapage pan delta for ReaderView:PanningUpdate. The target is
-- a line in the flow; the delta is the minimal screen translation that
-- brings it into [offset, offset + visible_area]. dx is zero whenever
-- the target column is already in the horizontal window, so ordinary
-- down-to-top column resets never jerk the view sideways. If the target
-- is outside both axes, vertical_first performs the down-to-top step
-- first and the caller asks again for the horizontal shift.
function Ruler:pendingPanDelta(vertical_first)
    if not self.pending then
        return nil
    end
    local flow = self:flow()
    local _, line = self.cursor:findTarget(flow, self.pending)
    if not line then
        self.cursor:clear()
        return nil
    end
    local dx, dy = 0, 0
    local top, left = self:viewportTop(), self:viewportLeft()
    local bottom, right = self:viewportBottom(), self:viewportRight()
    -- Align in the direction of travel, mirroring normal paging:
    -- forward brings the target to the leading edge (top/left) so the
    -- following lines are visible; backward brings it to the trailing
    -- edge (bottom/right) so the preceding lines are.
    local backward = self.pending.direction == "prev"
    if line.y + line.h <= top or line.y >= bottom then
        dy = backward and ((line.y + line.h) - bottom) or (line.y - top)
    end
    if line.x + line.w <= left or line.x >= right then
        dx = backward and ((line.x + line.w) - right) or (line.x - left)
    end
    trace(
        "pan",
        "dx=" .. tostring(dx),
        "dy=" .. tostring(dy),
        "vf=" .. tostring(vertical_first),
        "target=" .. tostring(line.x) .. "," .. tostring(line.y)
    )
    if dx == 0 and dy == 0 then
        return nil
    end
    if vertical_first and dy ~= 0 and dx ~= 0 then
        return 0, dy
    end
    return dx, dy
end

function Ruler:currentPageNumber()
    return (self.document.getCurrentPage and self.document:getCurrentPage())
        or (self.view and self.view.state and self.view.state.page)
end

-- CRE scroll position, nil in CRE page mode (where navigation is
-- page-like and screen coordinates are stable within a page).
function Ruler:creScrollPos()
    local rolling = self.ui and self.ui.rolling
    if not rolling then
        return nil
    end
    local view_mode = rolling.view and rolling.view.view_mode
    if view_mode == "page" then
        return nil
    end
    return rolling.current_pos
end

-- Scroll the reflow view by an exact pixel delta. _gotoPos is the same
-- primitive core's GotoViewRel uses in scroll mode; there is no public
-- event for a partial scroll.
function Ruler:scrollReflow(delta)
    local rolling = self.ui and self.ui.rolling
    if not rolling or not rolling._gotoPos then
        return false
    end
    local pos = rolling.current_pos
    if pos == nil then
        return false
    end
    rolling:_gotoPos(pos + delta)
    return true
end

function Ruler:getCurrentPageArea()
    local page = self:currentPageNumber()
    if self.view and self.view.getScreenPageArea and page then
        return self.view:getScreenPageArea(page)
    end
    return nil
end

-- Whether a line can be brought into the viewport, either because it is
-- visible already or because the view still has room to pan toward it
-- inside page_area. This is the reachability test page turns depend on.
function Ruler:canPanTo(line)
    if self:lineOnScreen(line) then
        return true
    end
    local view = self.view
    local visible_area = view and view.visible_area
    local page_area = view and view.page_area
    if not visible_area or not page_area then
        return true
    end

    local top, left = self:viewportTop(), self:viewportLeft()
    local can_move_up = visible_area.y > page_area.y
    local can_move_down = visible_area.y + visible_area.h < page_area.y + page_area.h
    local can_move_left = visible_area.x > page_area.x
    local can_move_right = visible_area.x + visible_area.w < page_area.x + page_area.w

    if line.y + line.h <= top and not can_move_up then
        return false
    end
    if line.y >= self:viewportBottom() and not can_move_down then
        return false
    end
    if line.x + line.w <= left and not can_move_left then
        return false
    end
    if line.x >= self:viewportRight() and not can_move_right then
        return false
    end
    return true
end

-- Nearest line of one run that is visible right now: nearest to
-- target_y when given (CRE keeps the same screen height), otherwise the
-- first one outward from the anchor index.
function Ruler:_nearestVisible(flow, run, anchor_index, target_y)
    if target_y then
        local nearest_index, nearest_distance
        for index = run.first, run.last do
            local line = flow.lines[index]
            if self:lineOnScreen(line) then
                local distance = math.abs(line.y + line.h - target_y)
                if not nearest_distance or distance < nearest_distance then
                    nearest_index, nearest_distance = index, distance
                end
            end
        end
        return nearest_index, nearest_index and flow.lines[nearest_index]
    end
    local max_distance = math.max(anchor_index - run.first, run.last - anchor_index)
    for distance = 1, max_distance do
        for _, index in ipairs({ anchor_index + distance, anchor_index - distance }) do
            if
                index >= run.first
                and index <= run.last
                and self:lineOnScreen(flow.lines[index])
            then
                return index, flow.lines[index]
            end
        end
    end
    return nil, nil
end

-- Re-place the ruler after a viewport shift that kept the page: stay on
-- the anchored line at its new screen position. A pending pan target
-- resolves first. When the anchor is off-screen, move to the nearest
-- visible line of its run. In CRE page mode the anchor is screen-space
-- and unstable, so the same screen height is kept instead.
function Ruler:restoreAnchor()
    local flow = self:flow()
    if #flow.lines < 1 then
        return false
    end

    -- A pending pan target owns the ruler until it lands or is cleared.
    -- Falling through to the nearest-visible fallback here moves the
    -- ruler to another line and clears the pending, which the next taps
    -- walk back and repeat forever (proven on real Guyton boxes).
    -- Normalise first: after a unit or flow change a pending from the
    -- old sequence is stale and must be dropped before it is resolved.
    self.cursor:normalize(flow)
    if self.pending then
        if self:resolvePending() then
            return true
        end
        if self.pending then
            return false
        end
    end

    local i = self:currentLineIndex(flow)
    local line = flow.lines[i]
    if line and self:lineOnScreen(line) then
        return self:_setCurrentLine(i, line)
    end

    local is_cre = self.ui and self.ui.rolling ~= nil
    local is_reflow = self.document.configurable and self.document.configurable.text_wrap == 1
    local target_y = (is_cre or is_reflow) and self.current_line_y or nil
    local j, near = self:_nearestVisible(flow, flow.runs[self:runOf(flow, i)], i, target_y)
    if not j then
        -- The whole current run left the viewport (external pan or
        -- zoom shift): follow it instead of leaving a stale ruler.
        j, near = self:_nearestVisible(flow, { first = 1, last = #flow.lines }, i, target_y)
    end
    if j then
        return self:_setCurrentLine(j, near)
    end
    return false
end

function Ruler:setInitialPositionOnPage(new_page)
    local flow = self:flow()
    if #flow.lines < 1 then
        logger.error("No text boxes found on page " .. tostring(new_page))
        return
    end

    -- Same page (fragment/zoom shift or duplicate PageUpdate): keep
    -- the line identity via the flow anchor.
    if new_page == self.last_page then
        self:restoreAnchor()
        return
    end

    -- A real page change supersedes an in-flight pan.
    self.cursor:clear()

    -- Land on the first (forward) or last (backward) line that is
    -- actually on screen: a page restored at the top must not park the
    -- ruler off-screen at the page bottom.
    local backward = new_page < self.last_page
    local i
    if backward then
        i = #flow.lines
        for j = #flow.lines, 1, -1 do
            if self:lineOnScreen(flow.lines[j]) then
                i = j
                break
            end
        end
    else
        i = 1
        for j = 1, #flow.lines do
            if self:lineOnScreen(flow.lines[j]) then
                i = j
                break
            end
        end
    end
    self:_setCurrentLine(i, flow.lines[i])
    self.last_page = new_page
end

-- One line step, shared by both directions. The reflow edge scroll is a
-- viewport operation: extend the visible sequence by one line, then let
-- the cursor make the actual step.
function Ruler:_step(sign)
    local flow = self:flow()
    if #flow.lines < 1 then
        return false
    end
    local target_index = self:currentLineIndex(flow) + sign
    if not flow.lines[target_index] and self:creScrollPos() then
        -- Reflow scrolls: the sequence covers the visible screen only,
        -- so its edge is not the document edge. Scroll one line and
        -- continue in the rebuilt sequence.
        local height = (self.current_line and self.current_line.h) or 20
        local before = self:creScrollPos()
        self:scrollReflow(sign * math.max(height, 10) * 1.5)
        if self:creScrollPos() == before then
            return false
        end
    end
    local outcome, line = self.cursor:step(sign > 0 and "next" or "prev")
    if outcome == "landed" then
        return true
    end
    if outcome == "needs_pan" then
        return Viewport.tokenFor(self, line), line
    end
    return false
end

function Ruler:moveToNextLine()
    return self:_step(1)
end
function Ruler:moveToPreviousLine()
    return self:_step(-1)
end

function Ruler:skipToReachable(sign)
    return self.cursor:skipToReachable(sign)
end

function Ruler:moveToNearestLine(y, x)
    local flow = self:flow()
    if #flow.lines < 1 then
        return false
    end
    local nearest_index, nearest_distance = nil, math.huge
    for index, line in ipairs(flow.lines) do
        local horizontal_distance = x and math.abs((line.x + line.w / 2) - x) or 0
        local distance = math.abs(line.y + line.h - y) + horizontal_distance * 0.5
        if distance < nearest_distance then
            nearest_index, nearest_distance = index, distance
        end
    end
    if nearest_index then
        return self:_setCurrentLine(nearest_index, flow.lines[nearest_index])
    end
    return false
end

function Ruler:move(x, y)
    self.current_line_y = y
    self.current_line_x = x
end

-- Full-page native line rects straight from the document's own text
-- boxes (the same source KOReader text selection uses). The
-- alternative, one getTextFromPositions query over the whole page,
-- is range-truncated by core between the words nearest the query
-- corners: in stext order headers/footers/figures sit anywhere, so
-- whole blocks after the stop word silently vanish (measured on
-- Guyton: most pages lose most lines). Fresh rect tables are built
-- because the document's cached line tables must not be mutated.
local function nativeLineRects(ruler, pg)
    local doc = ruler.document
    local lines = nil
    if doc.getPageTextBoxes then
        local ok, l = pcall(function()
            return doc:getPageTextBoxes(pg)
        end)
        if ok and l and #l > 1 then
            lines = l
        end
    end
    if not lines and doc.koptinterface and doc.koptinterface.getTextBoxes then
        local ok, l = pcall(function()
            return doc.koptinterface:getTextBoxes(doc, pg)
        end)
        if ok and l and #l > 1 then
            lines = l
        end
    end
    if not lines then
        return nil
    end
    local rects = {}
    for _, source_line in ipairs(lines) do
        if
            source_line.x0
            and source_line.y0
            and source_line.x1
            and source_line.y1
            and source_line.x1 > source_line.x0
            and source_line.y1 > source_line.y0
        then
            local words = {}
            for _, source_word in ipairs(source_line) do
                if source_word.x0 and source_word.x1 and source_word.x1 > source_word.x0 then
                    words[#words + 1] = {
                        text = source_word.word,
                        x = source_word.x0,
                        y = source_word.y0 or source_line.y0,
                        w = source_word.x1 - source_word.x0,
                        h = (source_word.y1 or source_line.y1) - (source_word.y0 or source_line.y0),
                    }
                end
            end
            rects[#rects + 1] = {
                x = source_line.x0,
                y = source_line.y0,
                w = source_line.x1 - source_line.x0,
                h = source_line.y1 - source_line.y0,
                words = words,
            }
        end
    end
    if #rects == 0 then
        return nil
    end
    return rects
end

-- Get the textboxes (dimen) of texts on the current page
---@param ignore_cache? boolean
---@return table
function Ruler:getTexts(ignore_cache)
    local page = (self.document.getCurrentPage and self.document:getCurrentPage())
        or (self.view and self.view.state and self.view.state.page)
    if not page then
        return { lines = {} }
    end

    -- All pages of the current spread (one page normally, two with
    -- MuPDFTwoPages). view:getCurrentPageList is patched by that plugin
    -- to return the pair; core returns the single visible page list.
    local pages = { page }
    if self.view and self.view.getCurrentPageList then
        local list = self.view:getCurrentPageList()
        if list and #list > 0 then
            pages = list
        end
    end

    local first_area = self:getCurrentPageArea()
    local cache_key = self:viewportSignature()
        .. "|"
        .. table.concat({
            tostring(first_area and first_area.x or 0),
            tostring(first_area and first_area.y or 0),
            tostring(first_area and first_area.w or 0),
            tostring(first_area and first_area.h or 0),
        }, "|")

    if not ignore_cache and self.cached_texts and self.cached_texts_page == cache_key then
        return self.cached_texts
    end

    -- Paged lines come back in page space; convert to screen space
    -- (transform is identity for rolling docs and accounts for the
    -- two-page seam when MuPDFTwoPages patches it). Reflowed paged
    -- boxes are already screen-space, so skip the transform there.
    local is_reflow = self.document.configurable and self.document.configurable.text_wrap == 1
    local is_cre = self.ui and self.ui.rolling ~= nil
    local all_lines = {}
    for _, pg in ipairs(pages) do
        local area = pg == page and first_area
            or (self.view and self.view.getScreenPageArea and self.view:getScreenPageArea(pg))
        local page_width = area and area.w or self.screen_width
        local page_height = area and area.h or self.screen_height
        local texts
        local native_rects = nil
        if not is_cre and not is_reflow then
            native_rects = nativeLineRects(self, pg)
        end
        if native_rects then
            texts = { lines = native_rects }
        else
            local qx0, qy0, qx1, qy1
            if is_cre or is_reflow then
                qx0, qy0, qx1, qy1 = 0, 0, page_width, page_height
            else
                -- native paged fallback (no direct text boxes, e.g.
                -- OCR scans): query in native page points over the
                -- full page. Subject to core's corner-range
                -- truncation; direct text boxes above are preferred.
                local dims = nil
                if self.document.getNativePageDimensions then
                    local ok, d = pcall(function()
                        return self.document:getNativePageDimensions(pg)
                    end)
                    if ok then
                        dims = d
                    end
                end
                qx0, qy0 = 0, 0
                qx1 = dims and dims.w or page_width
                qy1 = dims and dims.h or page_height
            end
            -- Core returns { sboxes = ... }; normalise to our own shape.
            local result = self.ui.document:getTextFromPositions(
                { x = qx0, y = qy0, page = pg },
                { x = qx1, y = qy1 },
                true
            )
            texts = { lines = result and result.sboxes or {} }
        end
        local page_start = #all_lines + 1
        -- The wide-box filter compares a line against the PAGE width,
        -- not the viewport: with fit-width/fit-height the visible_area
        -- is narrower than the page and a normal column line would be
        -- treated as a full-width header and dropped.
        local span_w = page_width
        local zoom = (self.view and self.view.state and self.view.state.zoom) or 1
        if not is_reflow and self.document.getNativePageDimensions then
            local ok, dims = pcall(function()
                return self.document:getNativePageDimensions(pg)
            end)
            if ok and dims and dims.w and dims.w > 0 then
                span_w = dims.w * zoom
            end
        end
        -- Fallback geometry for lines outside the visible fragment,
        -- where pageToScreenTransform returns nil. Computed once per
        -- page; mirrors MuPDFTwoPages' _mupdftwopagePageRectToScreen
        -- (without its intersect test) and core scroll mode's
        -- per-page_state getScrollPageRect.
        local fallback = nil
        if not is_reflow and self.view and self.view.state then
            local doc = self.document
            if doc._mupdftwopageLayout and doc._mupdftwopagePair then
                local ok_pair, pair = pcall(function()
                    return doc:_mupdftwopagePair(pg)
                end)
                if ok_pair and pair then
                    local ok_layout, layout = pcall(function()
                        return doc:_mupdftwopageLayout(pair)
                    end)
                    if ok_layout and layout and layout.left and layout.right then
                        local side, origin
                        if pg == layout.left.page then
                            side, origin = layout.left, 0
                        elseif pg == layout.right.page then
                            side = layout.right
                            origin = layout.left.box.w * zoom * layout.left.scale
                        end
                        if side then
                            fallback = { kind = "twopage", side = side, origin = origin }
                        end
                    end
                end
            elseif self.view.page_scroll and self.view.page_states then
                local gap = self.view.page_gap and self.view.page_gap.height or 0
                local cum_y = 0
                for _, st in ipairs(self.view.page_states) do
                    if pg == st.page and st.offset and st.visible_area then
                        fallback = {
                            kind = "scroll",
                            zoom = st.zoom,
                            offset = st.offset,
                            va = st.visible_area,
                            cum_y = cum_y,
                        }
                        break
                    end
                    cum_y = cum_y + st.visible_area.h + gap
                end
            end
        end
        if texts and texts.lines then
            for _, line in ipairs(texts.lines) do
                line._page = pg
                line._page_width = span_w
                line.native_x, line.native_y = line.x, line.y
                line.native_width, line.native_height = line.w, line.h
                line._visible = true
                if is_cre then
                    -- Reflow scrolls, so screen y is not an identity.
                    -- Document-space y is: it survives every scroll.
                    local pos = self:creScrollPos()
                    if pos then
                        line.document_y = line.native_y + pos
                    end
                end
                if self.view and self.view.pageToScreenTransform and not is_reflow then
                    local r = self.view:pageToScreenTransform(pg, line)
                    if r and r.x then
                        line.x, line.y, line.w, line.h = r.x, r.y, r.w, r.h
                        -- Words go through the same transform as their
                        -- line, so word mode geometry matches selection.
                        if line.words then
                            local screen_words = {}
                            for _, word in ipairs(line.words) do
                                local word_rect = self.view:pageToScreenTransform(pg, word)
                                if word_rect and word_rect.x then
                                    screen_words[#screen_words + 1] = {
                                        text = word.text,
                                        x = word_rect.x,
                                        y = word_rect.y,
                                        w = word_rect.w,
                                        h = word_rect.h,
                                        native_x = word.x,
                                        native_y = word.y,
                                        native_width = word.w,
                                        native_height = word.h,
                                    }
                                end
                            end
                            line.words = screen_words
                        end
                    else
                        -- Outside the visible fragment: transform is
                        -- nil. Compute the screen rect from the
                        -- per-page fallback so the line keeps a correct
                        -- off-screen position for navigation ordering;
                        -- _visible marks it as not landable until its
                        -- fragment shows.
                        line._visible = false
                        local off = self.view.state.offset or { x = 0, y = 0 }
                        local va = self.view.visible_area or { x = 0, y = 0 }
                        if fallback and fallback.kind == "twopage" then
                            local side = fallback.side
                            local side_zoom = (self.view.state.zoom or 1) * side.scale
                            local trans_x = fallback.origin + (line.x - side.box.x) * side_zoom
                            local trans_y = (line.y - side.box.y) * side_zoom
                            line.x = off.x + trans_x - va.x
                            line.y = off.y + trans_y - va.y
                            line.w = line.w * side_zoom
                            line.h = line.h * side_zoom
                        elseif fallback and fallback.kind == "scroll" then
                            local fz = fallback.zoom
                            line.x = fallback.offset.x + line.x * fz - fallback.va.x
                            line.y = fallback.cum_y
                                + fallback.offset.y
                                + line.y * fz
                                - fallback.va.y
                            line.w = line.w * fz
                            line.h = line.h * fz
                        else
                            line.x = off.x + line.x * zoom - va.x
                            line.y = off.y + line.y * zoom - va.y
                            line.w = line.w * zoom
                            line.h = line.h * zoom
                        end
                    end
                end
                all_lines[#all_lines + 1] = line
            end
        end
        -- The corner-query fallback can return decoration boxes (rules,
        -- thin artifacts) that selection would never land on; drop them
        -- by native height against the page median. The direct text-box
        -- path returns real text lines only, so nothing is filtered
        -- there: a small-font footnote must stay readable.
        if not native_rects then
            local line_heights = {}
            for i = page_start, #all_lines do
                local native_height = all_lines[i].native_height
                if native_height and native_height > 0 then
                    line_heights[#line_heights + 1] = native_height
                end
            end
            local minimum_height = 0
            if #line_heights > 0 then
                table.sort(line_heights)
                minimum_height = line_heights[math.max(1, math.ceil(#line_heights * 0.5))] * 0.4
            end
            local kept = {}
            for i = page_start, #all_lines do
                local height = all_lines[i].native_height or all_lines[i].h or 0
                if height >= minimum_height then
                    kept[#kept + 1] = all_lines[i]
                end
            end
            for i = #all_lines, page_start, -1 do
                all_lines[i] = nil
            end
            for _, line in ipairs(kept) do
                all_lines[#all_lines + 1] = line
            end
        end
    end

    local result = { lines = all_lines }
    self.cached_texts = result
    self.cached_texts_page = cache_key

    return result
end

-- Get ruler properties and geometry --
function Ruler:getRulerProperties()
    return {
        thickness = self.settings:get("line_thickness"),
        style = self.line_style,
        drawer = self.settings:get("drawer") or "underscore",
        intensity = self.settings:get("line_intensity"),
        color = Blitbuffer.gray(self.settings:get("line_intensity")),
    }
end

-- Geometry of the ruler for the current unit: a bounding box plus the
-- segments to paint. Line mode underlines the whole column; word mode
-- underlines the word, with one segment per line part of a hyphenated
-- word, so it is underlined completely.
function Ruler:getRulerGeometry()
    local flow = self:flow()
    local index = self:currentLineIndex(flow)
    local unit = flow.lines[index]
    local segments = {}
    if unit and flow.word_mode then
        for _, segment in ipairs(unit.segments or {}) do
            segments[#segments + 1] = segment
        end
    elseif unit then
        local run = flow.runs[self:runOf(flow, index)]
        local left = run and run.x0 or unit.x
        local right = run and (run.median_right or run.x1) or (unit.x + unit.w)
        segments[1] = { x = left, y = unit.y, w = math.max(1, right - left), h = unit.h }
    end
    if #segments == 0 then
        return { x = 0, y = self.current_line_y, w = 0, h = 0, segments = {} }
    end
    local x0, y0, x1, y1 = math.huge, math.huge, 0, 0
    for _, segment in ipairs(segments) do
        x0 = math.min(x0, segment.x)
        y0 = math.min(y0, segment.y)
        x1 = math.max(x1, segment.x + segment.w)
        y1 = math.max(y1, segment.y + segment.h)
    end
    return { x = x0, y = y0, w = x1 - x0, h = y1 - y0, segments = segments }
end

-- Tap to move mode handling --
function Ruler:isTapToMoveMode()
    return self.tap_to_move
end

function Ruler:enterTapToMoveMode()
    self.tap_to_move = true
    self.line_style = "dashed"
end

function Ruler:exitTapToMoveMode()
    self.tap_to_move = false
    self.line_style = "solid"
end

return Ruler
