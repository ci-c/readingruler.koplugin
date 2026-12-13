-- Cursor: the navigation state machine.
--
-- Its whole state is the pair (index, pending) held on the ruler:
--   ruler.current_index  integer inside [1, #flow.lines]
--   ruler.pending        nil, or the next target { index, direction, ... }
-- Nothing else takes part in a transition. Every operation is total:
-- stale state is normalised (or dropped), never followed sideways.

local Flow = require("lib/navigation/flow")
local trace = require("lib/navigation/trace")

---@class Cursor
---@field ruler Ruler
local Cursor = {}
Cursor.__index = Cursor

function Cursor:new(ruler)
    return setmetatable({ ruler = ruler }, Cursor)
end

-- The index of the current line, re-anchored by identity when the flow
-- was rebuilt. Never nil for a non-empty flow: a lost anchor keeps the
-- navigation cursor clamped instead of teleporting to the first line
-- (which would make a page turn at the bottom look like "stuck").
---@param flow? Flow
---@return integer
function Cursor:currentIndex(flow)
    flow = flow or self.ruler:flow()
    local ruler = self.ruler
    local index = ruler.current_index
    local count = #flow.lines
    if count == 0 then
        -- No sequence to point into: keep the last positive index (a
        -- temporary empty flow must not reset navigation) but never 0.
        return math.max(index or 1, 1)
    end
    if index and index >= 1 and index <= count and flow.lines[index] == ruler.current_line then
        return index
    end
    local found = Flow.findIndex(flow, ruler.current_line, index)
    if found then
        return found
    end
    if index then
        return math.min(math.max(index, 1), count)
    end
    return 1
end

function Cursor:clear()
    self.ruler.pending = nil
end

-- A pending target is a line chosen by index, identified again after a
-- pan by native anchor (zoom/pan proof), else by column key, else by
-- index.
function Cursor:setPending(index, line, direction)
    local ruler = self.ruler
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
            _text_index = line._text_index,
            native_x = line.native_x,
            native_y = line.native_y,
            document_y = line.document_y,
        },
    }
    self:assertInvariant(flow)
end

function Cursor:findTarget(flow, pending_target)
    if not pending_target then
        return nil, nil
    end

    if pending_target.line then
        local index = Flow.findIndex(flow, pending_target.line)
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

-- Land a pending target as soon as the pan brings it into the viewport.
-- Stale pendings (line no longer in the flow) are dropped, never acted
-- on with a stale index.
---@return "landed"|"waiting"
function Cursor:resolve()
    local pending = self.ruler.pending
    if not pending then
        return "waiting"
    end
    local flow = self.ruler:flow()
    -- A pending target is only valid one step ahead in its direction.
    -- Normalise first: after a unit or flow change its index belongs to
    -- another sequence and it must be dropped, never followed sideways.
    local pending_index = pending.index
    self:normalize(flow)
    pending = self.ruler.pending
    if not pending then
        trace("pending STALE -> cleared", "i=" .. tostring(pending_index))
        return "waiting"
    end
    local index, line = self:findTarget(flow, pending)
    if not index or not line or (pending.index ~= nil and index ~= pending.index) then
        -- The declared target and the line it resolves to disagree: the
        -- pending is internally stale, never land on the other index.
        trace("pending STALE -> cleared")
        self:clear()
        return "waiting"
    end
    if self.ruler:lineOnScreen(line) then
        trace("pending RESOLVED i=" .. index)
        self:land(index, line)
        return "landed"
    end
    trace("pending WAIT i=" .. index, "target=" .. tostring(line.x) .. "," .. tostring(line.y))
    return "waiting"
end

-- Land on a line: the only transition that writes the current position.
function Cursor:land(index, line)
    local ruler = self.ruler
    local flow = ruler:flow()
    -- Validate the pair before writing: otherwise currentIndex() would
    -- silently re-derive a different index from the line afterwards and
    -- the invariant assertion would check something else than the input.
    -- findIndex, not identity: flow() rebuilds its units on every call.
    local actual = line and Flow.findIndex(flow, line, index)
    assert(
        actual == index,
        string.format(
            "ReadingRuler: land(%s) does not match the flow line (found %s)",
            tostring(index),
            tostring(actual)
        )
    )
    trace(
        "land",
        "i=" .. tostring(index),
        "page=" .. tostring(line and line._page),
        "native_x=" .. tostring(line and line.native_x),
        "native_y=" .. tostring(line and line.native_y),
        "x=" .. tostring(line and line.x),
        "y=" .. tostring(line and line.y)
    )
    ruler.current_index = index
    ruler.current_line = line
    ruler.current_column = ruler:runOf(flow, index)
    ruler:move(0, line.y + line.h)
    self:clear()
    ruler:savePosition(line)
    self:assertInvariant(flow)
    return true
end

