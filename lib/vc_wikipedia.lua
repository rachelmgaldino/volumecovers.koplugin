--[[
English Wikipedia: finds the page that lists a series' volumes and chapters.

The network is passed in as `get(url) -> ok, decoded_json_or_error`, so the
matching runs in the unit tests against saved responses.

"No match" and "couldn't ask" are kept apart: findVolumeList and
volumeListFromPage return nil plus an error text when a request failed
before a full match turned up, so the caller retries later instead of
saving "no match" for a week.
]]

local Wikitext = require("lib/vc_wikitext")

local M = {}

M.API = "https://en.wikipedia.org/w/api.php"

-- Most pages fetched while looking for one series' volume list.
M.MAX_FETCHES = 6

local function urlEncode(s)
    return (s:gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end

-- A page query response -> title, wikitext (nil when the page is missing).
function M.pageContent(json)
    local page = json and json.query and json.query.pages and json.query.pages[1]
    if not page or page.missing then return nil end
    local rev = page.revisions and page.revisions[1]
    local content = rev and rev.slots and rev.slots.main and rev.slots.main.content
    return page.title, content
end

-- A search response -> list of page titles, best first.
function M.searchTitles(json)
    local out = {}
    local results = json and json.query and json.query.search or {}
    for _, r in ipairs(results) do out[#out + 1] = r.title end
    return out
end

function M.pageUrl(title)
    return M.API .. "?action=query&prop=revisions&rvprop=content&rvslots=main"
        .. "&redirects=1&format=json&formatversion=2&titles=" .. urlEncode(title)
end

function M.searchUrl(query)
    return M.API .. "?action=query&list=search&format=json&formatversion=2&srlimit=5&srsearch="
        .. urlEncode(query)
end

function M.search(get, query)
    local ok, json = get(M.searchUrl(query))
    if not ok then return nil, json end
    return M.searchTitles(json)
end

-- title, wikitext; nil when the page is missing; false, error text when
-- the request failed.
function M.fetch(get, title)
    local ok, json = get(M.pageUrl(title))
    if not ok then return false, json or "request failed" end
    return M.pageContent(json)
end

local function hasChapters(volumes)
    for _, v in ipairs(volumes) do
        if v.first then return true end
    end
    return false
end

-- Reads one page and, if it lists volumes, returns
-- { page = title, volumes = parseVolumes(...) }. Follows the page's own
-- pointer to a separate volume list ("volume_list" / "List of X chapters").
local function tryPage(get, title, state)
    if state.tried[title] or state.fetches >= M.MAX_FETCHES then return nil end
    state.tried[title] = true
    state.fetches = state.fetches + 1
    local real_title, text = M.fetch(get, title)
    if real_title == false then
        state.failed = state.failed or text
        return nil
    end
    if not text then return nil end
    state.tried[real_title] = true
    local volumes = Wikitext.parseVolumes(text)
    if hasChapters(volumes) then
        return { page = real_title, volumes = volumes }
    end
    if #volumes > 0 and not state.partial then
        state.partial = { page = real_title, volumes = volumes }
    end
    local link = Wikitext.volumeListLink(text)
    if link then return tryPage(get, link, state) end
    return nil
end

-- What a search ends with when no page had chapters: nil plus the error
-- if any request failed (a failed page might have been the match), else
-- the volumes-only page, if any.
local function settle(state)
    if state.failed then return nil, state.failed end
    return state.partial
end

-- The best volume list for `series_title`:
--   { page = "List of Frieren chapters", volumes = {...} } with chapters, or
--   a page that lists volumes without chapters (volumes have no `first`), or
--   nil (no match), or nil, error text (a request failed).
-- Order tried: "List of <title> chapters", then search results for
-- "<title> manga", each followed to its own volume-list page if it has one.
function M.findVolumeList(get, series_title)
    local state = { tried = {}, fetches = 0 }
    local found = tryPage(get, "List of " .. series_title .. " chapters", state)
    if found then return found end
    local titles, err = M.search(get, series_title .. " manga")
    if not titles then state.failed = state.failed or err or "search failed" end
    for _, t in ipairs(titles or {}) do
        found = tryPage(get, t, state)
        if found then return found end
    end
    return settle(state)
end

-- A chosen page (from the "Fix Wikipedia match" picker), same result shape.
function M.volumeListFromPage(get, title)
    local state = { tried = {}, fetches = 0 }
    local found = tryPage(get, title, state)
    if found then return found end
    return settle(state)
end

return M
