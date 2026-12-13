-- Flow: the pure line sequence.
--
-- Everything in this module is a function of the document text boxes and
-- the reading direction. There is no viewport, no cursor and no pending
-- pan here: the same boxes and direction always produce the same
-- sequence, so zooming or panning can never reorder or drop a line.

---@class FlowDirection
---@field col_reverse? boolean
---@field page_reverse? boolean
---@field btt? boolean
---@field vertical? boolean

---@class FlowRun
---@field first integer
---@field last integer
---@field x0 number
---@field x1 number
---@field median_right number
---@field native_left? number
---@field _page? integer

---@class Flow
---@field lines table[]
---@field runs FlowRun[]
---@field word_mode? boolean

local Flow = {}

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
function Flow.detectColumns(line_boxes, page_width, tolerance)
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
function Flow.orderColumns(columns, direction)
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

-- Locate a line in the flow. Identity is the table itself first, then
-- the native (page, native_x, native_y) anchor that survives zoom and
-- pan; screen coordinates never take part, so a pan cannot teleport the
-- ruler to a different column at the same screen y.
function Flow.findIndex(flow, reference_line, hint_index)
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
    -- Unique composite anchor: the document text index plus the native
    -- position. (page, px, py) alone is not unique in real PDFs, and a
    -- wrong match makes navigation step backward.
    if reference_line._text_index ~= nil and reference_line.native_y ~= nil then
        for index, line in ipairs(flow.lines) do
            if
                line._page == reference_line._page
                and line._text_index == reference_line._text_index
                and math.abs((line.native_y or 0) - reference_line.native_y) <= 2
                and math.abs((line.native_x or 0) - (reference_line.native_x or 0)) <= 2
            then
                return index
            end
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

---@class FlowOptions
---@field page_width number
---@field tolerance number
---@field direction FlowDirection
---@field word_mode? boolean

-- Flat navigation sequence: columns in reading order, lines top-to-bottom
-- (or bottom-to-top) inside each column. Column positions are geometric;
-- the direction axis only permutes columns and flips line order. Zoom and
-- viewport never change the sequence. Page order is explicit, never taken
-- from a cross-page selection (which does not work in PDF).
---@param line_boxes table[]
---@param options FlowOptions
---@return Flow
function Flow.build(line_boxes, options)
    local direction = options.direction or {}
    local columns = Flow.orderColumns(
        Flow.detectColumns(line_boxes or {}, options.page_width, options.tolerance),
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
    if options.word_mode then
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

return Flow