-- One line step. Outcomes:
--   "landed"            the ruler is on the next line
--   "needs_pan", line   the target is chosen but must be brought on screen
--   "boundary"          the document edge: the caller may turn a page
---@param direction "next"|"prev"
---@return "landed"|"needs_pan"|"boundary", table?
function Cursor:step(direction)
    local sign = direction == "next" and 1 or -1
    local flow = self.ruler:flow()
    if #flow.lines < 1 then
        return "boundary"
    end
    -- Enforce the invariant before acting: a pending target that is not
    -- one step ahead of the index is stale and must not be resolved
    -- sideways.
    self:normalize(flow)

    local index = self:currentIndex(flow)
    local target_index = index + sign
    local visible_area = self.ruler.view and self.ruler.view.visible_area
    trace(
        "step",
        "sign=" .. sign,
        "i=" .. index,
        "j=" .. target_index,
        "pending=" .. tostring(self.ruler.pending and self.ruler.pending.index),
        "va="
            .. tostring(visible_area and visible_area.x)
            .. ","
            .. tostring(visible_area and visible_area.y)
    )
    local line = flow.lines[target_index]
    if not line then
        return "boundary"
    end

    -- A pending target exists only one step ahead in the direction of
    -- travel. Resolve it first; anything that does not match is stale
    -- state from an external shift or a flow rebuild and is dropped,
    -- never followed sideways (that is what used to cycle).
    if self.ruler.pending then
        if self:resolve() == "landed" then
            return "landed"
        end
        local pending = self.ruler.pending
        if pending and pending.direction == direction and pending.index == target_index then
            local target = flow.lines[target_index]
            if target then
                return "needs_pan", target
            end
        end
        self:clear()
    end

    if self.ruler:lineOnScreen(line) then
        self:land(target_index, line)
        return "landed"
    end
    self:setPending(target_index, line, direction)
    return "needs_pan", line
end

-- Advance in `sign` direction to the next line that can be reached,
-- skipping lines no pan can ever show (they sit outside page_area).
-- Returns false when nothing remains reachable in that direction; only
-- then may the caller turn a page.
function Cursor:skipToReachable(sign)
    local flow = self.ruler:flow()
    local index = self:currentIndex(flow) + sign
    while flow.lines[index] do
        if self.ruler:canPanTo(flow.lines[index]) then
            return self:land(index, flow.lines[index])
        end
        index = index + sign
    end
    self:clear()
    return false
end

-- The pan hit the page edge and cannot bring the target on screen.
-- Land on the nearest visible line of the target column instead of
-- repeating a no-op pan forever. The column is identified by the same
-- key the pending was created with, so this can never jump across
-- columns at equal screen y.
function Cursor:landNearestInPendingColumn()
    local ruler = self.ruler
    local pending = ruler.pending
    if not pending then
        return false
    end
    local flow = ruler:flow()
    local run
    for _, candidate in ipairs(flow.runs) do
        if
            candidate._page == pending.page
            and math.abs((candidate.x0 or 0) - (pending.column_left or 0)) <= 60
        then
            run = candidate
            break
        end
    end
    if not run then
        self:clear()
        return false
    end
    local _, target = self:findTarget(flow, pending)
    local target_y = target and (target.y + target.h) or ruler.current_line_y
    local best_index, best_distance = nil, math.huge
    for index = run.first, run.last do
        local line = flow.lines[index]
        if ruler:lineOnScreen(line) then
            local distance = target_y and math.abs(line.y + line.h - target_y) or 0
            if distance < best_distance then
                best_index, best_distance = index, distance
            end
        end
    end
    if not best_index then
        self:clear()
        return false
    end
    return self:land(best_index, flow.lines[best_index])
end

-- Re-anchor the current line after a direction/layout change. The flow
-- is recomputed and the line found by identity, never by screen y, so
-- flipping direction cannot silently point at a different column.
function Cursor:remap()
    local flow = self.ruler:flow()
    local index = self:currentIndex(flow)
    self.ruler.current_index = index
    self.ruler.current_line = flow.lines[index]
    self.ruler.current_column = self.ruler:runOf(flow, index)
end

-- A page turn is legal only from a flow boundary.
function Cursor:atBoundary(direction)
    local flow = self.ruler:flow()
    local index = self:currentIndex(flow)
    if direction == "next" then
        return index >= #flow.lines
    end
    return index <= 1
end

-- Enforce the cursor invariant by normalisation: the index stays inside
-- the flow and a pending target that is not exactly one step ahead in
-- its direction is dropped.
function Cursor:normalize(flow)
    flow = flow or self.ruler:flow()
    if #flow.lines == 0 then
        return
    end
    local index = self:currentIndex(flow)
    self.ruler.current_index = index
    local pending = self.ruler.pending
    if pending and pending.index ~= nil then
        local step = pending.direction == "prev" and -1 or 1
        if pending.index ~= index + step then
            self:clear()
        end
    end
end

-- The invariant as an assertion, used at the end of transitions that
-- write the state: index inside the flow, pending exactly one step ahead.
function Cursor:assertInvariant(flow)
    flow = flow or self.ruler:flow()
    if #flow.lines == 0 then
        return
    end
    local index = self:currentIndex(flow)
    assert(
        index >= 1 and index <= #flow.lines,
        string.format(
            "ReadingRuler: cursor index %s outside flow [1, %s]",
            tostring(index),
            #flow.lines
        )
    )
    local pending = self.ruler.pending
    if pending and pending.index ~= nil then
        local step = pending.direction == "prev" and -1 or 1
        assert(
            pending.index == index + step,
            string.format(
                "ReadingRuler: pending %s is not one step from index %s",
                tostring(pending.index),
                tostring(index)
            )
        )
    end
end

return Cursor
