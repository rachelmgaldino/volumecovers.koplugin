--[[
HTTP for volumecovers: JSON requests and file downloads, with timeouts.

Same building blocks as KOReader's own network code (socket.http through
socketutil, which handles https and timeouts). Called only from the
background process or from a menu action the user started, never on the
main thread unasked, and never turns Wi-Fi on: callers check
NetworkMgr:isConnected() first.
]]

local http = require("socket.http")
local socket = require("socket")
local socketutil = require("socketutil")
local rapidjson = require("rapidjson")
local logger = require("logger")

local M = {}

-- A plain client name (no personal details), as MangaDex and Wikipedia ask
-- automated clients to identify themselves.
M.USER_AGENT = "volumecovers.koplugin (KOReader plugin)"

local function request(url, timeout, maxtime)
    local sink = {}
    socketutil:set_timeout(timeout or 10, maxtime or 30)
    local code, headers, status = socket.skip(1, http.request({
        url = url,
        method = "GET",
        headers = { ["User-Agent"] = M.USER_AGENT, ["Accept"] = "*/*" },
        sink = socketutil.table_sink(sink),
    }))
    socketutil:reset_timeout()
    if type(code) ~= "number" or code < 200 or code > 299 or not headers then
        return false, tostring(status or code)
    end
    local body = table.concat(sink)
    local length = headers["content-length"] and tonumber(headers["content-length"])
    if length and #body ~= length then return false, "incomplete download" end
    return true, body
end

-- get(url) -> true, decoded table | false, error text
function M.getJson(url)
    local ok, body = request(url, 10, 30)
    if not ok then
        logger.warn("volumecovers: request failed:", url, body)
        return false, body
    end
    local decoded_ok, json = pcall(rapidjson.decode, body)
    if not decoded_ok or type(json) ~= "table" then
        logger.warn("volumecovers: not JSON:", url)
        return false, "not JSON"
    end
    return true, json
end

-- Whether `body` starts like an image KOReader can draw: JPEG, PNG, WebP
-- or GIF. A server can answer 200 with an HTML page (a bot check, a
-- hotlink block), which must not be saved as a cover.
function M.isImage(body)
    if type(body) ~= "string" then return false end
    return body:sub(1, 2) == "\255\216"
        or body:sub(1, 4) == "\137PNG"
        or (body:sub(1, 4) == "RIFF" and body:sub(9, 12) == "WEBP")
        or body:sub(1, 4) == "GIF8"
end

-- Saves url to path; written to path .. ".part" first, then renamed, so a
-- half-finished file never looks like a cover. Only an image is saved.
function M.download(url, path)
    local ok, body = request(url, 15, 120)
    if not ok then
        logger.warn("volumecovers: download failed:", url, body)
        return false
    end
    if not M.isImage(body) then
        logger.warn("volumecovers: download is not an image, not saved:", url)
        return false
    end
    local part = path .. ".part"
    local f = io.open(part, "wb")
    if not f then return false end
    f:write(body)
    f:close()
    os.remove(path)
    return os.rename(part, path) and true or false
end

return M
