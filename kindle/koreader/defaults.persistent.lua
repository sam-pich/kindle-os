-- Persistent KOReader defaults for Kindle Paperwhite 6 (300 PPI, 1272x1696)
-- Survives KOReader updates; never modifies core defaults.lua.
return {
    -- Ergonomic one-handed tap zones: generous 80% forward zone, crisp 20% left back strip
    DTAP_ZONE_FORWARD = { x = 1/5, y = 0, w = 4/5, h = 1 },
    DTAP_ZONE_BACKWARD = { x = 0, y = 0, w = 1/5, h = 1 },
    -- Crisp PW6 Carta 1300 refresh cadence (less flashing in light mode, clean black in dark mode)
    DGLOBAL_REFRESH_RATE = 12,
    DNIGHTMODE_FULL_REFRESH_COUNT = 6,
    -- Fast responsive page-turn tap recognition
    DTAP_ZONE_MENU = { x = 1/6, y = 0, w = 4/6, h = 1/8 },
    DTAP_ZONE_CONFIG = { x = 1/6, y = 7/8, w = 4/6, h = 1/8 },
}
