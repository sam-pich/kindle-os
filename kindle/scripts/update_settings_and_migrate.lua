#!/mnt/us/koreader/luajit
--[[--
Standalone pure-Lua migration & settings updater (zero ffi/utf8proc dependency).
Runs cleanly while KOReader is stopped:
  1. Organizes top-level /mnt/us/books files into Books/, Philosophy/, Academic-PDFs/ (plus Articles/, Magazine/)
     moving each book together with its matching .sdr sidecar.
  2. Rewrites moved paths in /mnt/us/koreader/history.lua, settings.reader.lua (lastfile), and bookinfo_cache.sqlite3.
  3. Applies curated editorial typography, AutoWarmth, AutoDim, AutoSuspend, Footer, Dictionaries,
     VocabBuilder, OPDS, Screensaver, and CoverBrowser settings to settings.reader.lua.
]]

package.path = "/mnt/us/koreader/?.lua;/mnt/us/koreader/common/?.lua;/mnt/us/koreader/frontend/?.lua;" .. package.path
package.cpath = "/mnt/us/koreader/libs/lib?.so;/mnt/us/koreader/?.so;" .. package.cpath

local lfs = require("libs/libkoreader-lfs")
local ok_sq, SQ3 = pcall(require, "lua-ljsqlite3/init")

local BOOKS_ROOT = "/mnt/us/books"
local KOREADER_DIR = "/mnt/us/koreader"

