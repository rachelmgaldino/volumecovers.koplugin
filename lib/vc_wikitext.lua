--[[
Reads the parts of a Wikipedia article's wikitext that list manga volumes
and the chapters in each.

Manga articles list volumes with the {{Graphic novel list}} template, one
per volume. Its VolumeNumber parameter is the volume, and its ChapterList /
ChapterListCol1 / ChapterListCol2 parameters usually hold
{{Numbered list|start=N|item|item|...}}, where N is the first chapter's
number and each item is one chapter. Some articles list volumes without
chapters; those volumes come back with no `first`.

HTML comments (<!-- ... -->) are removed before parsing: editors park
unreleased volumes there (Dandadan's list has volumes 27 to 29 commented
out, with "?" release dates), and a comment can also hold a stray "|" or
sit alone on a chapter line. MediaWiki doesn't render them, so neither do
we.

Each volume also gets its release date, when it can be read, so a volume
announced with a future date isn't taken as released (vc_volmap): the
original (Japanese) date, OriginalRelDate or RelDate depending on the page,
else LicensedRelDate when the page gives no original one.

Pure Lua (plus vc_num), so it runs in the unit tests.
]]

local Num = require("lib/vc_num")

local M = {}

local MONTHS = {
    january = 1, february = 2, march = 3, april = 4, may = 5, june = 6, july = 7,
    august = 8, september = 9, october = 10, november = 11, december = 12,
    jan = 1, feb = 2, mar = 3, apr = 4, jun = 6, jul = 7, aug = 8, sep = 9,
    sept = 9, oct = 10, nov = 11, dec = 12,
}

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- The text without its HTML comments. A comment that never closes runs to
-- the end of the text, as MediaWiki treats it.
function M.stripComments(text)
    local out = {}
    local pos = 1
    while true do
        local s = text:find("<!--", pos, true)
        if not s then
            out[#out + 1] = text:sub(pos)
            break
        end
        out[#out + 1] = text:sub(pos, s - 1)
        local e = text:find("-->", s + 4, true)
        if not e then break end
        pos = e + 3
    end
    return table.concat(out)
end

-- Index of the last character of the template that opens with "{{" at `s`,
-- counting nested {{ }} pairs. Nil if it never closes.
function M.matchBraces(text, s)
    local depth = 0
    local i = s
    while true do
        local j = text:find("[{}]", i)
        if not j then return nil end
        local two = text:sub(j, j + 1)
        if two == "{{" then
            depth = depth + 1
            i = j + 2
        elseif two == "}}" then
            depth = depth - 1
            i = j + 2
            if depth == 0 then return j + 1 end
        else
            i = j + 1
        end
    end
end

-- Every {{Name ...}} whose trimmed name matches `name_pattern`, as the text
-- between the outer braces. A matching template's insides are not searched
-- again (call this on the returned body for nested ones).
function M.findTemplates(text, name_pattern)
    local out = {}
    local pos = 1
    while true do
        local s = text:find("{{", pos, true)
        if not s then break end
        local name = text:match("^{{%s*([^|}\n]-)%s*[|}\n]", s)
        if name and name:match(name_pattern) then
            local stop = M.matchBraces(text, s)
            if not stop then break end
            out[#out + 1] = text:sub(s + 2, stop - 2)
            pos = stop + 1
        else
            pos = s + 2
        end
    end
    return out
end

-- Splits a template body on its top-level "|" (pipes inside nested {{ }} or
-- [[ ]] stay in their argument). args[1] is the template name.
function M.splitArgs(body)
    local args = {}
    local depth_t, depth_l = 0, 0
    local start, i = 1, 1
    while true do
        local j = body:find("[{}%[%]|]", i)
        if not j then break end
        local two = body:sub(j, j + 1)
        if two == "{{" then
            depth_t = depth_t + 1
            i = j + 2
        elseif two == "}}" then
            depth_t = depth_t - 1
            i = j + 2
        elseif two == "[[" then
            depth_l = depth_l + 1
            i = j + 2
        elseif two == "]]" then
            depth_l = depth_l - 1
            i = j + 2
        elseif body:sub(j, j) == "|" and depth_t == 0 and depth_l == 0 then
            args[#args + 1] = body:sub(start, j - 1)
            start = j + 1
            i = j + 1
        else
            i = j + 1
        end
    end
    args[#args + 1] = body:sub(start)
    return args
end

-- "key = value" -> key, value (both trimmed); a positional argument -> nil.
function M.namedArg(arg)
    local key, value = arg:match("^%s*([%w_][%w_ ]-)%s*=(.*)$")
    if key then return key, trim(value) end
    return nil
end

-- First and last chapter numbers covered by one {{Numbered list}} body.
local function numberedListRange(body)
    local args = M.splitArgs(body)
    local start, count = 1, 0
    for k = 2, #args do
        local key, value = M.namedArg(args[k])
        if key then
            if key == "start" then start = Num.finite(value:match("^%d+")) or start end
        elseif trim(args[k]) ~= "" then
            count = count + 1
        end
    end
    if count == 0 then return nil end
    return start, start + count - 1
end

-- A release date as "YYYY-MM-DD", from the forms the volume lists use:
-- "June 4, 2021", "4 June 2021", "2021-06-04", {{Start date|2021|6|4}},
-- and the partial "June 2021" and "2021". A missing day counts as the
-- month's last, a missing month as December: a partial date is never
-- earlier than the real one, so a volume due "June 2027" isn't taken as out
-- on June 1. Anything else ("?", "TBA", an empty field) gives nil: unknown.
-- The field ends at its first <ref>, footnote templates ({{efn}}, {{sfn}},
-- {{r}}, {{cite ...}}) are skipped (they can hold other dates), and the
-- leftmost date wins ("4 June 2021, reissued December 10, 2027" is
-- 2021-06-04).
local DAYS = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }

local function ymd(y, m, d)
    y, m, d = Num.finite(y), Num.finite(m), Num.finite(d)
    if not y then return nil end
    m = m or 12
    if m < 1 or m > 12 then return nil end
    local last = DAYS[m]
    if m == 2 and (y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0)) then last = 29 end
    d = d or last
    if d < 1 or d > last then return nil end
    return string.format("%04d-%02d-%02d", y, m, d)
end

local function month(word) return word and MONTHS[word:lower()] end

-- Footnotes dropped and {{Start date|Y|M|D}} written as "Y-M-D"; any other
-- template is left as it is (a date inside it is still read).
local function plain(text)
    return (text:gsub("%b{}", function(t)
        local args = M.splitArgs(t:sub(3, -3))
        local name = trim(args[1] or ""):lower()
        if name:match("^efn") or name:match("^sfn") or name:match("^refn") or name == "r"
                or name:match("^cite") or name == "notetag" then
            return " "
        end
        if name == "start date" then
            local pos = {}
            for k = 2, #args do
                if not M.namedArg(args[k]) then pos[#pos + 1] = trim(args[k]) end
            end
            if pos[1] then return " " .. table.concat(pos, "-", 1, math.min(#pos, 3)) .. " " end
        end
        return t
    end))
end

-- Each form: a pattern and how its captures become a date.
local DATE_FORMS = {
    { "(%d%d%d%d)%-(%d%d?)%-(%d%d?)", function(y, m, d) return ymd(y, m, d) end },
    { "(%d%d%d%d)%-(%d%d?)%f[^%d%-]", function(y, m) return ymd(y, m) end },
    { "(%a+)%.?%s+(%d%d?),?%s+(%d%d%d%d)", function(mo, d, y) return month(mo) and ymd(y, month(mo), d) end },
    { "(%d%d?)%s+(%a+)%.?,?%s+(%d%d%d%d)", function(d, mo, y) return month(mo) and ymd(y, month(mo), d) end },
    { "(%a+)%.?,?%s+(%d%d%d%d)", function(mo, y) return month(mo) and ymd(y, month(mo)) end },
    { "^%s*(%d%d%d%d)%s*$", function(y) return ymd(y) end },
}

function M.parseDate(value)
    if type(value) ~= "string" then return nil end
    value = plain(value:match("^(.-)<[Rr][Ee][Ff]") or value)
    local best_at, best
    for _, form in ipairs(DATE_FORMS) do
        local init = 1
        while true do
            local found = { value:find(form[1], init) }
            local at = found[1]
            if not at or (best_at and at >= best_at) then break end
            local date = form[2](unpack(found, 3))
            if date then
                best_at, best = at, date
                break
            end
            init = at + 1
        end
    end
    return best
end

-- { {num = 1, first = 1, last = 6, date = "2021-06-04"}, ... } in page
-- order. `first`/`last` are nil for a volume listed without chapters,
-- `date` when the release date can't be read.
function M.parseVolumes(text)
    text = M.stripComments(text)
    local volumes = {}
    for _, body in ipairs(M.findTemplates(text, "^[Gg]raphic novel list$")) do
        local num, first, last, original, licensed, has_original
        local args = M.splitArgs(body)
        for k = 2, #args do
            local key, value = M.namedArg(args[k])
            if key == "VolumeNumber" then
                num = Num.finite(value:match("^%d+%.?%d*"))
            elseif key == "OriginalRelDate" or key == "RelDate" then
                has_original, original = true, value
            elseif key == "LicensedRelDate" then
                licensed = value
            elseif key and key:match("^ChapterList") then
                for _, list in ipairs(M.findTemplates(value, "^[Nn]umbered list$")) do
                    local a, b = numberedListRange(list)
                    if a then
                        if not first or a < first then first = a end
                        if not last or b > last then last = b end
                    end
                end
            end
        end
        if num then
            -- The English date only when the volume has no original-date
            -- field at all; an original field that is empty or can't be read
            -- ("?", "TBA") means unknown, which counts as released.
            local date
            if has_original then date = M.parseDate(original) else date = M.parseDate(licensed) end
            volumes[#volumes + 1] = { num = num, first = first, last = last, date = date }
        end
    end
    return volumes
end

-- The page that holds this series' volume list, when the article points
-- elsewhere: the infobox's `volume_list` parameter, else the first
-- "List of ... chapters" link.
function M.volumeListLink(text)
    text = M.stripComments(text)
    local value = text:match("|[ \t]*volume_list[ \t]*=[ \t]*([^\n|}]+)")
    if value then
        value = trim(value:gsub("%[%[", ""):gsub("%]%]", ""))
        if value ~= "" then return value end
    end
    local link = text:match("%[%[(List of [^%]|#]- chapters)[%]|#]")
        or text:match("{{%s*[Mm]ain%s*|%s*(List of [^}|#]- chapters)%s*[}|#]")
    return link
end

return M
