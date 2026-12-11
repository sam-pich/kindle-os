#!/mnt/us/koreader/luajit
--[[--
Extracts all KOReader highlights/notes (.sdr), Vocabulary Builder words, and
daily reading statistics (statistics.sqlite3) into /tmp/knowledge_payload.json.
Runs strictly in background subprocess from lan_sync.sh.
]]

package.path = "/mnt/us/koreader/?.lua;/mnt/us/koreader/common/?.lua;/mnt/us/koreader/frontend/?.lua;" .. package.path
package.cpath = "/mnt/us/koreader/common/?.so;/mnt/us/koreader/libs/lib?.so;/mnt/us/koreader/libs/?.so;/mnt/us/koreader/?.so;" .. package.cpath

local lfs = require("libs/libkoreader-lfs")
local json = require("rapidjson")
local ok_sq, SQ3 = pcall(require, "lua-ljsqlite3/init")

local BOOKS_ROOT = "/mnt/us/books"
local SETTINGS_DIR = "/mnt/us/koreader/settings"
local OUT_PATH = arg[1] or "/tmp/knowledge_payload.json"

local highlights = {}
local vocab = {}
local reading_days = {}

local function parseIsoOrEpoch(val)
    if type(val) == "number" then return math.floor(val) end
    if type(val) == "string" then
        local y, m, d, H, M, S = val:match("(%d+)-(%d+)-(%d+)[ T](%d+):(%d+):(%d+)")
        if y then
            return os.time{ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = tonumber(H), min = tonumber(M), sec = tonumber(S) }
        end
    end
    return os.time()
end

local function scanDir(dir, depth)
    if depth > 4 then return end
    if lfs.attributes(dir, "mode") ~= "directory" then return end
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local full = dir .. "/" .. entry
            local mode = lfs.attributes(full, "mode")
            if mode == "directory" then
                if entry:sub(-4) == ".sdr" then
                    for inner in lfs.dir(full) do
                        if inner:match("^metadata%..*%.lua$") then
                            local ok, doc = pcall(dofile, full .. "/" .. inner)
                            if ok and type(doc) == "table" then
                                local props = doc.doc_props or {}
                                local title = props.title or entry:gsub("%.sdr$", "")
                                local author = props.authors or ""
                                if type(author) == "table" then author = table.concat(author, ", ") end
                                author = tostring(author):gsub("\n", ", ")
                                local md5 = doc.partial_md5_checksum or ""

                                local anns = doc.annotations
                                if type(anns) == "table" then
                                    for _, a in ipairs(anns) do
                                        if type(a) == "table" and a.text and a.text ~= "" then
                                            highlights[#highlights + 1] = {
                                                book_title = title,
                                                book_author = author,
                                                book_md5 = md5,
                                                chapter = a.chapter or "",
                                                quote = a.text,
                                                note = a.note or "",
                                                page = tostring(a.pageno or a.page or ""),
                                                created_at = parseIsoOrEpoch(a.datetime),
                                            }
                                        end
                                    end
                                end
                                -- Legacy bookmarks table fallback
                                if (not anns or #anns == 0) and type(doc.bookmarks) == "table" then
                                    for _, b in ipairs(doc.bookmarks) do
                                        if type(b) == "table" and b.notes and b.notes ~= "" then
                                            highlights[#highlights + 1] = {
                                                book_title = title,
                                                book_author = author,
                                                book_md5 = md5,
                                                chapter = b.chapter or "",
                                                quote = b.notes,
                                                note = b.text or "",
                                                page = tostring(b.page or ""),
                                                created_at = parseIsoOrEpoch(b.datetime),
                                            }
                                        end
                                    end
                                end
                            end
                        end
                    end
                else
                    scanDir(full, depth + 1)
                end
            end
        end
    end
end

pcall(scanDir, BOOKS_ROOT, 0)

-- Extract Vocabulary Builder DB
if ok_sq then
    local vdb = SETTINGS_DIR .. "/vocabulary_builder.sqlite3"
    if lfs.attributes(vdb, "mode") == "file" then
        local ok_c, conn = pcall(SQ3.open, vdb, "ro")
        if ok_c and conn then
            pcall(function()
                local stmt = conn:prepare([[
                    SELECT v.word, COALESCE(t.name, ''), COALESCE(v.prev_context, ''), COALESCE(v.next_context, ''),
                           COALESCE(v.create_time, 0), COALESCE(v.review_count, 0), COALESCE(v.due_time, 0)
                    FROM vocabulary v LEFT JOIN title t ON v.title_id = t.id
                    ORDER BY v.create_time DESC LIMIT 1000;
                ]])
                while true do
                    local row = stmt:step()
                    if not row then break end
                    local w = tostring(row[1] or "")
                    if w ~= "" then
                        local pc = tostring(row[3] or "")
                        local nc = tostring(row[4] or "")
                        local ctx = (pc ~= "" or nc ~= "") and (pc .. " **" .. w .. "** " .. nc) or ""
                        vocab[#vocab + 1] = {
                            word = w,
                            book_title = tostring(row[2] or ""),
                            prev_context = pc,
                            next_context = nc,
                            context = ctx,
                            created_at = tonumber(row[5]) or 0,
                            review_count = tonumber(row[6]) or 0,
                            due_at = tonumber(row[7]) or 0,
                        }
                    end
                end
                stmt:close()
            end)
            conn:close()
        end
    end

    -- Extract daily reading stats (last 90 days)
    local sdb = SETTINGS_DIR .. "/statistics.sqlite3"
    if lfs.attributes(sdb, "mode") == "file" then
        local ok_c, conn = pcall(SQ3.open, sdb, "ro")
        if ok_c and conn then
            pcall(function()
                local cutoff = os.time() - 90 * 86400
                local stmt = conn:prepare([[
                    SELECT date(start_time, 'unixepoch', 'localtime') AS ymd,
                           SUM(duration) AS secs,
                           COUNT(*) AS pages
                    FROM page_stat_data
                    WHERE start_time >= ?
                    GROUP BY ymd
                    ORDER BY ymd DESC;
                ]])
                stmt:bind(cutoff)
                while true do
                    local row = stmt:step()
                    if not row then break end
                    if row[1] then
                        reading_days[#reading_days + 1] = {
                            ymd = tostring(row[1]),
                            seconds = tonumber(row[2]) or 0,
                            pages = tonumber(row[3]) or 0,
                        }
                    end
                end
                stmt:close()
            end)
            conn:close()
        end
    end
end

local payload = {
    highlights = highlights,
    vocab = vocab,
    reading_days = reading_days,
    extracted_at = os.time(),
}

local f = assert(io.open(OUT_PATH, "w"))
f:write(json.encode(payload))
f:close()
