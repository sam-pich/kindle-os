--[[--
Data gathering for the Multi-Page Daily Brief & Command Center:
  1. Cached `dashboard_cache.json` from `home-hub` (Weather, Calendar, Goodreads, Inbox, Flashback, Stats)
  2. Active book + Recent books shelf (up to 4) + reading pace ETA
  3. Local offline reading streak & today's minutes directly from statistics.sqlite3
  4. Cover thumbnail cache (extracted off the first paint)
]]

local BookList = require("ui/widget/booklist")
local DataStorage = require("datastorage")
local DocumentRegistry = require("document/documentregistry")
local HubSync = require("hubsync")
local RenderImage = require("ui/renderimage")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local md5 = require("ffi/sha2").md5
local util = require("util")

local HomeData = {}

local cover_dir = DataStorage:getDataDir() .. "/cache/homescreen"
local stats_db = DataStorage:getSettingsDir() .. "/statistics.sqlite3"
local data_dir_prefix = DataStorage:getFullDataDir() .. "/"

local function isBook(file)
    if util.stringStartsWith(file, data_dir_prefix) or file:find("/koreader/clipboard/", 1, true) then
        return false
    end
    return DocumentRegistry:hasProvider(file)
end

local function cleanAuthors(authors)
    if not authors or authors == "" then return nil end
    return (authors:gsub("\n", ", "))
end

