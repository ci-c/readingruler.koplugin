-- Strict lint for the ReadingRuler plugin. Runs inside KOReader's LuaJIT
-- (Lua 5.1 + extensions), so target 5.1 and declare KOReader globals.
std = "luajit"
max_line_length = 100

-- Never tolerate accidental globals, unused values or shadowing.
-- Only exception: the implicit self of a method that does not use it.
ignore = { "212/self" }

globals = {
    "G_reader_settings",
    "G_defaults",
}

files["lib/ui/menu.lua"] = {
    -- KOReader menu framework injects these names at runtime.
    globals = { "G_reader_settings" },
}
