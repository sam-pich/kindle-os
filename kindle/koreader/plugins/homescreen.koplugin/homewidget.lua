--[[--
Multi-Page Daily Brief & Command Center Dashboard for Kindle Paperwhite 6.

Page 1 — Daily Brief (strictly fitted to screen height with zero overflow):
  1. Header: Date & Greeting (left) · Streak/Inbox pills, Pulse Sync, Wi-Fi/Battery, Synced Clock (right)
  2. Ottawa Weather: Current temp, condition, feels-like, 12h outlook + 3-day forecast columns
  3. Schedule (Google Calendar): Self-advancing Today & Tomorrow agenda + live next-event countdown
  4. Daily Highlight Flashback (subtle compact quote strip when highlights exist)
  5. Continue Reading: Active book card with progress, reading-pace ETA & Goodreads sync status
  6. Navigation Bar: Library · Tools ▸ · Desk · History · Menu

Page 2 — Command Center (swipe left or tap "Tools ▸"):
  1. Header: Command Center (○ ●) · ◂ Brief pill · Clock/Battery
  2. Recent Reads Shelf: 4 visual cover tiles (tap any to jump right in)
  3. Bedroom Glow LEDs: Lights Off · Bedtime Dim · Reading Warm · Full Bright
  4. Quick Tools Grid: Anna's Search · Articles · Sunday Magazine · OPDS Library · Vocab Review · Tailscale
  5. Reading Stats & Knowledge Summary (streak, today/week mins, highlights, vocab deck)
  6. Navigation Bar: ◂ Brief · Library · Stats · Search · Menu
]]

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Event = require("ui/event")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local MovableContainer = require("ui/widget/container/movablecontainer")
local NetworkMgr = require("ui/network/manager")
local ProgressWidget = require("ui/widget/progresswidget")
local RightContainer = require("ui/widget/container/rightcontainer")
local ScrollTextWidget = require("ui/widget/scrolltextwidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local datetime = require("datetime")
local lfs = require("libs/libkoreader-lfs")
local HomeData = require("homedata")
local HubSync = require("hubsync")
local Screen = Device.screen
local T = require("ffi/util").template
local _ = require("gettext")

local BLACK = Blitbuffer.COLOR_BLACK
local WHITE = Blitbuffer.COLOR_WHITE
local GRAY = Blitbuffer.COLOR_GRAY_4
local MUTED = Blitbuffer.COLOR_GRAY_7
local RULE = Blitbuffer.COLOR_GRAY_9
local LIGHT_BG = Blitbuffer.COLOR_GRAY_E

local HERO_COVER_H = 108

local function S(size) return Screen:scaleBySize(size) end
local function sans(size) return Font:getFace("noto/NotoSans-Regular.ttf", size) end
local function sansBold(size) return Font:getFace("noto/NotoSans-Bold.ttf", size) end
local function serif(size) return Font:getFace("noto/NotoSerif-Regular.ttf", size) end
local function serifBold(size) return Font:getFace("noto/NotoSerif-Bold.ttf", size) end
local function serifItalic(size) return Font:getFace("noto/NotoSerif-Italic.ttf", size) end

local function duration(secs)
    local mins = math.floor(secs / 60 + 0.5)
    if mins < 60 then
        return T(_("%1 min"), mins)
    end
    return T(_("%1 h %2 min"), math.floor(mins / 60), string.format("%02d", mins % 60))
end

local function agoShort(ts)
    if not ts or ts <= 0 then return nil end
    local diff = math.max(0, os.time() - ts)
    if diff < 90 then return _("just now")
    elseif diff < 3600 then return T(_("%1m ago"), math.floor(diff / 60))
    elseif diff < 86400 then return T(_("%1h ago"), math.floor(diff / 3600))
    else return T(_("%1d ago"), math.floor(diff / 86400)) end
end

local function lastReadAgo(ts)
    local days = math.floor(os.time() / 86400) - math.floor((ts or os.time()) / 86400)
    if days <= 0 then return _("Read today")
    elseif days == 1 then return _("Read yesterday")
    elseif days < 60 then return T(_("Read %1d ago"), days) end
    return T(_("Read %1mo ago"), math.floor(days / 30))
end

local function greeting()
    local hour = tonumber(os.date("%H"))
    if hour < 5 then return _("Still up?")
    elseif hour < 12 then return _("Good morning")
    elseif hour < 18 then return _("Good afternoon") end
    return _("Good evening")
end

local function label(text, color)
    return TextWidget:new{ text = tostring(text):upper(), face = sansBold(10), fgcolor = color or GRAY }
end

local function splitRow(total_w, left_wgt, right_wgt)
    local lw = left_wgt:getSize().w
    local rw = right_wgt:getSize().w
    local h = math.max(left_wgt:getSize().h, right_wgt:getSize().h)
    return HorizontalGroup:new{
        align = "center",
        LeftContainer:new{ dimen = Geom:new{ w = math.max(lw, total_w - rw), h = h }, left_wgt },
        RightContainer:new{ dimen = Geom:new{ w = rw, h = h }, right_wgt },
    }
end

local Tappable = InputContainer:extend{
    callback = nil,
}

function Tappable:init()
    local size = self[1]:getSize()
    self.dimen = Geom:new{ x = 0, y = 0, w = size.w, h = size.h }
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
    }
end

function Tappable:onTap()
    if self.callback then
        self.callback()
    end
    return true
end

local function pillButton(text, callback, inverted, w_fixed, h_fixed)
    local txt = TextWidget:new{
        text = text,
        face = sansBold(11),
        fgcolor = inverted and WHITE or BLACK,
        max_width = w_fixed and (w_fixed - S(16)) or nil,
    }
    local inner = (w_fixed and h_fixed)
        and CenterContainer:new{ dimen = Geom:new{ w = w_fixed - S(2), h = h_fixed - S(2) }, txt }
        or txt
    return Tappable:new{
        callback = callback,
        FrameContainer:new{
            padding_top = (w_fixed and h_fixed) and 0 or S(5),
            padding_bottom = (w_fixed and h_fixed) and 0 or S(5),
            padding_left = (w_fixed and h_fixed) and 0 or S(10),
            padding_right = (w_fixed and h_fixed) and 0 or S(10),
            bordersize = S(1),
            radius = S(6),
            color = inverted and BLACK or GRAY,
            background = inverted and BLACK or WHITE,
            inner,
        },
    }
end

local FlashbackPopup = InputContainer:extend{
    modal = true,
    fb = nil,
}

