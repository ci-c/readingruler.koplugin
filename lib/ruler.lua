local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local logger = require("logger")
local PositionStore = require("lib/position_store")

local Ruler = {}

-- Unconditional debug line (logger.dbg is a noop at the default info
-- level). Writes to stdout, which KOReader redirects into its log.
local function trace(...)
    if logger.LvDEBUG then
        logger.LvDEBUG("ReadingRuler", ...)
    end
end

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

    return o
end

-- COLUMN POSITIONS come from geometry, not from the document text flow.
-- In Guyton the stext order is unreliable at column boundaries and
-- selection never crosses PDF pages, so neither column bounds nor page
-- order may be derived from it. The flow index is kept only as a
-- tie-breaker for lines sharing a y inside one column.
--
-- What IS invariant by construction:
--   * every non-header line is assigned to exactly one column;
--   * navigation is an index into a flat sequence built from those
--     columns, so no line can be skipped;
--   * a page turn is reachable only from index 1 or #flow;
--   * the down-to-top column reset is just the next sequence entry.
local function medianOf(values)
    table.sort(values)
    return values[math.max(1, math.ceil(#values * 0.5))]
end

-- Median left edge is the column's text margin (robust against stray
-- boxes starting left of it); the 90th percentile right edge is its
-- border, the median right edge its typical line end. The native copies
-- identify the column across zoom and pan.
local function columnBounds(column)
    local left_edges, right_edges, native_lefts, native_rights = {}, {}, {}, {}
    for _, line in ipairs(column.lines) do
        left_edges[#left_edges + 1] = line.x
        right_edges[#right_edges + 1] = line.x + line.w
        if line.native_x ~= nil then
            native_lefts[#native_lefts + 1] = line.native_x
            native_rights[#native_rights + 1] = line.native_x + (line.native_width or line.w)
        end
    end
    column.x0 = medianOf(left_edges)
    column.x1 = right_edges[math.max(1, math.ceil(#right_edges * 0.9))]
    column.median_right = medianOf(right_edges)
    if #native_lefts > 0 then
        column.native_left = medianOf(native_lefts)
        column.native_right = native_rights[math.max(1, math.ceil(#native_rights * 0.9))]
    end
end

-- Group screen-space line boxes into columns by left edge.
--
-- Column positions are geometric, never taken from the document text
-- order: in Guyton the text-stream order disagrees with the visual
-- column order at boundaries, and selection does not cross PDF pages.
-- The text-stream index is kept only to break ties between lines that
-- share a y inside one column.
--
-- Coverage invariant by construction: every input line is partitioned
-- into exactly one column. Full-width lines (headers, captions) are
-- excluded from *clustering* only - they would bridge columns - but the
-- partition considers all lines, so no readable block can be lost.
local function detectColumns(line_boxes, page_width, tolerance)
    local lines = {}
    for text_index, line in ipairs(line_boxes or {}) do
        line._text_index = text_index
        lines[#lines + 1] = line
    end
    local clusterable = {}
    for _, line in ipairs(lines) do
        if line.w < (line._page_width or page_width) * 0.9 then
            clusterable[#clusterable + 1] = line
        end
    end
    table.sort(clusterable, function(left, right)
        if left.x ~= right.x then
            return left.x < right.x
        end
        return left.y < right.y
    end)

    -- Pass 1: cluster by left edge (a text column shares a left margin).
    local clusters = {}
    for _, line in ipairs(clusterable) do
        local nearest, nearest_distance = nil, math.huge
        for _, cluster in ipairs(clusters) do
            if cluster._page == line._page then
                local distance = math.abs(line.x - cluster.x0)
                if distance <= tolerance and distance < nearest_distance then
                    nearest, nearest_distance = cluster, distance
                end
            end
        end
        if nearest then
            nearest.lines[#nearest.lines + 1] = line
        else
            clusters[#clusters + 1] = {
                x0 = line.x,
                x1 = line.x + line.w,
                _page = line._page,
                lines = { line },
            }
        end
    end
    for _, cluster in ipairs(clusters) do
        columnBounds(cluster)
    end

    -- A cluster is a real column by size OR by resemblance to the
    -- largest one. Resemblance keeps a 1-2 line final column (chapter
    -- end) - the case that used to be dropped and produced "stuck at
    -- the bottom of column 1" - while figure labels and margin notes
    -- with small width/height do not resemble body text and stay out.
    local reference = clusters[1]
    for _, cluster in ipairs(clusters) do
        if reference == nil or #cluster.lines > #reference.lines then
            reference = cluster
        end
    end
    local reference_width, reference_height = 1, 0
    if reference then
        local widths, heights = {}, {}
        for _, line in ipairs(reference.lines) do
            widths[#widths + 1] = line.w
            heights[#heights + 1] = line.native_height or line.h
        end
        reference_width = medianOf(widths)
        reference_height = medianOf(heights)
    end

    local max_line_count = 0
    for _, cluster in ipairs(clusters) do
        max_line_count = math.max(max_line_count, #cluster.lines)
    end
    local plausible = {}
    for _, cluster in ipairs(clusters) do
        local is_substantial = #cluster.lines >= math.max(1, math.floor(max_line_count * 0.15))
        local resembles_reference = false
        if not is_substantial then
            local widths, heights = {}, {}
            for _, line in ipairs(cluster.lines) do
                widths[#widths + 1] = line.w
                heights[#heights + 1] = line.native_height or line.h
            end
            resembles_reference = medianOf(widths) >= 0.5 * reference_width
                and medianOf(heights) >= 0.7 * reference_height
        end
        if is_substantial or resembles_reference then
            plausible[#plausible + 1] = cluster
        end
    end

    -- Largest first; a cluster overlapping an accepted one (paragraph
    -- indent inside the real column) is folded in by the partition.
    table.sort(plausible, function(left, right)
        return #left.lines > #right.lines
    end)
    local accepted = {}
    for _, cluster in ipairs(plausible) do
        local overlaps = false
        for _, accepted_column in ipairs(accepted) do
            if accepted_column._page == cluster._page then
                local overlap = math.min(accepted_column.median_right, cluster.median_right)
                    - math.max(accepted_column.x0, cluster.x0)
                if overlap > tolerance then
                    overlaps = true
                    break
                end
            end
        end
        if not overlaps then
            accepted[#accepted + 1] = cluster
        end
    end
    if #accepted == 0 then
        accepted = clusters
    end

    -- Partition: every line goes to its nearest accepted column. When a
    -- page has no accepted column at all (all its lines are full-width),
    -- a column is created for it on the spot, so assignment can never
    -- fail and no line can be lost.
    local columns = {}
    for _, accepted_column in ipairs(accepted) do
        columns[#columns + 1] = {
            x0 = accepted_column.x0,
            x1 = accepted_column.x1,
            median_right = accepted_column.median_right,
            native_left = accepted_column.native_left,
            _page = accepted_column._page,
            lines = {},
        }
    end
    for _, line in ipairs(lines) do
        local nearest_index, nearest_distance = nil, math.huge
        for index, column in ipairs(columns) do
            if column._page == line._page then
                local center = line.x + line.w / 2
                local distance = 0
                if center < column.x0 - tolerance then
                    distance = column.x0 - center
                elseif center > column.median_right + tolerance then
                    distance = center - column.median_right
                end
                if distance < nearest_distance then
                    nearest_index, nearest_distance = index, distance
                end
            end
        end
        if not nearest_index then
            columns[#columns + 1] = {
                x0 = line.x,
                x1 = line.x + line.w,
                median_right = line.x + line.w,
                _page = line._page,
                lines = {},
            }
            nearest_index = #columns
        end
        columns[nearest_index].lines[#columns[nearest_index].lines + 1] = line
    end

    local result = {}
    for _, column in ipairs(columns) do
        if #column.lines > 0 then
            table.sort(column.lines, function(left, right)
                if left.y ~= right.y then
                    return left.y < right.y
                end
                return (left._text_index or 0) < (right._text_index or 0)
            end)
            columnBounds(column)
            result[#result + 1] = column
        end
    end
    table.sort(result, function(left, right)
        local left_page, right_page = left._page or 0, right._page or 0
        if left_page ~= right_page then
            return left_page < right_page
        end
        return left.x0 < right.x0
    end)
    return result
end

-- Reading order of columns: page-major, left to right, optionally
-- mirrored (right-to-left columns within a page, reversed page order
-- across a spread). A permutation only: the column count is unchanged.
local function orderColumns(columns, direction)
    local page_groups, group_start = {}, 1
    for index = 2, #columns + 1 do
        if index > #columns or columns[index]._page ~= columns[group_start]._page then
            page_groups[#page_groups + 1] = { group_start, index - 1 }
            group_start = index
        end
    end

    local ordered = {}
    local first_group, last_group, group_step = 1, #page_groups, 1
    if direction.page_reverse then
        first_group, last_group, group_step = #page_groups, 1, -1
    end
    for group_index = first_group, last_group, group_step do
        local group = page_groups[group_index]
        local page_columns = {}
        for index = group[1], group[2] do
            page_columns[#page_columns + 1] = columns[index]
        end
        if direction.col_reverse then
            local reversed = {}
            for index = #page_columns, 1, -1 do
                reversed[#reversed + 1] = page_columns[index]
            end
            page_columns = reversed
        end
        for _, column in ipairs(page_columns) do
            ordered[#ordered + 1] = column
        end
    end
    return ordered
end

-- Locate a line in the flow. Identity is the table itself first, then
-- the native (page, native_x, native_y) anchor that survives zoom and
-- pan; screen coordinates never take part, so a pan cannot teleport the
-- ruler to a different column at the same screen y.
local function findFlowIndex(flow, reference_line, hint_index)
    if not reference_line then
        return nil
    end
    if hint_index and flow.lines[hint_index] == reference_line then
        return hint_index
    end
    for index, line in ipairs(flow.lines) do
        if line == reference_line then
            return index
        end
    end
    -- Reflow: screen y shifts with every scroll, so identity is the
    -- document-space y (screen y + scroll position).
    if reference_line.document_y ~= nil then
        for index, line in ipairs(flow.lines) do
            if
                line.document_y ~= nil
                and math.abs(line.document_y - reference_line.document_y) <= 3
            then
                return index
            end
        end
    end
    if reference_line.native_y ~= nil then
        for index, line in ipairs(flow.lines) do
            if
                line._page == reference_line._page
                and line.native_y == reference_line.native_y
                and math.abs((line.native_x or 0) - (reference_line.native_x or 0)) <= 2
            then
                return index
            end
        end
    end
    return nil
end

local function clearPending(ruler)
    ruler.pending = nil
end

-- A pending target is a line chosen by index, identified again after a
-- pan by native anchor (zoom/pan proof), else by column key, else by
-- index.
local function setPending(ruler, index, line, direction)
    local flow = ruler:flow()
    local run = flow.runs[ruler:runOf(flow, index)]
    ruler.pending = {
        index = index,
        direction = direction,
        page = line._page,
        column_left = run and run.x0 or line.x,
        native_left = run and run.native_left or line.native_x,
        column_tolerance = 60,
        at_column_end = direction == "prev",
        line = {
            _page = line._page,
            native_x = line.native_x,
            native_y = line.native_y,
            document_y = line.document_y,
        },
    }
end

local function findPendingTarget(flow, pending_target)
    if not pending_target then
        return nil, nil
    end

    if pending_target.line then
        local index = findFlowIndex(flow, pending_target.line)
        if index then
            return index, flow.lines[index]
        end
    end

    for _, run in ipairs(flow.runs) do
        local matches_native = pending_target.native_left ~= nil
            and run.native_left ~= nil
            and math.abs(run.native_left - pending_target.native_left)
                <= pending_target.column_tolerance
        local matches_screen = pending_target.column_left ~= nil
            and math.abs((run.x0 or 0) - pending_target.column_left) <= 60
        if run._page == pending_target.page and (matches_native or matches_screen) then
            local index = pending_target.at_column_end and run.last or run.first
            return index, flow.lines[index]
        end
    end

    local line = pending_target.index and flow.lines[pending_target.index]
    if line then
        return pending_target.index, line
    end
    return nil, nil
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

-- One word, or a whole line when the source has no word boxes (corner
-- query fallback, reflow). `segments` is what the ruler underlines: a
-- hyphenated word merged across lines has one segment per line part.
local function wordUnit(source, text, is_line_start, is_line_end)
    return {
        x = source.x,
        y = source.y,
        w = source.w,
        h = source.h,
        native_x = source.native_x,
        native_y = source.native_y,
        native_width = source.native_width,
        native_height = source.native_height,
        _page = source._page,
        _visible = source._visible,
        _text_index = source._text_index,
        text = text,
        is_line_start = is_line_start,
        is_line_end = is_line_end,
        segments = { { x = source.x, y = source.y, w = source.w, h = source.h } },
    }
end

-- Expand the line sequence into word units, in reading order. A word
-- hyphenated across a line break (trailing hyphen or soft hyphen, next
-- unit starting the following line) is one unit whose segments cover
-- both line parts, so it is underlined completely.
local function expandToWords(sequence, runs, direction)
    local units = {}
    local run_index = 1
    for line_index, line in ipairs(sequence) do
        while run_index <= #runs and line_index > runs[run_index].last do
            run_index = run_index + 1
        end
        local words = line.words
        if words and #words > 0 then
            local ordered = {}
            for _, word in ipairs(words) do
                ordered[#ordered + 1] = word
            end
            if direction.col_reverse or direction.page_reverse then
                local reversed = {}
                for index = #ordered, 1, -1 do
                    reversed[#reversed + 1] = ordered[index]
                end
                ordered = reversed
            end
            for index, word in ipairs(ordered) do
                local unit = wordUnit(word, word.text, index == 1, index == #ordered)
                unit._page = line._page
                unit._visible = line._visible
                unit._text_index = line._text_index
                unit._run = run_index
                units[#units + 1] = unit
            end
        else
            local unit = wordUnit(line, nil, true, true)
            unit._run = run_index
            units[#units + 1] = unit
        end
    end

    -- Same hyphenation rule as core (KoptInterface:getTextFromBoxes):
    -- a line ending with "-" or a soft hyphen continues in the next line.
    local function hasHyphen(text)
        return text:sub(-1) == "-" or text:sub(-2) == "\u{00AD}"
    end
    local function stripHyphen(text)
        if text:sub(-1) == "-" then
            return text:sub(1, -2)
        end
        return text:sub(1, -3)
    end

    local merged = {}
    for _, unit in ipairs(units) do
        local previous = merged[#merged]
        local continues = previous ~= nil
            and previous.is_line_end
            and unit.is_line_start
            and previous.text ~= nil
            and hasHyphen(previous.text)
        if continues then
            previous.text = stripHyphen(previous.text) .. (unit.text or "")
            previous.is_line_end = unit.is_line_end
            for _, segment in ipairs(unit.segments) do
                previous.segments[#previous.segments + 1] = segment
            end
        else
            merged[#merged + 1] = unit
        end
    end
    return merged
end

function Ruler:flow()
    local texts = self:getTexts()
    local zoom = (self.view and self.view.state and self.view.state.zoom) or 1
    local direction = self:readingDirection()
    local columns = orderColumns(
        detectColumns(texts.lines or {}, self.screen_width, math.max(18, 30 * zoom)),
        direction
    )
    local sequence, runs = {}, {}
    for _, column in ipairs(columns) do
        local lines = {}
        for _, line in ipairs(column.lines) do
            lines[#lines + 1] = line
        end
        if direction.btt then
            local a, b = 1, #lines
            while a < b do
                lines[a], lines[b] = lines[b], lines[a]
                a, b = a + 1, b - 1
            end
        end
        local first = #sequence + 1
        for _, line in ipairs(lines) do
            sequence[#sequence + 1] = line
        end
        runs[#runs + 1] = {
            first = first,
            last = #sequence,
            x0 = column.x0,
            x1 = column.x1,
            median_right = column.median_right,
            native_left = column.native_left,
            _page = column._page,
        }
    end
    if self:isWordMode() then
        local units = expandToWords(sequence, runs, direction)
        -- Rebuild the run ranges over units, keeping the column grouping
        -- of the line runs (a unit belongs to its line's column).
        local unit_runs = {}
        local start = 1
        for index = 2, #units + 1 do
            if index > #units or units[index]._run ~= units[start]._run then
                local source_run = runs[units[start]._run] or {}
                unit_runs[#unit_runs + 1] = {
                    first = start,
                    last = index - 1,
                    x0 = source_run.x0,
                    x1 = source_run.x1,
                    median_right = source_run.median_right,
                    native_left = source_run.native_left,
                    _page = source_run._page,
                }
                start = index
            end
        end
        return { lines = units, runs = unit_runs, word_mode = true }
    end
    return { lines = sequence, runs = runs }
end

-- Column views derived from the flow runs. Presentational only: the
-- ruler is drawn across the run's screen width, nothing else.
function Ruler:columns()
    local flow = self:flow()
    local columns = {}
    for _, run in ipairs(flow.runs) do
        local x0, x1 = math.huge, 0
        local page, lines = nil, {}
        for i = run.first, run.last do
            local line = flow.lines[i]
            x0 = math.min(x0, line.x)
            x1 = math.max(x1, line.x + line.w)
            page = line._page
            lines[#lines + 1] = line
        end
        columns[#columns + 1] = { x0 = x0, x1 = x1, median_right = x1, _page = page, lines = lines }
    end
    return columns
end

function Ruler:currentLineIndex(flow)
    if
        self.current_index
        and self.current_index >= 1
        and self.current_index <= #flow.lines
        and flow.lines[self.current_index] == self.current_line
    then
        return self.current_index
    end
    local i = findFlowIndex(flow, self.current_line, self.current_index)
    if i then
        return i
    end
    -- Anchor lost after a geometry rebuild: keep the navigation cursor
    -- clamped instead of teleporting to the first line (which would
    -- make a page turn at the bottom look like "stuck").
    if self.current_index then
        return math.min(math.max(self.current_index, 1), #flow.lines)
    end
    return 1
end

function Ruler:runOf(flow, i)
    for ri, run in ipairs(flow.runs) do
        if i >= run.first and i <= run.last then
            return ri
        end
    end
    return 1
end

-- Re-anchor the current line after a direction/layout change. The flow
-- is recomputed and the line found by identity, never by screen y, so
-- flipping direction cannot silently point at a different column.
function Ruler:remapCurrent()
    local flow = self:flow()
    local i = self:currentLineIndex(flow)
    self.current_index = i
    self.current_line = flow.lines[i]
    self.current_column = self:runOf(flow, i)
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
    trace(
        "land",
        "i=" .. tostring(i),
        "page=" .. tostring(line and line._page),
        "native_x=" .. tostring(line and line.native_x),
        "native_y=" .. tostring(line and line.native_y),
        "x=" .. tostring(line and line.x),
        "y=" .. tostring(line and line.y)
    )
    local flow = self:flow()
    self.current_index = i
    self.current_line = line
    self.current_column = self:runOf(flow, i)
    self:move(0, line.y + line.h)
    clearPending(self)
    self:savePosition(line)
    return true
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
    local index = findFlowIndex(flow, reference)
    if not index then
        return false
    end
    return self:_setCurrentLine(index, flow.lines[index])
end

-- A page turn is legal only from a flow boundary. The UI re-checks
-- this before turning, so a false from move* can never silently mean
-- "turn the page" in the middle of a page.
function Ruler:isAtFlowBoundary(direction)
    local flow = self:flow()
    local i = self:currentLineIndex(flow)
    if direction == "next" then
        return i >= #flow.lines
    end
    return i <= 1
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

-- Land a pending target as soon as the pan brings it into the viewport.
-- Stale pendings (line no longer in the flow) are dropped, never acted
-- on with a stale index.
function Ruler:resolvePending()
    if not self.pending then
        return false
    end
    local flow = self:flow()
    local i, line = findPendingTarget(flow, self.pending)
    if not i then
        trace("pending STALE -> cleared")
        clearPending(self)
        return false
    end
    if self:lineOnScreen(line) then
        trace("pending RESOLVED i=" .. i)
        return self:_setCurrentLine(i, line)
    end
    trace("pending WAIT i=" .. i, "target=" .. tostring(line.x) .. "," .. tostring(line.y))
    return false
end

-- The pan hit the page edge and cannot bring the target on screen.
-- Land on the nearest visible line of the target column instead of
-- repeating a no-op pan forever. The column is identified by the same
-- key the pending was created with, so this can never jump across
-- columns at equal screen y.
function Ruler:landNearestInPendingColumn()
    local p = self.pending
    if not p then
        return false
    end
    local flow = self:flow()
    local run
    for _, r in ipairs(flow.runs) do
        if r._page == p.page and math.abs((r.x0 or 0) - (p.x0 or 0)) <= 60 then
            run = r
            break
        end
    end
    if not run then
        clearPending(self)
        return false
    end
    local _, target = findPendingTarget(flow, p)
    local target_y = target and (target.y + target.h) or self.current_line_y
    local best_i, best_dist = nil, math.huge
    for i = run.first, run.last do
        local line = flow.lines[i]
        if self:lineOnScreen(line) then
            local d = target_y and math.abs(line.y + line.h - target_y) or 0
            if d < best_dist then
                best_i, best_dist = i, d
            end
        end
    end
    if not best_i then
        clearPending(self)
        return false
    end
    return self:_setCurrentLine(best_i, flow.lines[best_i])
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
    local _, line = findPendingTarget(flow, self.pending)
    if not line then
        clearPending(self)
        return nil
    end
    local dx, dy = 0, 0
    local top, left = self:viewportTop(), self:viewportLeft()
    if line.y + line.h <= top or line.y >= self:viewportBottom() then
        dy = line.y - top
    end
    if line.x + line.w <= left or line.x >= self:viewportRight() then
        dx = line.x - left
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

    if self.pending then
        -- Not on screen yet: a pan is in flight, keep the ruler put.
        return self:resolvePending()
    end

    local i = self:currentLineIndex(flow)
    local line = flow.lines[i]
    if line and self:lineOnScreen(line) then
        return self:_setCurrentLine(i, line)
    end

    local run = flow.runs[self:runOf(flow, i)]
    local is_cre = self.ui and self.ui.rolling ~= nil
    local is_reflow = self.document.configurable and self.document.configurable.text_wrap == 1
    local target_y = (is_cre or is_reflow) and self.current_line_y or nil
    local j, near = self:_nearestVisible(flow, run, i, target_y)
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
    clearPending(self)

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

local function panToken(ruler, line)
    local top, left = ruler:viewportTop(), ruler:viewportLeft()
    if line.y + line.h <= top or line.x + line.w <= left then
        return "scroll_up"
    end
    return "scroll_down"
end

-- One line step, shared by both directions. The flow index is the only
-- state: next is i+1, prev is i-1. Outcomes:
--   true                     landed on a line
--   "scroll_up"/"scroll_down" target chosen, pan needed before landing
--   false                    document boundary; the caller turns a page
function Ruler:_step(sign)
    local flow = self:flow()
    if #flow.lines < 1 then
        return false
    end

    local i = self:currentLineIndex(flow)
    local j = i + sign
    if not flow.lines[j] and self:creScrollPos() then
        -- Reflow scrolls: the sequence covers the visible screen only,
        -- so its edge is not the document edge. Scroll one line and
        -- continue in the rebuilt sequence.
        local h = (self.current_line and self.current_line.h) or 20
        local before = self:creScrollPos()
        self:scrollReflow(sign * math.max(h, 10) * 1.5)
        if self:creScrollPos() ~= before then
            flow = self:flow()
            i = self:currentLineIndex(flow)
            j = i + sign
        end
    end
    local line = flow.lines[j]
    if not line then
        return false
    end

    if self.pending then
        if self:resolvePending() then
            return true
        end
        if self.pending.direction == (sign > 0 and "next" or "prev") then
            local target = flow.lines[self.pending.index]
            if target then
                return panToken(self, target)
            end
        end
        clearPending(self)
    end

    if self:lineOnScreen(line) then
        return self:_setCurrentLine(j, line)
    end
    setPending(self, j, line, sign > 0 and "next" or "prev")
    return panToken(self, line)
end

function Ruler:moveToNextLine()
    return self:_step(1)
end
function Ruler:moveToPreviousLine()
    return self:_step(-1)
end

-- Advance in `sign` direction to the next line that can be reached,
-- skipping lines no pan can ever show (they sit outside page_area).
-- Returns false when nothing remains reachable in that direction; only
-- then may the caller turn a page.
function Ruler:skipToReachable(sign)
    local flow = self:flow()
    local index = self:currentLineIndex(flow) + sign
    while flow.lines[index] do
        if self:canPanTo(flow.lines[index]) then
            return self:_setCurrentLine(index, flow.lines[index])
        end
        index = index + sign
    end
    clearPending(self)
    return false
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
