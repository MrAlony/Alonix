-- Alonix Hyprland Main Configuration (Hyprland Lua, derived from Dusky Linux)

hl.config({
    general = {
        border_size = 2,
        gaps_in = 6,
        gaps_out = 12,
        ["col.active_border"] = "0xeeff9e64",
        ["col.inactive_border"] = "0xaa414868",
        layout = "dwindle",
    },
    decoration = {
        rounding = 10,
        active_opacity = 0.96,
        inactive_opacity = 0.90,
    },
    misc = {
        disable_hyprland_logo = true,
        disable_splash_rendering = true,
        force_default_wallpaper = 0,
    },
})

-- Core Alonix bindings
hl.bind("SUPER + Q", hl.dsp.exec_cmd("alonix-run kitty"), { description = "Launch Terminal" })
hl.bind("SUPER + SPACE", hl.dsp.exec_cmd("alonix-run alonix-spotlight"), { description = "Alonix Spotlight" })
hl.bind("SUPER + C", hl.dsp.window.close(), { description = "Close Window" })
hl.bind("SUPER + M", hl.dsp.exec_cmd("hyprctl dispatch exit"), { description = "Exit Hyprland" })
hl.bind("SUPER + V", hl.dsp.window.float({ action = "toggle" }), { description = "Toggle Floating" })
hl.bind("SUPER + F", hl.dsp.window.fullscreen({ mode = "fullscreen", action = "toggle" }), { description = "Fullscreen" })

for i = 1, 4 do
    hl.bind("SUPER + " .. i, hl.dsp.exec_cmd("hyprctl dispatch workspace " .. i))
    hl.bind("SUPER + SHIFT + " .. i, hl.dsp.exec_cmd("hyprctl dispatch movetoworkspace " .. i))
end

-- User overrides (immune to system package updates)
pcall(require, "edit_here.hyprland")

-- On-demand session startup
hl.on("hyprland.start", function()
    hl.exec_cmd("systemctl --user import-environment WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE XDG_CURRENT_DESKTOP XDG_SESSION_TYPE XDG_SESSION_DESKTOP XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME PATH")
    hl.exec_cmd("alonix-run waybar")
    hl.exec_cmd("alonix-run kitty --title 'Alonix Desktop' -e bash -c \"echo '=== Alonix Desktop ==='; alonix why kitty; echo ''; echo 'Shortcuts: SUPER+Q (Terminal) | SUPER+Space (Spotlight) | SUPER+C (Close)'; exec bash\"")
end)
