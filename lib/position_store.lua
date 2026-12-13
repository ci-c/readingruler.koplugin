-- Reading-ruler position, persisted next to the book's sidecar in a
-- format that is friendly to file-level sync tools (Syncthing, rsync).
--
-- Layout inside <book>.sdr/:
--     reading_ruler.<device>.txt
--
-- One plain-text key=value file per device:
--     version=1
--     page=249
--     native_x=64.555
--     native_y=54.642
--     updated=1734000000
--
-- Why this shape:
--   * separate from KOReader's metadata.<ext>.lua, which every device
--     rewrites constantly - syncing that file produces conflict copies;
--   * per device, so two devices never write the same file and
--     Syncthing has nothing to conflict on;
--   * plain text, so a manual merge is trivial if a conflict copy
--     appears anyway;
--   * written atomically (temp file + rename), so a sync never picks
--     up a half-written file.

local util = require("util")

---@class PositionStore
---@field path string
local PositionStore = {}
PositionStore.__index = PositionStore

local FORMAT_VERSION = "1"

local function deviceName()
    local name = os.getenv("HOSTNAME") or os.getenv("HOST") or "device"
    return (name:gsub("[^%w%-_]", "_"))
end

function PositionStore:new(doc_settings)
    local path = ""
    if doc_settings and doc_settings.data and doc_settings.data.doc_path then
        local directory = doc_settings:getSidecarDir(doc_settings.data.doc_path)
        if directory and directory ~= "" then
            path = directory .. "/reading_ruler." .. deviceName() .. ".txt"
        end
    end
    return setmetatable({ path = path }, self)
end

function PositionStore:isAvailable()
    return self.path ~= ""
end

-- anchor = { page, native_x, native_y, document_y? }
function PositionStore:save(anchor)
    if not self:isAvailable() or not anchor then
        return false
    end
    local directory = self.path:match("^(.*)/[^/]+$")
    if directory then
        util.makePath(directory)
    end
    local fields = { "version=" .. FORMAT_VERSION }
    for _, key in ipairs({ "page", "native_x", "native_y", "document_y" }) do
        if anchor[key] ~= nil then
            fields[#fields + 1] = key .. "=" .. tostring(anchor[key])
        end
    end
    fields[#fields + 1] = "updated=" .. tostring(os.time())
    fields[#fields + 1] = ""
    local content = table.concat(fields, "\n")
    local temporary = self.path .. ".tmp"
    local file = io.open(temporary, "w")
    if not file then
        return false
    end
    file:write(content)
    file:close()
    os.rename(temporary, self.path)
    return true
end

local function parse(content)
    local anchor = {}
    for key, value in content:gmatch("([%w_]+)=([^\n]*)") do
        anchor[key] = tonumber(value) or value
    end
    if anchor.version ~= tonumber(FORMAT_VERSION) then
        return nil
    end
    if not anchor.page or not anchor.native_y then
        return nil
    end
    return anchor
end

-- Newest saved anchor across all device files, or nil.
function PositionStore:load()
    if not self:isAvailable() then
        return nil
    end
    local directory = self.path:match("^(.*)/[^/]+$")
    if not directory then
        return nil
    end
    local best = nil
    local pipe = io.popen('ls -1 "' .. directory .. '" 2>/dev/null')
    if not pipe then
        return nil
    end
    for name in pipe:lines() do
        if name:match("^reading_ruler%..+%.txt$") then
            local content = util.readFromFile(directory .. "/" .. name)
            local anchor = content and parse(content) or nil
            if anchor and (not best or (anchor.updated or 0) > (best.updated or 0)) then
                best = anchor
            end
        end
    end
    pipe:close()
    return best
end

return PositionStore
