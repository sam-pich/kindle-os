--[[--
On-Kindle Open Catalog Book Search & Download plugin for KOReader.

Routes search & download cleanly through kindle-hub (LAN first, automatic
on-demand Tailscale off-LAN) in a forked subprocess — zero UI-thread blocking.
Downloads directly into /mnt/us/books/Books/ and prompts for instant opening.
]]

local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local InputDialog = require("ui/widget/inputdialog")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffiutil = require("ffi/util")
local json = require("rapidjson")
local _ = require("gettext")
local T = ffiutil.template

local SETTINGS_DIR = DataStorage:getSettingsDir()
local AUTH_ENV = SETTINGS_DIR .. "/hub_auth.env"
local SEARCH_OUT = "/tmp/book_search_result.json"
local DL_OUT = "/tmp/book_dl_result.json"
local TS_HELPER = "/mnt/us/koreader/bin/ts_ondemand.sh"

local BookSearch = WidgetContainer:extend{
    name = "booksearch",
    is_doc_only = false,
}

local function stripJsonNulls(v)
    if type(v) == "userdata" then return nil end
    if type(v) == "table" then
        for k, val in pairs(v) do v[k] = stripJsonNulls(val) end
    end
    return v
end

local function shellQuote(s)
    return "'" .. tostring(s or ""):gsub("'", "'\\''") .. "'"
end

local function urlEncode(str)
    return (tostring(str or ""):gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function runAsyncShell(cmd, timeout_s, on_done)
    local pid = ffiutil.runInSubProcess(function()
        os.execute(cmd)
    end, false, false)
    if not pid or pid < 0 then
        on_done(false, "Failed to start worker")
        return
    end
    local started = os.time()
    local function poll()
        if ffiutil.isSubProcessDone(pid) then
            on_done(true)
            return
        end
        if os.time() - started > timeout_s then
            pcall(ffiutil.terminateSubProcess, pid)
            on_done(false, "Timed out")
            return
        end
        UIManager:scheduleIn(0.3, poll)
    end
    UIManager:scheduleIn(0.25, poll)
end

function BookSearch:onDispatcherRegisterActions()
    Dispatcher:registerAction("book_search_open", {
        category = "none",
        event = "OpenBookSearch",
        title = _("Open Catalog Book Search"),
        general = true,
    })
end

function BookSearch:init()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function BookSearch:addToMainMenu(menu_items)
    menu_items.book_search = {
        text = _("Open Catalog Book Search"),
        sorting_hint = "search",
        callback = function()
            self:openSearchDialog()
        end,
    }
end

function BookSearch:onOpenBookSearch()
    self:openSearchDialog()
    return true
end

function BookSearch:ensureWifiThen(fn)
    if NetworkMgr:isWifiOn() then
        fn(false)
        return
    end
    local wait_msg = InfoMessage:new{ text = _("Waking Wi-Fi for catalog search…") }
    UIManager:show(wait_msg)
    NetworkMgr:enableWifi()
    local tries = 0
    local function waitWifi()
        tries = tries + 1
        if NetworkMgr:isWifiOn() and NetworkMgr:isConnected() then
            UIManager:close(wait_msg)
            fn(true)
            return
        end
        if tries > 25 then
            UIManager:close(wait_msg)
            UIManager:show(InfoMessage:new{ text = _("Wi-Fi did not connect."), timeout = 3 })
            return
        end
        UIManager:scheduleIn(0.5, waitWifi)
    end
    UIManager:scheduleIn(0.8, waitWifi)
end

function BookSearch:openSearchDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("Open Catalog Book Search"),
        input_hint = _("Book title or author…"),
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Search"),
                    is_enter_default = true,
                    callback = function()
                        local q = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        if q ~= "" then
                            self:ensureWifiThen(function(wifi_owned)
                                self:doSearch(q, wifi_owned)
                            end)
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function BookSearch:doSearch(query, wifi_owned)
    local loading = InfoMessage:new{ text = T(_("Searching catalogs for “%1”…"), query) }
    UIManager:show(loading)

    local enc_q = urlEncode(query)
    os.remove(SEARCH_OUT)
    local script = string.format([[
        . %s 2>/dev/null || true
        HUB_URL="${HUB_URL:-http://192.168.1.50:47770}"
        TS_HUB_URL="${TS_HUB_URL:-http://100.64.0.10:47770}"
        CURL_EX=""
        TS_UP=0
        if ! /usr/bin/curl -fsS --connect-timeout 1.2 --max-time 2 "${HUB_URL}/v1/time" >/dev/null 2>&1; then
            if [ -x %s ] && [ -s /var/local/tailscale/tailscaled.state ]; then
                R="$(%s up 2>/dev/null || true)"
                case "$R" in
                    READY:proxy) TS_UP=1; HUB_URL="${TS_HUB_URL}"; CURL_EX="--proxy http://127.0.0.1:1055" ;;
                    READY:tun)   TS_UP=1; HUB_URL="${TS_HUB_URL}" ;;
                esac
            fi
        fi
        /usr/bin/curl -fsS $CURL_EX --connect-timeout 4 --max-time 22 \
            -H "Authorization: Bearer ${HUB_TOKEN}" \
            "${HUB_URL}/v1/catalog/search?q=%s" -o %s 2>/dev/null || printf '{"error":"Search failed or hub unreachable"}' > %s
        [ "$TS_UP" -eq 1 ] && %s down >/dev/null 2>&1 || true
    ]], shellQuote(AUTH_ENV), shellQuote(TS_HELPER), shellQuote(TS_HELPER), enc_q, shellQuote(SEARCH_OUT), shellQuote(SEARCH_OUT), shellQuote(TS_HELPER))

    runAsyncShell("/bin/sh -c " .. shellQuote(script), 30, function(ok, err)
        UIManager:close(loading)
        if not ok then
            UIManager:show(InfoMessage:new{ text = _("Search failed: ") .. tostring(err), timeout = 3 })
            if wifi_owned then NetworkMgr:disableWifi() end
            return
        end
        local f = io.open(SEARCH_OUT, "r")
        local raw = f and f:read("*a") or ""
        if f then f:close() end
        local pok, data = pcall(json.decode, raw)
        if pok and type(data) == "table" then data = stripJsonNulls(data) end
        if not pok or type(data) ~= "table" or data.error then
            UIManager:show(InfoMessage:new{ text = (type(data) == "table" and data.error) or _("No response from hub."), timeout = 3 })
            if wifi_owned then NetworkMgr:disableWifi() end
            return
        end
        local results = type(data.results) == "table" and data.results or {}
        if #results == 0 then
            UIManager:show(InfoMessage:new{ text = _("No results found."), timeout = 3 })
            if wifi_owned then NetworkMgr:disableWifi() end
            return
        end
        self:showResults(query, results, wifi_owned)
    end)
