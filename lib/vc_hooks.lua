--[[
Hooks into rakuyomi, installed once per KOReader run.

1. The cover swap. Rakuyomi opens chapters with its own CbzDocument class,
   whose getCoverPageImage (inherited from PdfDocument) renders page 1. The
   override returns the chapter's saved volume cover instead, but only when
   the caller is drawing the sleep or lock screen (vc_sleepcaller), so file
   browser thumbnails and book info keep the real first page. Any error, or
   no saved cover, falls back to the original: the whole check runs inside
   pcall, so the sleep screen never sees an error from this plugin.

2. Sync triggers: wraps rakuyomi functions that add or remove chapter files
   and asks for a sync after each (vc_sync.request merges bursts):
     ChapterListing:downloadChapter     a chapter was downloaded or opened
     ChapterListing:prunePreloadJobs    preloaded next chapters finished
     ChapterListing:updateChapterList   after bulk download jobs
     ChapterListing:revokeChapter       per-chapter Remove
     Backend.removeFile                 Cleaner ("Chapter read done" etc.)
Anything else that deletes chapters is caught by the next of these, or at
start-up.

Why Remove is hooked on ChapterListing, not Backend: rakuyomi runs its
Backend call through LoadingDialog:showAndRun, which runs it in a subprocess
(Trapper:dismissableRunInSubprocess), where a sync request would be lost.
revokeChapter starts that dialog right away, inside Trapper:wrap's
coroutine, before the first yield. So while it runs, a
LoadingDialog:showAndRun call is marked, and when that call returns (back in
KOReader's own process, once the subprocess is done) a sync is asked for. If
the dialog isn't found, the sync is asked for when the method returns
instead (sooner, possibly before the file is gone).
]]

local logger = require("logger")

local Store = require("lib/vc_store")
local SleepCaller = require("lib/vc_sleepcaller")
local Sync = require("lib/vc_sync")

local Hooks = { installed = false, missing = {} }

-- A sync request that can't break the rakuyomi call it rides on.
local function request()
    local ok, err = pcall(Sync.request)
    if not ok then logger.warn("volumecovers: sync request failed:", err) end
end

-- The swap itself, separate so a failure anywhere in it falls back.
local function savedCover(doc)
    if not (Store.isEnabled() and SleepCaller.isSleepCaller()) then return nil end
    local path = doc and doc.file and Sync.coverFor(doc.file)
    if not path then return nil end
    local RenderImage = require("ui/renderimage")
    -- A fresh buffer each call: callers scale and free what they get.
    return RenderImage:renderImageFile(path, false)
end

function Hooks.coverHook(original)
    return function(doc, ...)
        local ok, bb = pcall(savedCover, doc)
        if ok and bb then return bb end
        if not ok then logger.warn("volumecovers: cover swap failed:", bb) end
        return original(doc, ...)
    end
end

-- Calls `original`, then asks for a sync; returns what `original` returned.
local function thenSync(original)
    local function pass(...)
        request()
        return ...
    end
    return function(...) return pass(original(...)) end
end

-- The ChapterListing call running right now, if any: { deferred = bool }.
local active

-- LoadingDialog:showAndRun, marked while `active`: the sync waits for it.
local function loadingDialogHook(original)
    local function pass(...)
        request()
        return ...
    end
    return function(...)
        local call = active
        if call then
            call.deferred = true
            -- Only the first dialog of the call carries the request.
            active = nil
            return pass(original(...))
        end
        return original(...)
    end
end

-- A ChapterListing method whose Backend call runs in a subprocess.
local function syncAfterDialog(original)
    return function(...)
        local outer = active
        local call = { deferred = false }
        active = call
        local res = table.pack(pcall(original, ...))
        active = outer
        if not call.deferred then request() end
        if not res[1] then error(res[2], 0) end
        return unpack(res, 2, res.n)
    end
end

-- Rakuyomi's modules, from what its main.lua already loaded. Each function
-- is wrapped on its own, so one renamed by a rakuyomi update turns off only
-- its own trigger; the log names what wasn't found.
local function rakuyomiModule(name)
    local m = package.loaded[name]
    if type(m) == "table" then return m end
    Hooks.missing[#Hooks.missing + 1] = name
    return nil
end

-- Wraps m[name] with wrap(original), or notes it missing.
local function wrapField(m, mname, name, wrap)
    if not m then return end
    if type(m[name]) == "function" then
        m[name] = wrap(m[name])
    else
        Hooks.missing[#Hooks.missing + 1] = mname .. "." .. name
    end
end

-- ChapterListing:downloadChapter: a sync once its callback runs (the
-- chapter is downloaded, or opened from the download).
local function downloadHook(download)
    return function(self, chapter, job, callback, ...)
        local wrapped = callback
        if type(callback) == "function" then
            wrapped = function(...)
                request()
                return callback(...)
            end
        end
        return download(self, chapter, job, wrapped, ...)
    end
end

function Hooks.install()
    if Hooks.installed then return end
    Hooks.installed = true

    local CbzDocument = rakuyomiModule("extensions/CbzDocument")
    wrapField(CbzDocument, "extensions/CbzDocument", "getCoverPageImage", Hooks.coverHook)

    local LoadingDialog = rakuyomiModule("LoadingDialog")
    wrapField(LoadingDialog, "LoadingDialog", "showAndRun", loadingDialogHook)

    local ChapterListing = rakuyomiModule("ChapterListing")
    wrapField(ChapterListing, "ChapterListing", "downloadChapter", downloadHook)
    for _, name in ipairs({ "prunePreloadJobs", "updateChapterList" }) do
        wrapField(ChapterListing, "ChapterListing", name, thenSync)
    end
    wrapField(ChapterListing, "ChapterListing", "revokeChapter", syncAfterDialog)

    local Backend = rakuyomiModule("Backend")
    wrapField(Backend, "Backend", "removeFile", thenSync)

    if #Hooks.missing > 0 then
        logger.warn("volumecovers: rakuyomi functions not found (rakuyomi off or changed):",
            table.concat(Hooks.missing, ", "))
    end
end

return Hooks
