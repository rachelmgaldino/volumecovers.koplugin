--[[
Tells whether the code asking for a document's cover is drawing the sleep
or lock screen, by looking at the call stack.

Why not a flag set around Screensaver.show: the Customisable Sleep Screen
plugin replaces Screensaver.show and, for its own screen, never calls the
previous version, so a wrapper installed before it would never run. Its
lock screen can also redraw its background on its own, outside
Screensaver.show. Checking the callers works whatever order plugins load in.

Callers that count as "sleep screen":
  - anything whose path contains "customisablesleepscreen", so the plugin
    still counts when its folder keeps a GitHub zip's name
    ("customisablesleepscreen.koplugin-main"). This plugin's own path never
    contains that word.
  - core KOReader's frontend/ui/screensaver.lua (its own "cover" mode)
Thumbnails (CoverBrowser, bookshelf) never have those in their stack.
]]

local M = {}

M.MARKERS = {
    "customisablesleepscreen",
    "frontend/ui/screensaver.lua",
}

-- Deep enough for the sleep screen plugin's calls plus the cover hook's own
-- frames (the hook runs its checks inside pcall).
M.MAX_LEVEL = 50

-- `getinfo` defaults to debug.getinfo; tests pass a fake.
function M.isSleepCaller(getinfo)
    getinfo = getinfo or debug.getinfo
    for level = 2, M.MAX_LEVEL do
        local info = getinfo(level, "S")
        if not info then return false end
        local src = info.source or ""
        for _, marker in ipairs(M.MARKERS) do
            if src:find(marker, 1, true) then return true end
        end
    end
    return false
end

return M
