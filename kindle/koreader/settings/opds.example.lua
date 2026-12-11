-- OPDS Catalogs (replace IPs with your home hub LAN & Tailscale addresses)
return {
    ["downloads"] = {},
    ["pending_syncs"] = {},
    ["servers"] = {
        [1] = {
            ["title"] = "Home Hub Library (LAN)",
            ["url"] = "http://192.168.1.50:47770/opds",
        },
        [2] = {
            ["title"] = "Home Hub Library (Tailscale)",
            ["url"] = "http://100.64.0.10:47770/opds",
        },
        [3] = {
            ["title"] = "Standard Ebooks",
            ["url"] = "https://standardebooks.org/feeds/opds",
        },
        [4] = {
            ["title"] = "Project Gutenberg",
            ["url"] = "https://m.gutenberg.org/ebooks.opds/?format=opds",
        },
    },
    ["settings"] = {},
}
