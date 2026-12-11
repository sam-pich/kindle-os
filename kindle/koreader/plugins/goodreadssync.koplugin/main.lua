--[[--
Overhauled Goodreads & LAN Hub sync plugin for KOReader.

Key improvements over the legacy implementation:
  * ZERO UI-thread networking: never imports or calls `socket.http`; all network I/O runs
    asynchronously in a forked child process via `HubSync` (`/mnt/us/koreader/bin/lan_sync.sh`).
  * Store-and-forward via `home-hub` (`http://192.168.1.50:47770`): flushes in <30 ms on LAN even
    when the desktop PC (`192.168.1.93`) is asleep; `home-hub` relays to the PC when it wakes.
  * Coalesced queue: deduplicates repeated close/suspend snapshots per book `md5` so the queue
    stays tiny while never dropping a `complete` status transition.
  * Automatic Zero-Drift LAN Time Sync: every `NetworkConnected` event syncs system time + hardware
    RTC (`hwclock -u -w`) against `home-hub` in the background.
]]

local DataStorage = require("datastorage")
local HubSync = require("hubsync")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local json = require("rapidjson")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local T = require("ffi/util").template
local _ = require("gettext")

local QUEUE = DataStorage:getSettingsDir() .. "/goodreadssync_queue.jsonl"
local SETTINGS_KEY = "goodreadssync"
local DEFAULT_HUB = "http://192.168.1.50:47770"

local GoodreadsSync = WidgetContainer:extend{
    name = "goodreadssync",
    is_doc_only = false,
}

local last_capture_md5 = nil
local last_capture_ts = 0

function GoodreadsSync:init()
    self.settings = G_reader_settings:readSetting(SETTINGS_KEY, {})
    if self.settings.enabled == nil then
        self.settings.enabled = true
    end
    if not self.settings.server or self.settings.server == "" or self.settings.server:find("192%.168%.1%.93", 1) then
        self.settings.server = DEFAULT_HUB
        self:saveSettings()
    end
    HubSync.writeAuthEnv()
    self.ui.menu:registerToMainMenu(self)
end

function GoodreadsSync:saveSettings()
    G_reader_settings:saveSetting(SETTINGS_KEY, self.settings)
    HubSync.writeAuthEnv()
end

-- Snapshot --------------------------------------------------------------

function GoodreadsSync:snapshot()
    local ui = self.ui
    if not (ui and ui.document and ui.doc_settings) then
        return nil
    end
    if util.stringStartsWith(ui.document.file, DataStorage:getFullDataDir() .. "/") then
        return nil
    end
    local ds = ui.doc_settings
    local props = ds:readSetting("doc_props") or {}
    local summary = ds:readSetting("summary") or {}
    local md5 = ds:readSetting("partial_md5_checksum")
    if not md5 and ui.document.getPartialMd5 then
        md5 = ui.document:getPartialMd5()
    end
    if not md5 then
        return nil
    end

    local pages = ds:readSetting("doc_pages")
    local ok_count, count = pcall(ui.document.getPageCount, ui.document)
    if ok_count and count and count > 0 then
        pages = count
    end
    local percent = ds:readSetting("percent_finished") or 0
    if pages and pages > 0 then
        local ok_page, page = pcall(ui.document.getCurrentPage, ui.document)
        if ok_page and page and page > 0 then
            percent = math.min(page / pages, 1)
        end
    end

    return {
        sent_at = os.time(),
        md5 = md5,
        title = props.title,
        authors = props.authors,
        identifiers = props.identifiers,
        percent = percent,
        pages = pages,
        status = summary.status,
        rating = summary.rating,
    }
end

