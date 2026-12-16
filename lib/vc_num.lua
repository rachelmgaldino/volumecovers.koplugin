--[[
Numbers read from outside (MangaDex, Wikipedia, rakuyomi's database).

LuaJIT's tonumber accepts "inf", "Infinity", "-inf" and "nan", and
MangaDex's volume and chapter fields are free text. An infinite or NaN
number breaks things far from where it was read: as a table key it is
saved by dump as `[inf] = ...`, which doesn't load back ("table index is
nil"), so the whole settings file would be lost; in comparisons, NaN is
neither smaller nor larger than anything. So every number from outside goes
through M.finite.

Pure Lua, no KOReader modules, so it runs in the unit tests.
]]

local M = {}

-- tonumber(v), or nil when it isn't a finite number.
function M.finite(v)
    local n = tonumber(v)
    if n == nil or n ~= n or n == math.huge or n == -math.huge then return nil end
    return n
end

return M
