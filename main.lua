--[[--
Volume covers: on the sleep and lock screen, a rakuyomi manga chapter shows
its volume's cover instead of the chapter's first page.

Covers come from MangaDex; which volume holds which chapter comes from the
series' Wikipedia volume list. Covers are downloaded in the background when
chapters are downloaded (only if Wi-Fi is already on) and deleted when no
downloaded chapter needs them. See README.md.

@module koplugin.VolumeCovers
--]]--

local UIManager = require("ui/uimanager")
local logger = require("logger")
local WidgetContainer = require("ui/widget/container/widgetcontainer")

local VolumeCovers = WidgetContainer:extend({
    name = "volumecovers",
    is_doc_only = false,
})

-- Seconds after KOReader starts before the first sync, so it doesn't slow
-- the start-up.
local STARTUP_DELAY = 15
local started = false

function VolumeCovers:init()
    -- Runs for each file manager and reader; the hooks go in once.
    require("lib/vc_hooks").install()
    self.ui.menu:registerToMainMenu(self)
    if not started then
        started = true
        -- UIManager doesn't catch errors in scheduled tasks.
        UIManager:scheduleIn(STARTUP_DELAY, function()
            local ok, err = pcall(function() require("lib/vc_sync").request() end)
            if not ok then logger.warn("volumecovers: first sync failed:", err) end
        end)
    end
end

-- A rakuyomi chapter opened from History or the file browser skips
-- rakuyomi's own code, so no hook asks for a sync; ReaderUI's ReaderReady
-- event (sent to every plugin in the reader) does. Cheap: reading the zip
-- comment touches the file's last bytes, and the sync itself waits a few
-- seconds and merges with any other request. Returns nothing, so the event
-- still reaches the other plugins.
function VolumeCovers:onReaderReady()
    local ok, err = pcall(function()
        local file = self.ui and self.ui.document and self.ui.document.file
        if type(file) ~= "string" or not file:lower():match("%.cbz$") then return end
        if require("lib/vc_zip").readRakuyomiIds(file, require("rapidjson").decode) then
            require("lib/vc_sync").request()
        end
    end)
    if not ok then logger.warn("volumecovers: sync on opening a chapter failed:", err) end
end

function VolumeCovers:addToMainMenu(menu_items)
    require("lib/vc_menu").addTo(menu_items)
end

return VolumeCovers