local function readQueueItems()
    local items = {}
    local file = io.open(QUEUE, "r")
    if not file then
        return items
    end
    for line in file:lines() do
        if line:match("%S") then
            local ok, parsed = pcall(json.decode, line)
            if ok and type(parsed) == "table" and parsed.md5 then
                items[#items + 1] = { raw = line, obj = parsed }
            end
        end
    end
    file:close()
    return items
end

local function writeQueueLines(lines)
    if #lines == 0 then
        os.remove(QUEUE)
        return
    end
    local tmp = QUEUE .. ".tmp"
    local file = io.open(tmp, "w")
    if not file then
        logger.warn("goodreadssync: cannot write queue", tmp)
        return
    end
    file:write(table.concat(lines, "\n"), "\n")
    file:close()
    os.rename(tmp, QUEUE)
end

--- Append or coalesce snapshot in local JSONL queue (strictly local disk, <1 ms).
function GoodreadsSync:enqueue(snapshot)
    if not snapshot or not snapshot.md5 then
        return false
    end
    local existing = readQueueItems()
    local kept = {}
    for _, entry in ipairs(existing) do
        local o = entry.obj
        if o.md5 == snapshot.md5 then
            local same_state = (o.status == snapshot.status)
                and (o.rating == snapshot.rating)
                and (math.abs((tonumber(o.percent) or 0) - (tonumber(snapshot.percent) or 0)) < 0.002)
            if same_state and math.abs((tonumber(snapshot.sent_at) or 0) - (tonumber(o.sent_at) or 0)) < 600 then
                return false -- identical recent snapshot already queued
            end
            -- Preserve explicit 'complete' transition if a later open happened; coalesce intermediate progress
            if o.status == "complete" and snapshot.status ~= "complete" then
                kept[#kept + 1] = entry.raw
            end
        else
            kept[#kept + 1] = entry.raw
        end
    end
    kept[#kept + 1] = json.encode(snapshot)
    writeQueueLines(kept)
    logger.dbg("goodreadssync: queued coalesced snapshot", snapshot.md5)
    return true
end

function GoodreadsSync:captureOnce(trigger_flush)
    if not self.settings.enabled then
        return
    end
    local snap = self:snapshot()
    if not snap then
        return
    end
    local now = os.time()
    if last_capture_md5 == snap.md5 and (now - last_capture_ts) <= 3 then
        return -- suppress duplicate CloseDocument + CloseWidget burst
    end
    last_capture_md5 = snap.md5
    last_capture_ts = now
    self:enqueue(snap)
    if trigger_flush and NetworkMgr:isWifiOn() then
        HubSync.run("flush")
    end
end

-- Library backfill ------------------------------------------------------

function GoodreadsSync:librarySnapshots(recent_days)
    local dir = self.settings.library_dir or "/mnt/us/books"
    local cutoff = os.time() - (recent_days or 30) * 86400
    local last_open = {}

    local ok_sql, SQ3 = pcall(require, "lua-ljsqlite3/init")
    local stats_db = DataStorage:getSettingsDir() .. "/statistics.sqlite3"
    if ok_sql and lfs.attributes(stats_db, "mode") == "file" then
        local ok_conn, conn = pcall(SQ3.open, stats_db, "ro")
        if ok_conn and conn then
            local res = conn:exec("SELECT md5, last_open FROM book WHERE md5 IS NOT NULL")
            conn:close()
            if res then
                for i = 1, #res[1] do
                    last_open[res[1][i]] = tonumber(res[2][i])
                end
            end
        end
    end

    local snapshots = {}
    if lfs.attributes(dir, "mode") ~= "directory" then
        return snapshots
    end
    for entry in lfs.dir(dir) do
        if entry:sub(-4) == ".sdr" then
            local sdr = dir .. "/" .. entry
            for inner in lfs.dir(sdr) do
                if inner:match("^metadata%..*%.lua$") then
                    local ok, doc = pcall(dofile, sdr .. "/" .. inner)
                    if ok and type(doc) == "table" then
                        local md5 = doc.partial_md5_checksum
                        local props = doc.doc_props or {}
                        local summary = doc.summary or {}
                        local opened = md5 and last_open[md5]
                        local status = summary.status
                        local recent = opened and opened >= cutoff
                        if md5 and (recent or status == "complete") then
                            snapshots[#snapshots + 1] = {
                                sent_at = os.time(),
                                last_open = opened,
                                backfill = true,
                                md5 = md5,
                                title = props.title,
                                authors = props.authors,
                                identifiers = props.identifiers,
                                percent = doc.percent_finished or 0,
                                pages = doc.doc_pages,
                                status = status,
                                rating = summary.rating,
                            }
                        end
                    end
                end
            end
        end
    end
    return snapshots
end

function GoodreadsSync:backfill(recent_days)
    if not self.settings.enabled then
        return 0, 0
    end
    local snapshots = self:librarySnapshots(recent_days)
    local added = 0
    for _, snap in ipairs(snapshots) do
        if self:enqueue(snap) then
            added = added + 1
        end
    end
    HubSync.pulseSync()
    UIManager:show(InfoMessage:new{
        text = T(_("Queued %1 book(s) (%2 matched criteria) — syncing in background."), added, #snapshots),
        timeout = 3,
    })
    return added, #snapshots
end

-- Events ----------------------------------------------------------------

function GoodreadsSync:onCloseDocument()
    self:captureOnce(true)
end

function GoodreadsSync:onCloseWidget()
    if self.ui and self.ui.document then
        self:captureOnce(true)
    end
end

function GoodreadsSync:onSuspend()
    self:captureOnce(false)
    HubSync.onSuspend()
end

function GoodreadsSync:onNetworkConnected()
    HubSync.onNetworkConnected()
end

-- Menu ------------------------------------------------------------------

function GoodreadsSync:menuItems()
    local items = {
        {
            text_func = function()
                local q = HubSync.queueCount()
                local last_ok = G_reader_settings:readSetting("hubsync_last_ok")
                local suffix = q > 0 and T(_(" (%1 queued)"), q) or ""
                if last_ok then
                    suffix = suffix .. " · " .. os.date("%H:%M", last_ok)
                end
                return _("Sync now (Time + Dashboard + Goodreads)") .. suffix
            end,
            callback = function()
                if self.ui and self.ui.document then
                    self:enqueue(self:snapshot())
                end
                HubSync.pulseSync()
                UIManager:show(InfoMessage:new{
                    text = _("Syncing with LAN Hub in background…"),
                    timeout = 2,
                })
            end,
        },
        {
            text = _("Sync whole library (last 30 days)"),
            keep_menu_open = false,
            callback = function() self:backfill(30) end,
        },
        {
            text = _("Enabled"),
            checked_func = function() return self.settings.enabled end,
            callback = function()
                self.settings.enabled = not self.settings.enabled
                self:saveSettings()
            end,
        },
    }
    return items
end

function GoodreadsSync:addToMainMenu(menu_items)
    menu_items.goodreadssync = {
        text = _("Goodreads & Hub sync"),
        sorting_hint = self.ui.document and "tools" or "filemanager_settings",
        sub_item_table_func = function() return self:menuItems() end,
    }
end

return GoodreadsSync
