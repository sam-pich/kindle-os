-- Persistent custom KOReader defaults for Kindle Paperwhite 6 (300 PPI, 1272x1696)
-- Read by KOReader's LuaDefaults (`defaults.custom.lua`); survives updates without modifying defaults.lua.
return {
    -- Ergonomic one-handed tap zones: generous 80% forward zone, crisp 20% left back strip
    DTAP_ZONE_FORWARD = { x = 1/5, y = 0, w = 4/5, h = 1 },
    DTAP_ZONE_BACKWARD = { x = 0, y = 0, w = 1/5, h = 1 },
    -- Top & bottom menu zones: wide tap bars, centered vertical-swipe pull zones
    DTAP_ZONE_MENU = { x = 1/6, y = 0, w = 4/6, h = 1/8 },
    DTAP_ZONE_MENU_EXT = { x = 2/5, y = 0, w = 1/5, h = 1/6 },
    DTAP_ZONE_CONFIG = { x = 1/6, y = 7/8, w = 4/6, h = 1/8 },
    DTAP_ZONE_CONFIG_EXT = { x = 2/5, y = 5/6, w = 1/5, h = 1/6 },
    -- Generous vertical side-swipe zones: Left 40% = Brightness, Right 40% = Warmth
    -- Leaves center 20% free for top-down menu / bottom-up config swipes & vertical scrolling.
    DSWIPE_ZONE_LEFT_EDGE = { x = 0, y = 0, w = 2/5, h = 1 },
    DSWIPE_ZONE_RIGHT_EDGE = { x = 3/5, y = 0, w = 2/5, h = 1 },
}