end

function BookSearch:showResults(query, results, wifi_owned)
    local items = {}
    local menu
    for _, b in ipairs(results) do
        local meta = {}
        if b.author and b.author ~= "" then meta[#meta + 1] = b.author end
        if b.year and b.year ~= "" then meta[#meta + 1] = b.year end
        meta[#meta + 1] = string.upper(b.ext or "EPUB")
        if b.size and b.size ~= "" then meta[#meta + 1] = b.size end
        items[#items + 1] = {
            text = b.title or "Book",
            mandatory = table.concat(meta, " · "),
            callback = function()
                UIManager:close(menu)
                self:downloadBook(b, wifi_owned)
            end,
        }
    end
    menu = Menu:new{
        title = T(_("Catalog: %1 (%2)"), query, #items),
        item_table = items,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        close_callback = function()
            if wifi_owned then NetworkMgr:disableWifi() end
        end,
    }
    UIManager:show(menu)
end

function BookSearch:downloadBook(book, wifi_owned)
    local msg = InfoMessage:new{ text = T(_("Downloading “%1”…"), book.title or "book") }
    UIManager:show(msg)

    local req_body = json.encode({
        download_url = book.download_url or "",
        title = book.title or "",
        author = book.author or "",
        dest_subdir = "Books",
    })

    os.remove(DL_OUT)
    local script = string.format([[
        . %s 2>/dev/null || true
        HUB_URL="${HUB_URL:-http://192.168.1.50:47770}"
        TS_HUB_URL="${TS_HUB_URL:-http://100.64.0.10:47770}"
        CURL_EX=""
        TS_UP=0
        if ! /usr/bin/curl -fsS --connect-timeout 1.2 --max-time 2 "${HUB_URL}/v1/time" >/dev/null 2>&1; then
            if [ -x %s ] && [ -s /var/local/tailscale/tailscaled.state ]; then
                R="$(%s up 2>/dev/null || true)"
                case "$R" in
                    READY:proxy) TS_UP=1; HUB_URL="${TS_HUB_URL}"; CURL_EX="--proxy http://127.0.0.1:1055" ;;
                    READY:tun)   TS_UP=1; HUB_URL="${TS_HUB_URL}" ;;
                esac
            fi
        fi
        RESP="$(/usr/bin/curl -fsS $CURL_EX --connect-timeout 4 --max-time 90 \
            -H "Authorization: Bearer ${HUB_TOKEN}" \
            -H "Content-Type: application/json" \
            -d %s "${HUB_URL}/v1/catalog/download" 2>/dev/null || true)"
        if [ -z "$RESP" ]; then
            printf '{"ok":false,"error":"Hub download failed"}' > %s
        else
            printf '%%s' "$RESP" > /tmp/book_dl_meta.json
            LD_LIBRARY_PATH="/mnt/us/koreader/libs" /mnt/us/koreader/luajit -e '
                package.cpath = "/mnt/us/koreader/common/?.so;/mnt/us/koreader/libs/lib?.so;/mnt/us/koreader/?.so;" .. package.cpath
                local j = require("rapidjson")
                local f = io.open("/tmp/book_dl_meta.json", "r")
                local ok, d = pcall(j.decode, f:read("*a"))
                f:close()
                if ok and type(d) == "table" and d.inbox_id and d.filename then
                    io.write(d.inbox_id, "\t", d.dest_subdir or "Books", "\t", d.filename, "\n")
                end
            ' > /tmp/book_dl_item.tsv 2>/dev/null || true
            IFS="$(printf '\t')" read -r IID SUB FN < /tmp/book_dl_item.tsv
            if [ -n "$IID" ] && [ -n "$FN" ]; then
                mkdir -p "/mnt/us/books/${SUB}"
                OUT="/mnt/us/books/${SUB}/${FN}"
                if /usr/bin/curl -fsS $CURL_EX --connect-timeout 3 --max-time 60 \
                    -H "Authorization: Bearer ${HUB_TOKEN}" \
                    "${HUB_URL}/v1/inbox/file/${IID}" -o "${OUT}.part" 2>/dev/null && [ -s "${OUT}.part" ]; then
                    mv -f "${OUT}.part" "${OUT}"
                    /usr/bin/curl -fsS $CURL_EX --connect-timeout 2 --max-time 5 \
                        -H "Authorization: Bearer ${HUB_TOKEN}" \
                        -H "Content-Type: application/json" \
                        -d "{\"id\":\"${IID}\"}" "${HUB_URL}/v1/inbox/ack" >/dev/null 2>&1 || true
                    LD_LIBRARY_PATH="/mnt/us/koreader/libs" /mnt/us/koreader/luajit -e '
                        package.cpath = "/mnt/us/koreader/common/?.so;/mnt/us/koreader/libs/lib?.so;/mnt/us/koreader/?.so;" .. package.cpath
                        local j = require("rapidjson")
                        local f = io.open("/tmp/book_dl_result.json", "w")
                        f:write(j.encode({ok=true, path=arg[1], filename=arg[2]}))
                        f:close()
                    ' "${OUT}" "${FN}"
                else
                    rm -f "${OUT}.part"
                    printf '{"ok":false,"error":"Transfer to Kindle failed"}' > %s
                fi
            else
                printf '{"ok":false,"error":"Download failed"}' > %s
            fi
        fi
        [ "$TS_UP" -eq 1 ] && %s down >/dev/null 2>&1 || true
    ]], shellQuote(AUTH_ENV), shellQuote(TS_HELPER), shellQuote(TS_HELPER), shellQuote(req_body), shellQuote(DL_OUT), shellQuote(DL_OUT), shellQuote(DL_OUT), shellQuote(TS_HELPER))

    runAsyncShell("/bin/sh -c " .. shellQuote(script), 120, function(ok, err)
        UIManager:close(msg)
        if wifi_owned then
            UIManager:scheduleIn(0.6, function() NetworkMgr:disableWifi() end)
        end
        if not ok then
            UIManager:show(InfoMessage:new{ text = _("Download failed: ") .. tostring(err), timeout = 4 })
            return
        end
        local f = io.open(DL_OUT, "r")
        local raw = f and f:read("*a") or ""
        if f then f:close() end
        local pok, res = pcall(json.decode, raw)
        if not pok or type(res) ~= "table" or not res.ok then
            UIManager:show(InfoMessage:new{ text = (type(res) == "table" and res.error) or _("Download failed."), timeout = 4 })
            return
        end
        UIManager:show(ConfirmBox:new{
            text = T(_("Downloaded:\n%1\n\nOpen book now?"), res.filename),
            ok_text = _("Open Now"),
            cancel_text = _("Stay Here"),
            ok_callback = function()
                local ReaderUI = require("apps/reader/readerui")
                ReaderUI:showReader(res.path)
            end,
        })
    end)
end

return BookSearch