function FlashbackPopup:init()
    local fb = self.fb or {}
    local sw, sh = Screen:getWidth(), Screen:getHeight()

    if Device:isTouchDevice() then
        self.ges_events.TapClose = {
            GestureRange:new{
                ges = "tap",
                range = Geom:new{ x = 0, y = 0, w = sw, h = sh },
            },
        }
    end
    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
    end

    local card_w = math.floor(sw * 0.84)
    local pad_x = S(24)
    local pad_y = S(20)
    local inner_w = card_w - 2 * pad_x

    local raw_q = type(fb.quote) == "string" and fb.quote:gsub("^%s+", ""):gsub("%s+$", "") or ""
    local full_text = "“" .. raw_q .. "”"
    local book = type(fb.book) == "string" and fb.book:gsub("^%s+", ""):gsub("%s+$", "") or ""
    local author = type(fb.author) == "string" and fb.author:gsub("^%s+", ""):gsub("%s+$", "") or ""
    local chapter = type(fb.chapter) == "string" and fb.chapter:gsub("^%s+", ""):gsub("%s+$", "") or ""
    local date_str = type(fb.date) == "string" and fb.date:gsub("^%s+", ""):gsub("%s+$", "") or ""
    local note_str = type(fb.note) == "string" and fb.note:gsub("^%s+", ""):gsub("%s+$", "") or ""
    if chapter ~= "" and book ~= "" and chapter:lower() == book:lower() then
        chapter = ""
    end

    local hdr_right = TextWidget:new{ text = date_str, face = sans(10), fgcolor = MUTED }
    local header_row = splitRow(inner_w, label(_("Highlight Flashback")), hdr_right)

    local bar_w = S(3)
    local bar_gap = S(13)
    local quote_w = inner_w - bar_w - bar_gap
    local max_quote_h = math.floor(sh * 0.56)

    local probe = TextBoxWidget:new{
        text = full_text,
        face = serifItalic(16),
        fgcolor = BLACK,
        width = quote_w,
        line_height = 0.26,
    }
    local quote_body
    local quote_h = probe:getSize().h
    if quote_h <= max_quote_h then
        quote_body = probe
    else
        probe:free()
        quote_h = max_quote_h
        quote_body = ScrollTextWidget:new{
            text = full_text,
            face = serifItalic(16),
            fgcolor = BLACK,
            width = quote_w,
            height = max_quote_h,
            dialog = self,
        }
    end

    local quote_block = HorizontalGroup:new{
        align = "center",
        LineWidget:new{ background = BLACK, dimen = Geom:new{ w = bar_w, h = quote_h } },
        HorizontalSpan:new{ width = bar_gap },
        quote_body,
    }

    local meta_group = VerticalGroup:new{ align = "left" }
    if book ~= "" then
        table.insert(meta_group, TextBoxWidget:new{
            text = book,
            face = serifBold(14),
            fgcolor = BLACK,
            width = inner_w,
            line_height = 0.14,
        })
    end
    local sub_parts = {}
    if author ~= "" then sub_parts[#sub_parts + 1] = author end
    if chapter ~= "" then sub_parts[#sub_parts + 1] = chapter end
    if #sub_parts > 0 then
        if #meta_group > 0 then
            table.insert(meta_group, VerticalSpan:new{ width = S(3) })
        end
        table.insert(meta_group, TextBoxWidget:new{
            text = table.concat(sub_parts, "  ·  "),
            face = sans(11),
            fgcolor = GRAY,
            width = inner_w,
            line_height = 0.14,
        })
    end
    if note_str ~= "" then
        table.insert(meta_group, VerticalSpan:new{ width = S(8) })
        table.insert(meta_group, TextBoxWidget:new{
            text = _("Note: ") .. note_str,
            face = sans(11),
            fgcolor = GRAY,
            width = inner_w,
            line_height = 0.18,
        })
    end

    local footer_row = splitRow(
        inner_w,
        TextWidget:new{ text = _("Tap outside to close"), face = sans(10), fgcolor = MUTED },
        pillButton(_("Close"), function() self:onClose() end, true, S(96), S(34))
    )

    local col = VerticalGroup:new{
        align = "left",
        header_row,
        VerticalSpan:new{ width = S(10) },
        LineWidget:new{ background = RULE, dimen = Geom:new{ w = inner_w, h = S(1) } },
        VerticalSpan:new{ width = S(16) },
        quote_block,
        VerticalSpan:new{ width = S(16) },
        LineWidget:new{ background = RULE, dimen = Geom:new{ w = inner_w, h = S(1) } },
        VerticalSpan:new{ width = S(12) },
    }
    if #meta_group > 0 then
        table.insert(col, meta_group)
        table.insert(col, VerticalSpan:new{ width = S(14) })
    end
    table.insert(col, footer_row)

    local frame = FrameContainer:new{
        background = WHITE,
        color = BLACK,
        bordersize = S(2),
        radius = S(10),
        padding_left = pad_x,
        padding_right = pad_x,
        padding_top = pad_y,
        padding_bottom = pad_y,
        col,
    }
    self.movable = MovableContainer:new{
        frame,
        unmovable = true,
    }
    self[1] = CenterContainer:new{
        dimen = Screen:getSize(),
        self.movable,
    }
end

function FlashbackPopup:onShow()
    UIManager:setDirty(self, function()
        return "ui", self.movable.dimen
    end)
    return true
end

function FlashbackPopup:onCloseWidget()
    UIManager:setDirty(nil, function()
        return "ui", self.movable.dimen
    end)
end

function FlashbackPopup:onClose()
    UIManager:close(self)
    return true
end

function FlashbackPopup:onTapClose(_, ges)
    if self.movable and self.movable.dimen and ges.pos:notIntersectWith(self.movable.dimen) then
        self:onClose()
    end
    return true
end

-- Dynamic offline-capable calendar computation from rolling 7-day cache ---

local function computeLiveSchedule(cal_data)
    if not cal_data then return nil end
    local days = cal_data.days
    if type(days) ~= "table" or #days == 0 then
        return cal_data
    end

    local now = os.time()
    local today_ymd = os.date("%Y-%m-%d", now)
    local tmrw_ymd = os.date("%Y-%m-%d", now + 86400)

    local today_idx = nil
    for i, d in ipairs(days) do
        if d.date == today_ymd then
            today_idx = i
            break
        end
    end
    if not today_idx then return cal_data end

    local active_ev, next_ev = nil, nil
    for i = today_idx, #days do
        for _, ev in ipairs(days[i].events or {}) do
            if not ev.all_day then
                if ev.start_ts <= now and now < ev.end_ts then
                    active_ev = ev
                    break
                elseif ev.start_ts > now then
                    next_ev = ev
                    break
                end
            end
        end
        if active_ev or next_ev then break end
    end

    local highlight_uid = (active_ev and active_ev.uid) or (next_ev and next_ev.uid) or nil
    local next_badge = "CLEAR AHEAD"
    if active_ev then
        local mins_left = math.max(1, math.floor((active_ev.end_ts - now + 30) / 60))
        if mins_left < 90 then
            next_badge = string.format("NOW · %dM LEFT", mins_left)
        else
            next_badge = "NOW · UNTIL " .. os.date("%H:%M", active_ev.end_ts)
        end
    elseif next_ev then
        local delta_m = math.max(1, math.floor((next_ev.start_ts - now + 30) / 60))
        if delta_m < 60 then
            next_badge = string.format("NEXT IN %dM", delta_m)
        elseif delta_m < 18 * 60 then
            local h = math.floor(delta_m / 60)
            local m = delta_m % 60
            next_badge = m > 0 and string.format("NEXT IN %dH %02dM", h, m) or string.format("NEXT IN %dH", h)
        else
            next_badge = "NEXT · " .. string.upper(os.date("%a %H:%M", next_ev.start_ts))
        end
    end

    local function buildDaySection(day_obj, heading_prefix, hide_ended)
        if not day_obj then return nil end
        local evs = {}
        local done_count = 0
        local prev_end = nil
        for _, ev in ipairs(day_obj.events or {}) do
            if not ev.all_day and hide_ended and ev.end_ts <= now then
                done_count = done_count + 1
            else
                local gap_min = 0
                if not ev.all_day and prev_end and (ev.start_ts - prev_end) >= 90 * 60 then
                    gap_min = math.floor((ev.start_ts - prev_end) / 60)
                end
                if not ev.all_day then
                    prev_end = math.max(prev_end or 0, ev.end_ts)
                end
                evs[#evs + 1] = {
                    time = ev.time,
                    title = ev.title,
                    location = ev.location,
                    all_day = ev.all_day,
                    is_now = (not ev.all_day) and (ev.start_ts <= now and now < ev.end_ts),
                    is_next = (highlight_uid ~= nil and ev.uid == highlight_uid),
                    gap_min = gap_min,
                }
            end
        end
        return {
            heading = heading_prefix .. " · " .. (day_obj.short_date or day_obj.date),
            is_today = (day_obj.date == today_ymd),
            done_count = done_count,
            events = evs,
        }
    end

    local sections = {}
    local today_sec = buildDaySection(days[today_idx], "TODAY", true)
    if today_sec then sections[#sections + 1] = today_sec end

    local tmrw_day = days[today_idx + 1]
    if tmrw_day and tmrw_day.date == tmrw_ymd then
        local tmrw_sec = buildDaySection(tmrw_day, "TOMORROW", false)
        if tmrw_sec then sections[#sections + 1] = tmrw_sec end
    end

    local total_shown = (sections[1] and #sections[1].events or 0) + (sections[2] and #sections[2].events or 0)
    if total_shown <= 3 then
        for extra_i = today_idx + 2, math.min(#days, today_idx + 5) do
            local d = days[extra_i]
            if d and d.events and #d.events > 0 then
                local sec = buildDaySection(d, d.full_date:match("^(.-)%s*·") or "UPCOMING", false)
                sec.heading = d.full_date
                sections[#sections + 1] = sec
                break
            end
        end
    end

    return {
        next_badge = next_badge,
        sections = sections,
        synced_at = cal_data.synced_at,
    }
end

-- Main Widget -------------------------------------------------------------

local HomeScreen = InputContainer:extend{
    ui = nil,
    settings = nil,
    covers_fullscreen = true,
    page = 1,
}

function HomeScreen:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.pad = S(26)
    self.inner_w = self.dimen.w - 2 * self.pad
    self.page = 1
    if Device:hasKeys() then
        self.key_events = { Close = { { Device.input.group.Back } } }
    end
    self.clock_task = function() self:onClockTick() end
    self:loadData()
    self:build()
end

function HomeScreen:loadData()
    self.dash = HomeData.getDashboard()
    self.book = HomeData.getActiveBook(self.ui.bookinfo)
    self.recent_books = HomeData.getRecentBooks(self.ui.bookinfo, 4)
    self.local_stats = HomeData.getLocalReadingStats()
end

function HomeScreen:switchPage(target_page)
    local p = (target_page == 2) and 2 or 1
    if self.page == p then return end
    self.page = p
    self:build()
    UIManager:setDirty(self, "ui")
    self:extractMissingCovers()
end

function HomeScreen:enterDeskMode()
    -- Ensure Page 1 Daily Brief is painted before snapshotting to /tmp/desk_dashboard.png
    if self.page ~= 1 then
        self.page = 1
        self:build()
        UIManager:setDirty(self, "full")
        UIManager:scheduleIn(0.35, function()
            HubSync.enterDeskMode(Screen)
        end)
    else
        HubSync.enterDeskMode(Screen)
    end
end

function HomeScreen:openFolder(subdir)
    local target = "/mnt/us/books/" .. subdir
    if lfs.attributes(target, "mode") ~= "directory" then
        target = "/mnt/us/books"
    end
    self:onClose()
    if self.ui and self.ui.file_chooser then
        self.ui.file_chooser:changeToPath(target)
    end
end

-- 1. Header ---------------------------------------------------------------

function HomeScreen:header(is_page2)
    local now = os.time()
    local st = self.local_stats or {}
    local hub_st = (type(self.dash) == "table" and type(self.dash.stats) == "table") and self.dash.stats or {}
    local streak = math.max(st.streak_days or 0, hub_st.streak_days or 0)
    local today_m = math.max(st.today_mins or 0, hub_st.today_mins or 0)
    local inbox_n = (type(self.dash) == "table" and type(self.dash.inbox) == "table" and self.dash.inbox.pending_count) or 0

    local left
    if is_page2 then
        left = VerticalGroup:new{
            align = "left",
            label(_("Command Center  ·  ○ ●")),
            VerticalSpan:new{ width = S(3) },
            TextWidget:new{ text = _("Tools & Room"), face = serif(25) },
        }
    else
        local date_str = os.date("%A", now) .. "  ·  " .. os.date("%B", now) .. " " .. tonumber(os.date("%d", now))
        local streak_bit = ""
        if streak > 0 or today_m > 0 then
            streak_bit = string.format("  ·  %dd · %dm", streak, today_m)
        end
        left = VerticalGroup:new{
            align = "left",
            label(date_str .. streak_bit),
            VerticalSpan:new{ width = S(3) },
            TextWidget:new{ text = greeting(), face = serif(25) },
        }
    end

    local last_sync = G_reader_settings:readSetting("hubsync_last_ok")
        or (self.dash and self.dash.server_epoch)
    local sync_label
    if HubSync.isSyncing() then
        sync_label = _("Syncing…")
    elseif inbox_n > 0 then
        sync_label = string.format("↓ %d Inbox", inbox_n)
    elseif last_sync then
        sync_label = "↻ " .. (agoShort(last_sync) or _("Synced"))
    else
        sync_label = _("↻ Sync")
    end

    local sync_pill = Tappable:new{
        callback = function() HubSync.pulseSync() end,
        FrameContainer:new{
            padding_top = S(2), padding_bottom = S(2),
            padding_left = S(7), padding_right = S(7),
            bordersize = S(1),
            radius = S(4),
            color = (HubSync.isSyncing() or inbox_n > 0) and BLACK or RULE,
            background = (HubSync.isSyncing() or inbox_n > 0) and LIGHT_BG or WHITE,
            TextWidget:new{
                text = sync_label,
                face = sansBold(10),
                fgcolor = (HubSync.isSyncing() or inbox_n > 0) and BLACK or GRAY,
            },
        },
    }

    local powerd = Device:getPowerDevice()
    local capacity = powerd:getCapacity()
    local wifi_on = NetworkMgr:isWifiOn()
    local hw_status = (wifi_on and "\u{ECA8}" or "\u{ECA9}") .. "  "
        .. powerd:getBatterySymbol(powerd:isCharged(), powerd:isCharging(), capacity) .. " " .. capacity .. "%"

    local hw_toggle = Tappable:new{
        callback = function()
            if wifi_on then NetworkMgr:toggleWifiOff() else NetworkMgr:toggleWifiOn() end
        end,
        FrameContainer:new{
            padding_top = S(2), padding_bottom = S(2),
            padding_left = S(4), padding_right = S(0),
            bordersize = 0,
            TextWidget:new{ text = hw_status, face = sansBold(11), fgcolor = GRAY },
        },
    }

    local top_controls = HorizontalGroup:new{
        align = "center",
        sync_pill,
        HorizontalSpan:new{ width = S(8) },
        hw_toggle,
    }

    local clock_txt = TextWidget:new{
        text = datetime.secondsToHour(now, G_reader_settings:isTrue("twelve_hour_clock")),
        face = serifBold(27),
    }

    local right = VerticalGroup:new{
        align = "right",
        top_controls,
        VerticalSpan:new{ width = S(2) },
        clock_txt,
    }

    return splitRow(self.inner_w, left, right)
end

-- 2. Ottawa Weather Strip -------------------------------------------------

function HomeScreen:weatherSection()
    local w = type(self.dash) == "table" and self.dash.weather or nil
    if type(w) ~= "table" then
        return VerticalGroup:new{
            align = "left",
            label(_("Ottawa Weather")),
            VerticalSpan:new{ width = S(6) },
            Tappable:new{
                callback = function() HubSync.pulseSync() end,
                TextWidget:new{
                    text = _("Tap ↻ Sync above to fetch Ottawa weather & 3-day forecast."),
                    face = sans(13), fgcolor = GRAY, max_width = self.inner_w,
                },
            },
        }
    end

    local meta_parts = {}
    if w.feels_like then meta_parts[#meta_parts + 1] = T(_("Feels %1"), w.feels_like) end
    if w.wind_kmh then meta_parts[#meta_parts + 1] = T(_("Wind %1 km/h"), w.wind_kmh) end
    if w.high and w.low then meta_parts[#meta_parts + 1] = string.format("H %s  L %s", w.high, w.low) end
    local meta_right = TextWidget:new{
        text = table.concat(meta_parts, "  ·  "),
        face = sans(10), fgcolor = GRAY,
    }
    local top_bar = splitRow(self.inner_w, label((w.city or "OTTAWA") .. " WEATHER"), meta_right)

    local left_w = math.floor(self.inner_w * 0.55)
    local div_gap = S(14)
    local right_w = self.inner_w - left_w - 2 * div_gap - S(1)

    local temp_wgt = TextWidget:new{ text = (w.temp or "--") .. "C", face = serifBold(31) }
    local cond_wgt = TextWidget:new{
        text = w.condition or "",
        face = serif(17),
        max_width = left_w - temp_wgt:getSize().w - S(12),
    }
    local main_temp_row = HorizontalGroup:new{
        align = "center",
        temp_wgt,
        HorizontalSpan:new{ width = S(12) },
        cond_wgt,
    }

    local outlook_face = (w.outlook and (w.outlook:find("Snow") or w.outlook:find("Rain") or w.outlook:find("Flurries")))
        and sansBold(12) or sans(12)
    local outlook_wgt = TextWidget:new{
        text = w.outlook or "",
        face = outlook_face,
        fgcolor = GRAY,
        max_width = left_w,
    }

    local left_col = VerticalGroup:new{
        align = "left",
        main_temp_row,
        VerticalSpan:new{ width = S(3) },
        outlook_wgt,
    }

    local fc = w.forecast or {}
    local n_cols = math.max(1, math.min(3, #fc))
    local col_w = math.floor(right_w / n_cols)
    local fc_row = HorizontalGroup:new{ align = "top" }
    for i = 1, math.min(3, #fc) do
        local day = fc[i]
        local cond_str = day.cond or ""
        if day.pop and day.pop >= 45 and not cond_str:find("%%") then
            cond_str = string.format("%s %d%%", cond_str, day.pop)
        end
        local col = VerticalGroup:new{
            align = "center",
            TextWidget:new{ text = day.day or "", face = sansBold(10), fgcolor = GRAY },
            VerticalSpan:new{ width = S(2) },
            TextWidget:new{ text = cond_str, face = sans(11), fgcolor = BLACK, max_width = col_w - S(4) },
            VerticalSpan:new{ width = S(2) },
            TextWidget:new{
                text = string.format("%s / %s", day.high or "--", day.low or "--"),
                face = sansBold(11), fgcolor = GRAY,
            },
        }
        table.insert(fc_row, CenterContainer:new{
            dimen = Geom:new{ w = col_w, h = col:getSize().h },
            col,
        })
    end

    local row_h = math.max(left_col:getSize().h, fc_row:getSize().h)
    local body_row = HorizontalGroup:new{
        align = "center",
        LeftContainer:new{ dimen = Geom:new{ w = left_w, h = row_h }, left_col },
        HorizontalSpan:new{ width = div_gap },
        LineWidget:new{ background = RULE, dimen = Geom:new{ w = S(1), h = row_h - S(4) } },
        HorizontalSpan:new{ width = div_gap },
        LeftContainer:new{ dimen = Geom:new{ w = right_w, h = row_h }, fc_row },
    }

    return VerticalGroup:new{
        align = "left",
        top_bar,
        VerticalSpan:new{ width = S(8) },
        body_row,
    }
end

-- 3. Schedule (Google Calendar) -------------------------------------------

function HomeScreen:eventRowWidget(ev)
    local highlight = ev.is_now or ev.is_next
    local bar_w = highlight and S(3) or S(2)
    local bar_gap = S(10)
    local time_w = S(94)

    local time_txt = TextWidget:new{
        text = ev.time or "",
        face = highlight and sansBold(12) or sans(12),
        fgcolor = highlight and BLACK or GRAY,
        max_width = time_w,
    }

    local loc_wgt = nil
    local loc_w = 0
    if type(ev.location) == "string" and ev.location ~= "" then
        loc_wgt = TextWidget:new{
            text = ev.location,
            face = sans(11),
            fgcolor = GRAY,
            max_width = math.floor(self.inner_w * 0.28),
        }
        loc_w = loc_wgt:getSize().w + S(10)
    end

    local avail_title_w = self.inner_w - bar_w - bar_gap - time_w - S(8) - loc_w
    local title_txt = TextWidget:new{
        text = ev.title or "",
        face = highlight and serifBold(14) or serif(14),
        fgcolor = BLACK,
        max_width = avail_title_w,
    }

    local row_h = math.max(time_txt:getSize().h, title_txt:getSize().h, S(21))
    local right_part_w = self.inner_w - bar_w - bar_gap - time_w - S(8)
    local title_and_loc
    if loc_wgt then
        title_and_loc = HorizontalGroup:new{
            align = "center",
            LeftContainer:new{ dimen = Geom:new{ w = right_part_w - loc_wgt:getSize().w, h = row_h }, title_txt },
            RightContainer:new{ dimen = Geom:new{ w = loc_wgt:getSize().w, h = row_h }, loc_wgt },
        }
    else
        title_and_loc = LeftContainer:new{ dimen = Geom:new{ w = right_part_w, h = row_h }, title_txt }
    end

    return HorizontalGroup:new{
        align = "center",
        LineWidget:new{
            background = highlight and BLACK or RULE,
            dimen = Geom:new{ w = bar_w, h = row_h },
        },
        HorizontalSpan:new{ width = bar_gap },
        LeftContainer:new{ dimen = Geom:new{ w = time_w, h = row_h }, time_txt },
        HorizontalSpan:new{ width = S(8) },
        title_and_loc,
    }
end

function HomeScreen:scheduleSection(max_h)
    local raw_cal = type(self.dash) == "table" and self.dash.calendar or nil
    local cal = type(raw_cal) == "table" and computeLiveSchedule(raw_cal) or nil

    if not cal or not cal.sections then
        return VerticalGroup:new{
            align = "left",
            label(_("Schedule")),
            VerticalSpan:new{ width = S(8) },
            TextWidget:new{
                text = _("Tap ↻ Sync to load your upcoming Google Calendar schedule."),
                face = sans(13), fgcolor = GRAY, max_width = self.inner_w,
            },
        }
    end

    local badge = FrameContainer:new{
        padding_top = S(2), padding_bottom = S(2),
        padding_left = S(7), padding_right = S(7),
        bordersize = S(1), radius = S(3), color = BLACK, background = WHITE,
        TextWidget:new{ text = cal.next_badge or "SCHEDULE", face = sansBold(9), fgcolor = BLACK },
    }
    local header_row = splitRow(self.inner_w, label(_("Schedule")), badge)

    local group = VerticalGroup:new{ align = "left", header_row }
    local used_h = header_row:getSize().h

    for s_idx, sec in ipairs(cal.sections) do
        local sec_gap = (s_idx == 1) and S(9) or S(11)
        local sec_hdr = TextWidget:new{
            text = sec.heading or "",
            face = sansBold(10),
            fgcolor = sec.is_today and BLACK or GRAY,
        }

        if used_h + sec_gap + sec_hdr:getSize().h + S(22) > max_h then
            sec_hdr:free()
            break
        end

        table.insert(group, VerticalSpan:new{ width = sec_gap })
        table.insert(group, sec_hdr)
        used_h = used_h + sec_gap + sec_hdr:getSize().h

        local evs = sec.events or {}
        if #evs == 0 then
            local empty_note = sec.is_today
                and ((sec.done_count and sec.done_count > 0)
                    and T(_("All clear for the rest of today (%1 earlier)"), sec.done_count)
                    or _("Nothing scheduled today"))
                or _("No events scheduled")
            local note_wgt = TextWidget:new{ text = empty_note, face = serifItalic(13), fgcolor = MUTED }
            if used_h + S(5) + note_wgt:getSize().h <= max_h then
                table.insert(group, VerticalSpan:new{ width = S(5) })
                table.insert(group, note_wgt)
                used_h = used_h + S(5) + note_wgt:getSize().h
            else
                note_wgt:free()
                break
            end
        else
            for _, ev in ipairs(evs) do
                local row = self:eventRowWidget(ev)
                local row_gap = S(6)
                if used_h + row_gap + row:getSize().h > max_h then
                    row:free()
                    break
                end
                table.insert(group, VerticalSpan:new{ width = row_gap })
                table.insert(group, row)
                used_h = used_h + row_gap + row:getSize().h
            end
        end
    end

    return group
end

-- 4. Daily Highlight Flashback Strip --------------------------------------

function HomeScreen:showFlashbackPopup(fb)
    if type(fb) ~= "table" or type(fb.quote) ~= "string" or fb.quote == "" then
        return
    end
    UIManager:show(FlashbackPopup:new{ fb = fb })
end

function HomeScreen:flashbackSection()
    if self.settings and self.settings.show_quote == false then
        return nil
    end
    local fb = type(self.dash) == "table" and self.dash.flashback or nil
    if type(fb) ~= "table" or type(fb.quote) ~= "string" or fb.quote == "" then
        return nil
    end
    local cleaned = fb.quote:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    local truncated = false
    if #cleaned > 152 then
        local cut = cleaned:sub(1, 152):gsub("%s+%S*$", ""):gsub("[%.,;:%-—]+$", "")
        cleaned = cut .. "…"
        truncated = true
    end
    local q_w = self.inner_w - S(12)
    local q_text = "“" .. cleaned .. "”"
    local q_box = TextBoxWidget:new{
        text = q_text,
        face = serifItalic(13),
        fgcolor = BLACK,
        width = q_w,
        height = S(44),
        height_adjust = true,
        height_overflow_show_ellipsis = true,
        line_height = 0.14,
    }
    local attr = "— " .. (fb.book or "")
    if fb.date and fb.date ~= "" then
        attr = attr .. "  ·  " .. fb.date
    end
    local hint_wgt = TextWidget:new{
        text = truncated and _("Read full ▸") or _("View ▸"),
        face = sansBold(9),
        fgcolor = MUTED,
    }
    local attr_row = splitRow(
        q_w,
        TextWidget:new{
            text = attr,
            face = sans(10),
            fgcolor = GRAY,
            max_width = q_w - hint_wgt:getSize().w - S(10),
        },
        hint_wgt
    )
    local inner = VerticalGroup:new{
        align = "left",
        q_box,
        VerticalSpan:new{ width = S(3) },
        attr_row,
    }
    local strip = HorizontalGroup:new{
        align = "center",
        LineWidget:new{ background = BLACK, dimen = Geom:new{ w = S(2), h = inner:getSize().h } },
        HorizontalSpan:new{ width = S(10) },
        inner,
    }
    return Tappable:new{
        callback = function()
            self:showFlashbackPopup(fb)
        end,
        FrameContainer:new{
            padding_top = S(2), padding_bottom = S(2),
            padding_left = 0, padding_right = 0,
            margin = 0, bordersize = 0, background = WHITE,
            width = self.inner_w,
            strip,
        },
    }
end

-- 5. Continue Reading Card ------------------------------------------------

function HomeScreen:coverWidget(book, w, h)
    local path = HomeData.getCachedCover(book.file)
    if path == nil then
        self.missing_covers[#self.missing_covers + 1] = { file = book.file, w = w, h = h }
    end
    if path then
        local image = ImageWidget:new{ file = path, width = w, height = h, scale_factor = 0 }
        local size = image:getSize()
        return FrameContainer:new{
            padding = 0, margin = 0, bordersize = S(1), radius = S(3), color = GRAY,
            width = size.w + 2 * S(1),
            image,
        }
    end
    local border = S(1)
    return FrameContainer:new{
        padding = 0, margin = 0, bordersize = border, radius = S(3), color = BLACK, background = WHITE,
        CenterContainer:new{
            dimen = Geom:new{ w = w - 2 * border, h = h - 2 * border },
            TextBoxWidget:new{
                text = book.title or "",
                face = serifBold(10),
                width = w - 2 * border - S(8),
                height = h - 2 * border - S(8),
                height_adjust = true,
                height_overflow_show_ellipsis = true,
                alignment = "center",
            },
        },
    }
end

function HomeScreen:readingSection()
    local q_local = HubSync.queueCount()
    local gr_info = (type(self.dash) == "table" and type(self.dash.goodreads) == "table") and self.dash.goodreads or nil
    local gr_text
    if q_local > 0 then
        gr_text = T(_("Goodreads · %1 queued"), q_local)
    elseif gr_info and gr_info.label then
        gr_text = "Goodreads · " .. gr_info.label
    else
        gr_text = _("Goodreads · Ready")
    end
    local gr_status = TextWidget:new{ text = gr_text, face = sans(10), fgcolor = GRAY }

    if not self.book then
        return VerticalGroup:new{
            align = "left",
            splitRow(self.inner_w, label(_("Reading")), gr_status),
            VerticalSpan:new{ width = S(8) },
            Tappable:new{
                callback = function() self:onClose() end,
                TextWidget:new{
                    text = _("No active book — tap Library below to pick your next read."),
                    face = serifItalic(14), fgcolor = GRAY, max_width = self.inner_w,
                },
            },
        }
    end

    local book = self.book
    local hdr = splitRow(
        self.inner_w,
        label(book.percent > 0 and _("Continue Reading") or _("Start Reading")),
        gr_status
    )

    local cover_h = S(HERO_COVER_H)
    local cover_w = math.floor(cover_h * 2 / 3)
    local cover = self:coverWidget(book, cover_w, cover_h)
    local gap = S(16)
    local text_w = self.inner_w - cover:getSize().w - gap

    local top_info = VerticalGroup:new{
        align = "left",
        TextBoxWidget:new{
            text = book.title,
            face = serifBold(18),
            width = text_w,
            height = S(50),
            height_adjust = true,
            height_overflow_show_ellipsis = true,
            line_height = 0.12,
        },
    }
    if book.authors then
        table.insert(top_info, VerticalSpan:new{ width = S(2) })
        table.insert(top_info, TextWidget:new{
            text = book.authors, face = sans(12), fgcolor = GRAY, max_width = text_w,
        })
    end

    local pct = math.floor((book.percent or 0) * 100 + 0.5)
    local meta = { string.format("%d%%", pct) }
    if book.pages and book.pages > 0 then
        meta[#meta + 1] = T(_("p. %1/%2"), math.max(1, math.floor((book.percent or 0) * book.pages + 0.5)), book.pages)
    end
    if book.eta and book.eta >= 60 then
        meta[#meta + 1] = T(_("%1 left"), duration(book.eta))
    end
    meta[#meta + 1] = lastReadAgo(book.time)

    local bottom_info = VerticalGroup:new{
        align = "left",
        ProgressWidget:new{
            width = text_w, height = S(4), percentage = book.percent or 0,
            margin_h = 0, margin_v = 0, radius = S(2),
            bordersize = 0, bgcolor = RULE, fillcolor = BLACK,
        },
        VerticalSpan:new{ width = S(5) },
        TextWidget:new{
            text = table.concat(meta, "  ·  "),
            face = sans(11), fgcolor = GRAY, max_width = text_w,
        },
    }

    local spacer = math.max(S(4), cover:getSize().h - top_info:getSize().h - bottom_info:getSize().h)
    local card = Tappable:new{
        callback = function() self:openBook(book.file) end,
        HorizontalGroup:new{
            align = "top",
            cover,
            HorizontalSpan:new{ width = gap },
            VerticalGroup:new{
                align = "left",
                top_info,
                VerticalSpan:new{ width = spacer },
                bottom_info,
            },
        },
    }

    return VerticalGroup:new{
        align = "left",
        hdr,
        VerticalSpan:new{ width = S(8) },
        card,
    }
end

-- PAGE 2: Command Center Sections -----------------------------------------

function HomeScreen:recentShelfSection(max_cov_h)
    local books = self.recent_books or {}
    local hdr = splitRow(self.inner_w, label(_("Recent Reads")), label(_("Tap to open"), MUTED))
    if #books == 0 then
        return VerticalGroup:new{
            align = "left",
            hdr,
            VerticalSpan:new{ width = S(6) },
            TextWidget:new{ text = _("No recent books yet."), face = serifItalic(13), fgcolor = GRAY },
        }
    end
    local n = math.min(4, #books)
    local gap = S(12)
    local slot_w = math.floor((self.inner_w - 3 * gap) / 4)
    local cov_h = math.max(S(68), math.min(max_cov_h or S(104), math.floor((slot_w - S(6)) * 3 / 2)))
    local cov_w = math.floor(cov_h * 2 / 3)

    local row = HorizontalGroup:new{ align = "top" }
    for i = 1, n do
        local b = books[i]
        local cov = self:coverWidget(b, cov_w, cov_h)
        local pct = math.floor((b.percent or 0) * 100 + 0.5)
        local tile = Tappable:new{
            callback = function() self:openBook(b.file) end,
            VerticalGroup:new{
                align = "center",
                cov,
                VerticalSpan:new{ width = S(4) },
                TextWidget:new{
                    text = b.title or "",
                    face = sansBold(10),
                    fgcolor = BLACK,
                    max_width = slot_w,
                },
                TextWidget:new{
                    text = string.format("%d%%", pct),
                    face = sans(9),
                    fgcolor = GRAY,
                },
            },
        }
        table.insert(row, CenterContainer:new{
            dimen = Geom:new{ w = slot_w, h = tile:getSize().h },
            tile,
        })
        if i < n then
            table.insert(row, HorizontalSpan:new{ width = gap })
        end
    end

    return VerticalGroup:new{
        align = "left",
        hdr,
        VerticalSpan:new{ width = S(8) },
        row,
    }
end

function HomeScreen:glowSection()
    local gap = S(10)
    local btn_w = math.floor((self.inner_w - 3 * gap) / 4)
    local btn_h = S(36)
    local row = HorizontalGroup:new{
        align = "center",
        pillButton(_("Lights Off"), function() HubSync.glow("off") end, true, btn_w, btn_h),
        HorizontalSpan:new{ width = gap },
        pillButton(_("Bedtime"), function() HubSync.glow("bedtime") end, false, btn_w, btn_h),
        HorizontalSpan:new{ width = gap },
        pillButton(_("Reading"), function() HubSync.glow("reading") end, false, btn_w, btn_h),
        HorizontalSpan:new{ width = gap },
        pillButton(_("Bright"), function() HubSync.glow("bright") end, false, btn_w, btn_h),
    }
    return VerticalGroup:new{
        align = "left",
        splitRow(self.inner_w, label(_("Bedroom Lights · glow-web")), label(_("One-tap"), MUTED)),
        VerticalSpan:new{ width = S(7) },
        row,
    }
end

function HomeScreen:quickToolsSection()
    local fm = self.ui
    local gap = S(10)
    local col_w = math.floor((self.inner_w - gap) / 2)
    local btn_h = S(38)

    local function showTailscaleStatus()
        local h = io.popen("/mnt/us/koreader/bin/ts_ondemand.sh status 2>&1")
        local out = h and h:read("*a") or "unknown"
        if h then h:close() end
        UIManager:show(InfoMessage:new{
            text = _("Tailscale Off-LAN VPN:\n") .. out:gsub("%s+$", "") .. _("\n\nRun `kindle tailscale-login` on home-hub to link your tailnet."),
            timeout = 6,
        })
    end

    local row1 = HorizontalGroup:new{
        align = "center",
        pillButton(_("Book Catalog Search"), function()
            fm:handleEvent(Event:new("OpenBookSearch"))
        end, true, col_w, btn_h),
        HorizontalSpan:new{ width = gap },
        pillButton(_("Clipped Articles"), function()
            self:openFolder("Articles")
        end, false, col_w, btn_h),
    }
    local row2 = HorizontalGroup:new{
        align = "center",
        pillButton(_("Sunday Magazine"), function()
            self:openFolder("Magazine")
        end, false, col_w, btn_h),
        HorizontalSpan:new{ width = gap },
        pillButton(_("OPDS Library (Hub)"), function()
            self:onClose()
            fm:handleEvent(Event:new("ShowOPDSCatalog"))
        end, false, col_w, btn_h),
    }
    local row3 = HorizontalGroup:new{
        align = "center",
        pillButton(_("Vocab Flashcards"), function()
            self:onClose()
            fm:handleEvent(Event:new("ShowVocabBuilder"))
        end, false, col_w, btn_h),
        HorizontalSpan:new{ width = gap },
        pillButton(_("Tailscale VPN Status"), showTailscaleStatus, false, col_w, btn_h),
    }

    return VerticalGroup:new{
        align = "left",
        label(_("Quick Tools & Discovery")),
        VerticalSpan:new{ width = S(7) },
        row1,
        VerticalSpan:new{ width = S(8) },
        row2,
        VerticalSpan:new{ width = S(8) },
        row3,
    }
end

function HomeScreen:statsStripSection()
    local lst = self.local_stats or {}
    local hst = (type(self.dash) == "table" and type(self.dash.stats) == "table") and self.dash.stats or {}
    local streak = math.max(lst.streak_days or 0, hst.streak_days or 0)
    local today_m = math.max(lst.today_mins or 0, hst.today_mins or 0)
    local week_m = math.max(lst.week_mins or 0, hst.week_mins or 0)
    local hl_n = hst.highlights_total or 0
    local voc_n = hst.vocab_total or 0

    local week_str = (week_m >= 60) and string.format("%.1fh", week_m / 60) or string.format("%dm", week_m)
    local cols = {
        { string.format("%dd", streak), _("STREAK") },
        { string.format("%dm", today_m), _("TODAY") },
        { week_str, _("7-DAY") },
        { tostring(hl_n), _("HIGHLIGHTS") },
        { tostring(voc_n), _("VOCAB") },
    }
    local col_w = math.floor(self.inner_w / #cols)
    local row = HorizontalGroup:new{ align = "center" }
    for _, c in ipairs(cols) do
        local cell = VerticalGroup:new{
            align = "center",
            TextWidget:new{ text = c[1], face = serifBold(18), fgcolor = BLACK },
            VerticalSpan:new{ width = S(2) },
            TextWidget:new{ text = c[2], face = sansBold(9), fgcolor = GRAY },
        }
        table.insert(row, CenterContainer:new{
            dimen = Geom:new{ w = col_w, h = cell:getSize().h },
            cell,
        })
    end
    return VerticalGroup:new{
        align = "left",
        label(_("Reading & Knowledge Sync")),
        VerticalSpan:new{ width = S(6) },
        row,
    }
end

-- 6. Bottom Navigation Bar ------------------------------------------------

function HomeScreen:navBar(is_page2)
    local fm = self.ui
    local items
    if is_page2 then
        items = {
            { "chevron.left", _("Brief"), function() self:switchPage(1) end },
            { "appbar.filebrowser", _("Library"), function() self:onClose() end },
            { "appbar.tools", _("Stats"), function() if fm.statistics then fm.statistics:onShowCalendarView() end end },
            { "appbar.search", _("Search"), function() if fm.filesearcher then fm.filesearcher:onShowFileSearch() end end },
            { "appbar.menu", _("Menu"), function() if fm.menu then fm.menu:onShowMenu() end end },
        }
    else
        items = {
            { "appbar.filebrowser", _("Library"), function() self:onClose() end },
            { "appbar.tools", _("Tools ▸"), function() self:switchPage(2) end },
            { "appbar.contrast", _("Desk"), function() self:enterDeskMode() end },
            { "book.opened", _("History"), function() if fm.history then fm.history:onShowHist() end end },
            { "appbar.menu", _("Menu"), function() if fm.menu then fm.menu:onShowMenu() end end },
        }
    end

    local cell_w = math.floor(self.dimen.w / #items)
    local icon_size = S(22)
    local row = HorizontalGroup:new{}
    for _, item in ipairs(items) do
        table.insert(row, Tappable:new{
            callback = item[3],
            CenterContainer:new{
                dimen = Geom:new{ w = cell_w, h = S(54) },
                VerticalGroup:new{
                    align = "center",
                    IconWidget:new{ icon = item[1], width = icon_size, height = icon_size },
                    VerticalSpan:new{ width = S(2) },
                    TextWidget:new{ text = item[2], face = sansBold(10) },
                },
            },
        })
    end
    return VerticalGroup:new{
        LineWidget:new{ background = RULE, dimen = Geom:new{ w = self.dimen.w, h = S(1) } },
        row,
    }
end

-- Assembly (Zero-Overflow Measured Layout) --------------------------------

function HomeScreen:build()
    if self[1] then
        self[1]:free()
    end
    self.missing_covers = {}

    local function rule()
        return LineWidget:new{ background = RULE, dimen = Geom:new{ w = self.inner_w, h = S(1) } }
    end

    local pad_top = S(16)
    local gap_sm = S(11)
    local gap_md = S(13)
    local is_p2 = (self.page == 2)

    self.header_widget = self:header(is_p2)
    local nav_widget = self:navBar(is_p2)
    local inner_col

    if is_p2 then
        -- Measure every fixed section FIRST so Recent Reads shelf scales cleanly and NEVER overflows!
        local p2_top = S(14)
        local p2_gap = S(10)
        local glow = self:glowSection()
        local tools = self:quickToolsSection()
        local stats = self:statsStripSection()
        local nav_h = nav_widget:getSize().h
        local fixed_h = p2_top
            + self.header_widget:getSize().h
            + S(8) + S(1) + p2_gap      -- rule under header
            + p2_gap + S(1) + p2_gap    -- rule under shelf
            + glow:getSize().h
            + p2_gap + S(1) + p2_gap    -- rule under glow
            + tools:getSize().h
            + p2_gap + S(1) + p2_gap    -- rule under tools
            + stats:getSize().h
            + S(12)
        local avail_shelf_h = self.dimen.h - nav_h - fixed_h
        local max_cov_h = math.max(S(70), math.min(S(124), avail_shelf_h - S(54)))
        local shelf = self:recentShelfSection(max_cov_h)

        -- Distribute remaining vertical slack evenly across section gaps for museum-grade balance
        local used_base = p2_top + self.header_widget:getSize().h + S(8) + S(1)
            + shelf:getSize().h + S(1) + glow:getSize().h + S(1)
            + tools:getSize().h + S(1) + stats:getSize().h
        local target_inner_h = self.dimen.h - nav_h
        local free_slack = math.max(0, target_inner_h - used_base - 8 * p2_gap)
        -- Split slack into 9 vertical breathing bands (between rules + bottom breathing pad)
        local extra = math.floor(free_slack / 9)
        local g = p2_gap + extra

        local body = VerticalGroup:new{
            align = "left",
            VerticalSpan:new{ width = p2_top },
            self.header_widget,
            VerticalSpan:new{ width = S(8) },
            rule(),
            VerticalSpan:new{ width = g },
            shelf,
            VerticalSpan:new{ width = g },
            rule(),
            VerticalSpan:new{ width = g },
            glow,
            VerticalSpan:new{ width = g },
            rule(),
            VerticalSpan:new{ width = g },
            tools,
            VerticalSpan:new{ width = g },
            rule(),
            VerticalSpan:new{ width = g },
            stats,
        }
        local leftover = math.max(0, target_inner_h - body:getSize().h)
        inner_col = VerticalGroup:new{
            align = "left",
            body,
            VerticalSpan:new{ width = leftover },
        }
    else
        local weather_widget = self:weatherSection()
        local reading_widget = self:readingSection()
        local fb_widget = self:flashbackSection()

        local top_block = VerticalGroup:new{
            align = "left",
            VerticalSpan:new{ width = pad_top },
            self.header_widget,
            VerticalSpan:new{ width = gap_sm },
            rule(),
            VerticalSpan:new{ width = gap_md },
            weather_widget,
            VerticalSpan:new{ width = gap_md },
            rule(),
        }

        local function makeBottomBlock(include_fb)
            local bb = VerticalGroup:new{ align = "left" }
            if include_fb and fb_widget then
                table.insert(bb, rule())
                table.insert(bb, VerticalSpan:new{ width = S(8) })
                table.insert(bb, fb_widget)
                table.insert(bb, VerticalSpan:new{ width = S(8) })
            end
            table.insert(bb, rule())
            table.insert(bb, VerticalSpan:new{ width = gap_sm })
            table.insert(bb, reading_widget)
            table.insert(bb, VerticalSpan:new{ width = gap_sm })
            return bb
        end

        local bottom_block = makeBottomBlock(true)
        local nav_h = nav_widget:getSize().h
        local avail_sched_h = self.dimen.h
            - top_block:getSize().h
            - bottom_block:getSize().h
            - nav_h
            - 2 * gap_md

        -- If flashback quote squeezes schedule too tightly, omit it cleanly rather than overflowing
        if fb_widget and avail_sched_h < S(115) then
            fb_widget:free()
            fb_widget = nil
            bottom_block = makeBottomBlock(false)
            avail_sched_h = self.dimen.h
                - top_block:getSize().h
                - bottom_block:getSize().h
                - nav_h
                - 2 * gap_md
        end

        local sched_widget = self:scheduleSection(math.max(S(60), avail_sched_h))
        local leftover = math.max(0, avail_sched_h - sched_widget:getSize().h)

        inner_col = VerticalGroup:new{
            align = "left",
            top_block,
            VerticalSpan:new{ width = gap_md },
            sched_widget,
            VerticalSpan:new{ width = gap_md + leftover },
            bottom_block,
        }
    end

    self[1] = FrameContainer:new{
        padding = 0, margin = 0, bordersize = 0, background = WHITE,
        width = self.dimen.w, height = self.dimen.h,
        VerticalGroup:new{
            align = "left",
            HorizontalGroup:new{
                HorizontalSpan:new{ width = self.pad },
                inner_col,
            },
            nav_widget,
        },
    }
end

function HomeScreen:update(reload)
    if reload then
        self:loadData()
    end
    self:build()
    UIManager:setDirty(self, "ui")
end

function HomeScreen:extractMissingCovers()
    if not self.missing_covers or #self.missing_covers == 0 then return end
    local pending = self.missing_covers
    self.missing_covers = {}
    UIManager:scheduleIn(0.25, function()
        if not self.shown then return end
        for _, item in ipairs(pending) do
            HomeData.extractCover(item.file, item.w, item.h)
        end
        self:update(false)
    end)
end

-- Lifecycle & Events ------------------------------------------------------

function HomeScreen:onShow()
    self.shown = true
    UIManager:setDirty(self, "ui")
    self:extractMissingCovers()
    self:scheduleClock()
    if not self.dash then
        HubSync.pulseSync()
    end
    return true
end

function HomeScreen:scheduleClock()
    UIManager:unschedule(self.clock_task)
    UIManager:scheduleIn(61 - tonumber(os.date("%S")), self.clock_task)
end

function HomeScreen:onClockTick()
    if not self.shown then return end
    self:build()
    UIManager:setDirty(self, "ui")
    self:scheduleClock()
end

function HomeScreen:onHubSyncStarted()
    if not self.shown then return end
    self:build()
    local header_h = S(18) + self.header_widget:getSize().h + S(8)
    UIManager:setDirty(self, "ui", Geom:new{ x = 0, y = 0, w = self.dimen.w, h = header_h })
end

function HomeScreen:onHubSyncUpdated()
    if not self.shown then return end
    self:update(true)
    self:scheduleClock()
end

HomeScreen.onNetworkConnected = HomeScreen.onHubSyncStarted
HomeScreen.onNetworkDisconnected = HomeScreen.onHubSyncStarted

function HomeScreen:onSuspend()
    UIManager:unschedule(self.clock_task)
end

function HomeScreen:onResume()
    HubSync.restoreFromDeskMode()
    self:update(true)
    self:extractMissingCovers()
    self:scheduleClock()
end

function HomeScreen:onCloseWidget()
    self.shown = false
    UIManager:unschedule(self.clock_task)
    if self[1] then
        self[1]:free()
    end
    self.on_close()
end

function HomeScreen:onClose()
    UIManager:close(self)
    return true
end

function HomeScreen:onShowingReader()
    UIManager:close(self)
end
HomeScreen.onSetupShowReader = HomeScreen.onShowingReader

function HomeScreen:openBook(file)
    self.ui:openFile(file)
end

local not_forwarded = {
    tap = true, double_tap = true, hold = true, hold_pan = true, hold_release = true,
    pan = true, pan_release = true, touch = true,
}

function HomeScreen:onGesture(ev)
    if InputContainer.onGesture(self, ev) then
        return true
    end
    -- Swipe left/right smoothly toggles between Page 1 (Daily Brief) and Page 2 (Command Center).
    -- Swipe up/down on Left 40% adjusts frontlight brightness; Right 40% adjusts warmth.
    if ev.ges == "swipe" then
        if ev.direction == "west" and self.page == 1 then
            self:switchPage(2)
            return true
        elseif ev.direction == "east" and self.page == 2 then
            self:switchPage(1)
            return true
        elseif ev.direction == "east" or ev.direction == "west" then
            return true
        elseif (ev.direction == "north" or ev.direction == "south") and ev.pos then
            local sw = math.max(1, Screen:getWidth())
            local rx = ev.pos.x / sw
            local left_z = G_defaults:readSetting("DSWIPE_ZONE_LEFT_EDGE") or { x = 0, w = 2/5 }
            local right_z = G_defaults:readSetting("DSWIPE_ZONE_RIGHT_EDGE") or { x = 3/5, w = 2/5 }
            if rx >= left_z.x and rx <= (left_z.x + left_z.w) then
                if Device:hasFrontlight() then
                    local ev_name = (ev.direction == "north") and "IncreaseFlIntensity" or "DecreaseFlIntensity"
                    self.ui:handleEvent(Event:new(ev_name, ev))
                end
                return true
            elseif rx >= right_z.x and rx <= (right_z.x + right_z.w) then
                if Device:hasNaturalLight() then
                    local ev_name = (ev.direction == "north") and "IncreaseFlWarmth" or "DecreaseFlWarmth"
                    self.ui:handleEvent(Event:new(ev_name, ev))
                end
                return true
            end
        end
    end
    if not_forwarded[ev.ges] then
        return true
    end
    return self.ui:handleEvent(Event:new("Gesture", ev))
end

return HomeScreen