-- Clean deterministic Lua table serializer (matches KOReader LuaSettings format)
local function serialize(val, indent)
    indent = indent or ""
    local t = type(val)
    if t == "number" or t == "boolean" then
        return tostring(val)
    elseif t == "string" then
        return string.format("%q", val)
    elseif t == "table" then
        local keys = {}
        for k in pairs(val) do keys[#keys + 1] = k end
        if #keys == 0 then return "{}" end
        table.sort(keys, function(a, b)
            if type(a) == type(b) then return a < b end
            return type(a) == "number"
        end)
        local out = { "{" }
        local next_ind = indent .. "    "
        for _, k in ipairs(keys) do
            local ks = type(k) == "number" and ("[" .. k .. "]") or ("[" .. string.format("%q", tostring(k)) .. "]")
            out[#out + 1] = next_ind .. ks .. " = " .. serialize(val[k], next_ind) .. ","
        end
        out[#out + 1] = indent .. "}"
        return table.concat(out, "\n")
    end
    return "nil"
end

local function loadLuaTable(path)
    local ok, tbl = pcall(dofile, path)
    if ok and type(tbl) == "table" then return tbl end
    return {}
end

local function saveLuaTable(path, header, tbl)
    local tmp = path .. ".tmp"
    local f = assert(io.open(tmp, "w"))
    f:write("-- ", header, "\nreturn ", serialize(tbl, ""), "\n")
    f:close()
    assert(os.rename(tmp, path))
end

local SUBDIRS = { "Books", "Philosophy", "Academic-PDFs", "Articles", "Magazine" }
for _, d in ipairs(SUBDIRS) do
    lfs.mkdir(BOOKS_ROOT .. "/" .. d)
end

local PHILO_PATTERNS = {
    "kant", "nietzsche", "kierkegaard", "spinoza", "hume", "locke", "hobbes",
    "descartes", "machiavelli", "aquinas", "augustine", "camus", "karl marx",
    "engels", "freud", "epictetus", "confucius", "rousseau", "voltaire",
    "pascal", "francis bacon", "adam smith", "thoreau", "plato", "aristotle",
    "schopenhauer", "hegel", "sartre", "marcus aurelius", "seneca",
    "capitalist realism", "mark fisher", "wittgenstein", "bertrand russell",
    "charles darwin", "galileo", "isaac newton", "albert einstein",
    "thomas henry huxley", "stoic", "meditations", "philosophy", "ethics",
}

local function classifyFile(fname)
    local low = fname:lower()
    if low:match("%.pdf$") or low:match("%.djvu$") then
        return "Academic-PDFs"
    end
    for _, pat in ipairs(PHILO_PATTERNS) do
        if low:find(pat, 1, true) then
            return "Philosophy"
        end
    end
    return "Books"
end

local function isBookFile(fname)
    local low = fname:lower()
    return low:match("%.epub$") or low:match("%.pdf$") or low:match("%.mobi$")
        or low:match("%.azw3?$") or low:match("%.cbz$") or low:match("%.cbr$")
        or low:match("%.fb2$") or low:match("%.djvu$") or low:match("%.txt$")
end

-- 1. Move top-level books + matching .sdr sidecars cleanly
local moved_map = {}
local counts = { Books = 0, Philosophy = 0, ["Academic-PDFs"] = 0 }

for entry in lfs.dir(BOOKS_ROOT) do
    if entry ~= "." and entry ~= ".." and not entry:match("^%.") then
        local full = BOOKS_ROOT .. "/" .. entry
        local mode = lfs.attributes(full, "mode")
        if mode == "file" and isBookFile(entry) then
            local dest_sub = classifyFile(entry)
            local new_full = BOOKS_ROOT .. "/" .. dest_sub .. "/" .. entry
            if os.rename(full, new_full) then
                moved_map[full] = new_full
                counts[dest_sub] = (counts[dest_sub] or 0) + 1
                local stem = entry:gsub("%.[^%.]+$", "")
                local old_sdr = BOOKS_ROOT .. "/" .. stem .. ".sdr"
                if lfs.attributes(old_sdr, "mode") == "directory" then
                    os.rename(old_sdr, BOOKS_ROOT .. "/" .. dest_sub .. "/" .. stem .. ".sdr")
                end
            end
        end
    end
end

print(string.format("ORGANIZED: Books=%d Philosophy=%d Academic-PDFs=%d", counts.Books, counts.Philosophy, counts["Academic-PDFs"]))

-- 2. Migrate /mnt/us/koreader/history.lua
local hist_path = KOREADER_DIR .. "/history.lua"
if lfs.attributes(hist_path, "mode") == "file" then
    local hist_tbl = loadLuaTable(hist_path)
    local updated = 0
    for _, item in ipairs(hist_tbl) do
        if type(item) == "table" and item.file and moved_map[item.file] then
            item.file = moved_map[item.file]
            updated = updated + 1
        end
    end
    if type(hist_tbl.readhist) == "table" then
        for _, item in ipairs(hist_tbl.readhist) do
            if type(item) == "table" and item.file and moved_map[item.file] then
                item.file = moved_map[item.file]
                updated = updated + 1
            end
        end
    end
    saveLuaTable(hist_path, "./history.lua", hist_tbl)
    print("HISTORY MIGRATED:", updated)
end

-- 3. Update bookinfo_cache.sqlite3 directory column so CoverBrowser stays instant
local bdb = KOREADER_DIR .. "/settings/bookinfo_cache.sqlite3"
if ok_sq and lfs.attributes(bdb, "mode") == "file" then
    local ok_c, conn = pcall(SQ3.open, bdb)
    if ok_c and conn then
        local updated_bi = 0
        pcall(function()
            local stmt = conn:prepare("UPDATE bookinfo SET directory = ? WHERE directory = ? AND filename = ?;")
            for old_p, new_p in pairs(moved_map) do
                local old_dir, fname = old_p:match("^(.-)/([^/]+)$")
                local new_dir = new_p:match("^(.-)/[^/]+$")
                if old_dir and new_dir and fname then
                    stmt:reset():bind(new_dir .. "/", old_dir .. "/", fname):step()
                    updated_bi = updated_bi + 1
                end
            end
            stmt:close()
        end)
        conn:close()
        print("BOOKINFO CACHE UPDATED:", updated_bi)
    end
end

-- 4. Update settings.reader.lua cleanly
local sr_path = KOREADER_DIR .. "/settings.reader.lua"
local sr = loadLuaTable(sr_path)

if sr.lastfile and moved_map[sr.lastfile] then
    sr.lastfile = moved_map[sr.lastfile]
    print("LASTFILE MIGRATED ->", sr.lastfile)
end

sr.home_dir = BOOKS_ROOT
sr.inbox_dir = BOOKS_ROOT
sr.lastdir = BOOKS_ROOT

-- Power, Wi-Fi & Circadian Ottawa AutoWarmth + AutoDim + AutoSuspend
sr.auto_disable_wifi = true
sr.auto_suspend_timeout_seconds = 600
sr.autodim_starttime_minutes = 3
sr.autodim_fraction = 25
sr.autodim_duration_seconds = 5
sr.autowarmth_activate = 1
sr.autowarmth_easy_mode = true
sr.autowarmth_fl_off_during_day = true
sr.autowarmth_latitude = 45.43
sr.autowarmth_longitude = -75.66
sr.autowarmth_location = "Ottawa"
sr.autowarmth_timezone = -5

-- Editorial Typography & 300 PPI PW6 E-Ink Rendering
sr.cre_font = "Literata"
sr.fallback_font = "Charis"
sr.cre_font_family_fonts = {
    ["serif"] = "Literata",
    ["sans-serif"] = "Inter",
    ["monospace"] = "JetBrains Mono",
}
sr.copt_font_size = 21
sr.copt_font_gamma = 18
sr.copt_font_hinting = 2
sr.copt_font_kerning = 3
sr.copt_smooth_scaling = 1
sr.copt_line_spacing = 108
sr.copt_h_page_margins = { [1] = 24, [2] = 24 }
sr.copt_t_page_margin = 18
sr.copt_b_page_margin = 16
sr.hyph_alg = "English_US.pattern"
sr.hyph_soft_hyphens_only = false
sr.hyph_trust_soft_hyphens = false

-- Minimal Editorial Bottom Bar with Chapter Ticks
sr.footer = sr.footer or {}
sr.footer.text_font_face = "/mnt/us/fonts/Inter-Regular.ttf"
sr.footer.text_font_size = 13
sr.footer.progress_style_thin = true
sr.footer.progress_style_thin_height = 4
sr.footer.toc_markers = true
sr.footer.toc_markers_width = 2
sr.footer.all_at_once = true
sr.footer.chapter_progress = true
sr.footer.chapter_time_to_read = true
sr.footer.book_time_to_read = true
sr.footer.percentage = true
sr.footer.time = true
sr.footer.battery = true
sr.footer.battery_hide_threshold = 40
sr.footer.container_height = 16
sr.footer.container_bottom_padding = 2
sr.footer.item_prefix = "icons"
sr.footer.items_separator = "dot"

-- Modern Offline Dictionaries Order
sr.dicts_order = {
    [1] = "English (Wiktionary + WordNet)",
    [2] = "Etymology (Etymonline)",
    [3] = "French -> English",
    [4] = "English -> French",
}
sr.dicts_disabled = {}

-- Enable Vocabulary Builder & OPDS
sr.vocabulary_builder = { enabled = true, with_context = true }
sr.plugins_disabled = sr.plugins_disabled or {}
sr.plugins_disabled["opds"] = nil
sr.plugins_disabled["vocabbuilder"] = nil

-- Sleep Screen: Full-bleed Current Book Cover + Subtle Bottom Progress Pill
sr.screensaver_type = "cover"
sr.screensaver_show_message = true
sr.screensaver_message = "%T  ·  %p%"
sr.screensaver_message_position = "bottom"
sr.screensaver_message_container = "box"
sr.screensaver_message_alpha = 85
sr.screensaver_stretch_images = false
sr.screensaver_img_background = "black"
sr.screensaver_hide_fallback_msg = true

-- Cover Browser Mosaic Polish
sr.display_mode = "mosaic"
sr.nb_cols_portrait = 3
sr.nb_rows_portrait = 3
sr.show_progress_in_mosaic = true
sr.show_progress_percentage_instead_of_dots = true
sr.hint_opened = true

-- Homescreen settings
sr.homescreen = sr.homescreen or {}
sr.homescreen.show_on_start = true
sr.homescreen.home_icon = true
sr.homescreen.auto_sync_on_wifi = true
sr.homescreen.auto_pulse_on_wake = true
sr.homescreen.show_quote = true

saveLuaTable(sr_path, "./settings.reader.lua", sr)
print("SETTINGS.READER.LUA UPDATED SUCCESSFULLY")
