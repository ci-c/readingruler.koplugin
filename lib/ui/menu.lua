local _ = require("gettext")
local Menu = {}
local UIManager = require("ui/uimanager")
local SpinWidget = require("ui/widget/spinwidget")
local Github = require("lib/github")
local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local Font = require("ui/font")

local VERSION = require("readingruler_version")

function Menu:new(args)
    local o = {}
    setmetatable(o, self)
    self.__index = self

    o.settings = args.settings
    o.ruler = args.ruler
    o.ruler_ui = args.ruler_ui
    o.autoturn = args.autoturn
    o.ui = args.ui

    return o
end

-- Direction flip mid-reading: drop any pending scroll target (its
-- column key pointed at the old reading order), remap the current
-- column by anchor, and repaint — otherwise the geometry stays stale
-- until the next navigation event.
function Menu:_applyDirection(dir)
    self.settings:set("direction", dir)
    if self.ruler then
        self.ruler:clearPending()
        self.ruler:remapCurrent()
    end
    if self.settings:isEnabled() and self.ruler_ui then
        self.ruler_ui:updateUI()
    end
end

-- Add main entry for ReadingRuler in KOReader's menu
function Menu:addToMainMenu(menu_items)
    menu_items.reading_ruler = {
        text = _("Reading Ruler"),
        sub_item_table = {
            {
                text = _("Toggle reading ruler"),
                keep_menu_open = true,
                checked_func = function()
                    return self.settings:isEnabled()
                end,
                callback = function()
                    self.ruler_ui:toggleEnabled()
                end,
            },
            {
                text = _("Autoturn"),
                keep_menu_open = true,
                sub_item_table = {
                    {
                        text = _("Start autoturn"),
                        checked_func = function()
                            return self.settings:get("autoturn_enabled") == true
                        end,
                        callback = function(menu)
                            local enabled = not self.settings:get("autoturn_enabled")
                            self.settings:set("autoturn_enabled", enabled)
                            if enabled then
                                self.autoturn:start()
                            else
                                self.autoturn:stop()
                                self.ruler_ui:displayNotification(_("Autoturn stopped"))
                            end
                            if menu then
                                menu:updateItems()
                            end
                        end,
                    },
                    {
                        text = _("Interval"),
                        keep_menu_open = true,
                        callback = function()
                            self:showAutoturnIntervalDialog()
                        end,
                    },
                },
            },
            {
                text = _("Navigation unit"),
                keep_menu_open = true,
                sub_item_table = {
                    {
                        text = _("Line by line"),
                        checked_func = function()
                            return self.ruler ~= nil and not self.ruler:isWordMode()
                        end,
                        callback = function()
                            self.settings:set("unit", "line")
                            self.ruler_ui:updateUI()
                        end,
                    },
                    {
                        text = _("Word by word (respects hyphenation)"),
                        checked_func = function()
                            return self.ruler ~= nil and self.ruler:isWordMode()
                        end,
                        callback = function()
                            self.settings:set("unit", "word")
                            self.ruler_ui:updateUI()
                        end,
                    },
                },
            },
            {
                -- Same labels and values as core's highlight style menu
                -- (readerhighlight.lua highlight_style).
                text = _("Ruler style"),
                keep_menu_open = true,
                sub_item_table = {
                    {
                        text = _("Underline"),
                        checked_func = function()
                            return self.settings:get("drawer") == "underscore"
                        end,
                        callback = function()
                            self.settings:set("drawer", "underscore")
                            self.ruler_ui:updateUI()
                        end,
                    },
                    {
                        text = _("Strikethrough"),
                        checked_func = function()
                            return self.settings:get("drawer") == "strikeout"
                        end,
                        callback = function()
                            self.settings:set("drawer", "strikeout")
                            self.ruler_ui:updateUI()
                        end,
                    },
                    {
                        text = _("Invert"),
                        checked_func = function()
                            return self.settings:get("drawer") == "invert"
                        end,
                        callback = function()
                            self.settings:set("drawer", "invert")
                            self.ruler_ui:updateUI()
                        end,
                    },
                    {
                        text = _("Lighten"),
                        checked_func = function()
                            return self.settings:get("drawer") == "lighten"
                        end,
                        callback = function()
                            self.settings:set("drawer", "lighten")
                            self.ruler_ui:updateUI()
                        end,
                    },
                },
            },
            {
                text = _("Line thickness"),
                keep_menu_open = true,
                callback = function()
                    self:showLineThicknessDialog()
                end,
            },
            {
                text = _("Line intensity"),
                keep_menu_open = true,
                callback = function()
                    self:showLineIntensityDialog()
                end,
            },
            {
                text = _("Navigation mode"),
                keep_menu_open = true,
                sub_item_table = {
                    {
                        text = _("Tap to move"),
                        checked_func = function()
                            return self.settings:get("navigation_mode") == "tap"
                        end,
                        callback = function()
                            self.settings:set("navigation_mode", "tap")
                            self.ruler_ui:displayNotification(_("Tap to move ruler"))
                        end,
                    },
                    {
                        text = _("Swipe to move"),
                        checked_func = function()
                            return self.settings:get("navigation_mode") == "swipe"
                        end,
                        callback = function()
                            self.settings:set("navigation_mode", "swipe")
                            self.ruler_ui:displayNotification(_("Swipe to move ruler"))
                        end,
                    },
                    {
                        text = _("None (bring-your-own gesture)"),
                        checked_func = function()
                            return self.settings:get("navigation_mode") == "none"
                        end,
                        callback = function()
                            self.settings:set("navigation_mode", "none")
                            self.ruler_ui:displayNotification(_("Ruler navigation disabled"))
                        end,
                    },
                },
            },
            {
                text = _("Direction"),
                -- Same 8 variants, order and labels as KOReader's own
                -- Direction (bottom menu, zoom tab, koptoptions.lua);
                -- stored as the zoom_direction value 0..7. "auto"
                -- follows the document's zoom_direction. Legacy
                -- "ltr"/"rtl" prefs still read (mapped to 7/0).
                sub_item_table = (function()
                    local items = {
                        {
                            text = _("Auto (follow document)"),
                            checked_func = function()
                                local d = self.settings:get("direction")
                                return d == "auto" or d == nil
                            end,
                            callback = function()
                                self:_applyDirection("auto")
                            end,
                        },
                    }
                    local variants = {
                        { 7, _("Left to Right, Top to Bottom") },
                        { 6, _("Top to Bottom, Left to Right") },
                        { 5, _("Left to Right, Bottom to Top") },
                        { 4, _("Bottom to Top, Left to Right") },
                        { 3, _("Bottom to Top, Right to Left") },
                        { 2, _("Right to Left, Bottom to Top") },
                        { 1, _("Top to Bottom, Right to Left") },
                        { 0, _("Right to Left, Top to Bottom") },
                    }
                    for _, v in ipairs(variants) do
                        local value, label = v[1], v[2]
                        items[#items + 1] = {
                            text = label,
                            checked_func = function()
                                local d = self.settings:get("direction")
                                if d == "ltr" then
                                    d = 7
                                elseif d == "rtl" then
                                    d = 0
                                end
                                return d == value
                            end,
                            callback = function()
                                self:_applyDirection(value)
                            end,
                        }
                    end
                    return items
                end)(),
            },
            {
                text = _("Notifications"),
                checked_func = function()
                    return self.settings:get("notification")
                end,
                callback = function()
                    self.settings:toggle("notification")
                end,
            },
            {
                text = _("About"),
                callback = function()
                    local new_release = Github:newestRelease()
                    local version = table.concat(VERSION, ".")
                    require("logger").info(version)
                    local new_release_str = ""
                    if new_release then
                        new_release_str = " (latest v" .. new_release .. ")"
                    end
                    local settings_file = DataStorage:getSettingsDir()
                        .. "/"
                        .. "readingruler_settings.lua"

                    UIManager:show(InfoMessage:new({
                        text = [[
Reading Ruler Plugin
v]] .. version .. new_release_str .. [[


Reading Ruler is a plugin that brings movable underlines to KOReader!

Project:
github.com/syakhisk/readingruler.koplugin

Settings:
]] .. settings_file,
                        face = Font:getFace("cfont", 18),
                        show_icon = false,
                    }))
                end,
                keep_menu_open = true,
            },
        },
    }
