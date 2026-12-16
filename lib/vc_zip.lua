--[[
Reads the comment stored at the end of a zip file. Rakuyomi writes each
downloaded chapter's identity there as JSON:
    {"source_id":"en.weebcentral","manga_id":"/series/...","chapter_id":"/chapters/..."}
Reading it touches only the file's last bytes, so it's cheap even for a
folder of chapters.

Pure Lua (io only), so it runs in the unit tests.
]]

local M = {}

-- A zip's "end of central directory" record is 22 bytes plus a comment of
-- at most 65535 bytes, so it always sits within the last 65557 bytes.
local TAIL = 65557

function M.readComment(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    if not size or size < 22 then f:close() return nil end
    local from = math.max(0, size - TAIL)
    f:seek("set", from)
    local tail = f:read("*a")
    f:close()
    if not tail then return nil end
    -- The last "PK\5\6" signature is the real record.
    local at
    local i = 1
    while true do
        local j = tail:find("PK\5\6", i, true)
        if not j then break end
        at = j
        i = j + 1
    end
    if not at or #tail < at + 21 then return nil end
    local lo, hi = tail:byte(at + 20, at + 21)
    local len = lo + hi * 256
    local comment = tail:sub(at + 22, at + 21 + len)
    if #comment ~= len then return nil end
    return comment
end

-- The comment decoded with `decode` (a JSON decoder such as rapidjson.decode),
-- if it carries rakuyomi's three ids.
function M.readRakuyomiIds(path, decode)
    local comment = M.readComment(path)
    if not comment or comment == "" then return nil end
    local ok, ids = pcall(decode, comment)
    if ok and type(ids) == "table" and ids.source_id and ids.manga_id and ids.chapter_id then
        return ids
    end
    return nil
end

return M
