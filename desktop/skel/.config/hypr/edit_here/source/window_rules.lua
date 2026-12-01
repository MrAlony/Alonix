-- ==============================================================================
-- USER CONFIGURATION: window_rules.lua
-- ==============================================================================
-- Add your custom window rules here.
-- These will override or add to the defaults found in ~/.config/hypr/source/
--
-- Syntax:
--   hl.window_rule({
--       name  = "my-rule-name",            -- unique identifier (required)
--       match = { class = "^kitty$" },     -- match table
--       float = true,
--   })
--
--   hl.layer_rule({
--       name  = "my-layer-rule",
--       match = { namespace = "^waybar$" },
--       blur  = true,
--   })
--
-- See: https://wiki.hypr.land/configuring/core/rules/window-rules/
-- ==============================================================================

-- Waydroid App Integration
hl.window_rule({
    name  = "waydroid-dialogs-float",
    match = {
        class = "^(Waydroid|waydroid.*)$",
        title = "^(Confirm|Alert|Open with|Select|Choose|Permission|Volume|Settings|Bluetooth).*"
    },
    float  = true,
    center = true,
})

-- Dusky Software Store (Pacseek / Dusky Store) & Installer Rules
hl.window_rule({
    name   = "float-dusky-store",
    match  = { class = "^(dusky_store)$" },
    float  = true,
    size   = { 1150, 750 },
    center = true,
})

hl.window_rule({
    name   = "float-pacseek",
    match  = { class = "^(pacseek)$" },
    float  = true,
    size   = { 1080, 720 },
    center = true,
})

hl.window_rule({
    name   = "float-dusky-installer",
    match  = { class = "^(dusky_installer)$" },
    float  = true,
    size   = { 750, 450 },
    center = true,
})
