-- Unconditional debug line shared by the navigation layers (logger.dbg
-- is a noop at the default info level). Writes to stdout, which
-- KOReader redirects into its log.
local logger = require("logger")

return function(...)
    if logger.LvDEBUG then
        logger.LvDEBUG("ReadingRuler", ...)
    end
end