end

function Menu:showLineThicknessDialog()
    local spin_widget = SpinWidget:new({
        value = self.settings:get("line_thickness"),
        value_min = 0,
        value_max = 100,
        value_step = 1,
        value_hold_step = 5,
        title_text = _("Line thickness"),
        ok_text = _("Set thickness"),
        callback = function(new_thickness)
            self.settings:set("line_thickness", new_thickness.value)

            if self.settings:isEnabled() then
                self.ruler_ui:updateUI()
            end
        end,
    })

    UIManager:show(spin_widget)
end

function Menu:showAutoturnIntervalDialog()
    local spin_widget = SpinWidget:new({
        value = self.settings:get("autoturn_interval"),
        value_min = 1,
        value_max = 3600,
        value_step = 1,
        value_hold_step = 10,
        title_text = _("Autoturn interval"),
        info_text = _("Seconds between each ruler advance."),
        ok_text = _("Set interval"),
        callback = function(new_interval)
            self.settings:set("autoturn_interval", new_interval.value)
            if self.settings:get("autoturn_enabled") then
                self.autoturn:start()
            end
        end,
    })

    UIManager:show(spin_widget)
end

function Menu:showLineIntensityDialog()
    local spin_widget = SpinWidget:new({
        value = self.settings:get("line_intensity"),
        value_min = 0,
        value_max = 1,
        value_step = 0.1,
        value_hold_step = 0.5,
        precision = "%.2f",
        title_text = _("Line intensity"),
        ok_text = _("Set intensity"),
        callback = function(new_intensity)
            self.settings:set("line_intensity", new_intensity.value)

            if self.settings:isEnabled() then
                self.ruler_ui:updateUI()
            end
        end,
    })

    UIManager:show(spin_widget)
end

return Menu