--- Returns up to `limit` most recently read books (active first).
function HomeData.getRecentBooks(bookinfo, limit)
    local out = {}
    local seen = {}
    limit = limit or 4
    for _, item in ipairs(require("readhistory").hist) do
        if not item.dim and not seen[item.file] and isBook(item.file) and lfs.attributes(item.file, "mode") == "file" then
            seen[item.file] = true
            local info = BookList.getBookInfo(item.file)
            local props = bookinfo:getDocProps(item.file, nil, true)
            local book = {
                file = item.file,
                time = item.time,
                title = props.display_title or item.file:match("([^/]+)$"),
                authors = cleanAuthors(props.authors),
                percent = info.percent_finished or 0,
                pages = info.pages,
                status = info.status,
            }
            if info.been_opened then
                book.md5 = BookList.getDocSettings(item.file):readSetting("partial_md5_checksum")
            end
            out[#out + 1] = book
            if #out >= limit then break end
        end
    end
    return out
end

--- Returns the single most recently read unfinished book (or nil).
function HomeData.getActiveBook(bookinfo)
    for _, item in ipairs(require("readhistory").hist) do
        if not item.dim and isBook(item.file) and lfs.attributes(item.file, "mode") == "file" then
            local info = BookList.getBookInfo(item.file)
            if info.status ~= "complete" and info.status ~= "abandoned" then
                local props = bookinfo:getDocProps(item.file, nil, true)
                local book = {
                    file = item.file,
                    time = item.time,
                    title = props.display_title or item.file:match("([^/]+)$"),
                    authors = cleanAuthors(props.authors),
                    percent = info.percent_finished or 0,
                    pages = info.pages,
                }
                if info.been_opened then
                    book.md5 = BookList.getDocSettings(item.file):readSetting("partial_md5_checksum")
                end
                book.eta = HomeData.getBookEta(book)
                return book
            end
        end
    end
    return nil
end

function HomeData.getBookEta(book)
    if not (book and book.md5 and lfs.attributes(stats_db, "mode") == "file") then
        return nil
    end
    local ok_req, SQ3 = pcall(require, "lua-ljsqlite3/init")
    if not ok_req then return nil end
    local ok, conn = pcall(SQ3.open, stats_db, "ro")
    if not ok or not conn then return nil end

    local eta = nil
    pcall(function()
        local stmt = conn:prepare([[
            SELECT book.pages, count(DISTINCT page_stat_data.page), sum(page_stat_data.duration)
            FROM book JOIN page_stat_data ON page_stat_data.id_book = book.id
            WHERE book.md5 = ?;]])
        local row = stmt:reset():bind(book.md5):step()
        local pages = tonumber(row and row[1])
        local read_pages = tonumber(row and row[2])
        local secs = tonumber(row and row[3])
        if pages and read_pages and read_pages >= 5 and secs then
            eta = (1 - (book.percent or 0)) * pages * secs / read_pages
        end
        stmt:close()
    end)
    conn:close()
    return eta
end

--- Compute today's minutes, 7-day minutes & active streak locally (100% offline-capable).
function HomeData.getLocalReadingStats()
    local res = { streak_days = 0, today_mins = 0, week_mins = 0 }
    if lfs.attributes(stats_db, "mode") ~= "file" then
        return res
    end
    local ok_req, SQ3 = pcall(require, "lua-ljsqlite3/init")
    if not ok_req then return res end
    local ok, conn = pcall(SQ3.open, stats_db, "ro")
    if not ok or not conn then return res end

    pcall(function()
        local now = os.time()
        local today_ymd = os.date("%Y-%m-%d", now)
        local week_ymd = os.date("%Y-%m-%d", now - 6 * 86400)
        local stmt = conn:prepare([[
            SELECT date(start_time, 'unixepoch', 'localtime') AS ymd, SUM(duration)
            FROM page_stat_data
            WHERE start_time >= ?
            GROUP BY ymd
            ORDER BY ymd DESC;
        ]])
        stmt:bind(now - 90 * 86400)
        local days = {}
        while true do
            local row = stmt:step()
            if not row then break end
            local ymd = row[1]
            local secs = tonumber(row[2]) or 0
            if ymd and secs >= 60 then
                days[ymd] = secs
            end
            if ymd == today_ymd then
                res.today_mins = math.floor(secs / 60 + 0.5)
            end
            if ymd and ymd >= week_ymd then
                res.week_mins = res.week_mins + math.floor(secs / 60 + 0.5)
            end
        end
        stmt:close()

        -- Count consecutive days starting today or yesterday
        local offset = days[today_ymd] and 0 or 1
        local streak = 0
        while offset < 90 do
            local d = os.date("%Y-%m-%d", now - offset * 86400)
            if days[d] then
                streak = streak + 1
                offset = offset + 1
            else
                break
            end
        end
        res.streak_days = streak
    end)
    conn:close()
    return res
end

-- Covers ---------------------------------------------------------------

local function coverPath(file)
    local size = lfs.attributes(file, "size") or 0
    return cover_dir .. "/" .. md5(file .. size)
end

function HomeData.getCachedCover(file)
    local base = coverPath(file)
    if lfs.attributes(base .. ".png", "mode") == "file" then
        return base .. ".png"
    elseif lfs.attributes(base .. ".none", "mode") == "file" then
        return false
    end
end

function HomeData.extractCover(file, max_w, max_h)
    util.makePath(cover_dir)
    local base = coverPath(file)
    local BookInfo = require("apps/filemanager/filemanagerbookinfo")
    local ok, bb = pcall(BookInfo.getCoverImage, BookInfo, nil, file)
    if ok and bb then
        local w, h = bb:getWidth(), bb:getHeight()
        local scale = math.min(max_w / w, max_h / h, 1)
        if scale < 1 then
            bb = RenderImage:scaleBlitBuffer(bb, math.floor(w * scale + 0.5), math.floor(h * scale + 0.5), true)
        end
        local written = bb:writeToFile(base .. ".png", "png")
        bb:free()
        if written then return end
    elseif not ok then
        logger.warn("homescreen: cover extraction failed for", file, bb)
    end
    local marker = io.open(base .. ".none", "w")
    if marker then marker:close() end
end

-- Dashboard Hub Cache --------------------------------------------------

function HomeData.getDashboard()
    return HubSync.readDashboardCache()
end

return HomeData
