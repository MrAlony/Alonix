-- ==============================================================================
-- ALONIX INTEGRATED DEFAULTS (Keybinds & Session Autostart)
-- ==============================================================================
-- Maintained directly in Alonix (not in user edit_here/).
-- Users can override any of these in ~/.config/hypr/edit_here/.

hl.unbind("SUPER + Q")
hl.bind("SUPER + Q", hl.dsp.exec_cmd("alonix-run " .. terminal), { description = "Launch Terminal", submap_universal = true })

hl.unbind("SUPER + W")
hl.bind("SUPER + W", hl.dsp.exec_cmd("alonix-run " .. browser), { description = "Launch Browser", submap_universal = true })

hl.unbind("SUPER + E")
hl.bind("SUPER + E", hl.dsp.exec_cmd("alonix-run " .. fileManager), { description = "File Manager", submap_universal = true })

hl.unbind("SUPER + R")
hl.bind("SUPER + R", hl.dsp.exec_cmd("alonix-run " .. textEditor), { description = "Open Text Editor", submap_universal = true })

-- Canonical Alonix Spotlight (SUPER + SPACE) & Control Center (SUPER + ALT + SPACE)
hl.unbind("SUPER + SPACE")
hl.bind("SUPER + SPACE", hl.dsp.exec_cmd("alonix-run /usr/bin/alonix-spotlight"), { description = "Alonix Spotlight" })

hl.bind("SUPER + ALT + SPACE", hl.dsp.exec_cmd("pkill -x rofi; alonix-run /usr/bin/alonix-center"), { description = "Alonix Control Center" })

-- Windows in Dusky / Alonix GPU-VM companion
hl.bind("SUPER + SHIFT + W", hl.dsp.exec_cmd("alonix-run /usr/bin/windows-in-dusky"), { description = "Windows in Alonix" })

-- Fullscreen behavior (browser tab-bar preservation for helium)
hl.unbind("SUPER + A")
hl.bind("SUPER + A", function()
    local window = hl.get_active_window()
    if window and window.class == "helium" then
        hl.dispatch(hl.dsp.window.fullscreen_state({ internal = 2, client = 0, action = "toggle" }))
    else
        hl.dispatch(hl.dsp.window.fullscreen({ mode = "fullscreen", action = "toggle" }))
    end
end, { description = "Window Fullscreen" })

-- Autostart wallpaper engine (awww-daemon) and selected Waybar (12_modern_v)
hl.on("hyprland.start", function()
    hl.exec_cmd("awww-daemon")
    hl.exec_cmd("sh -c 'for i in 1 2 3 4 5 6 7 8 9 10; do awww query >/dev/null 2>&1 && break; sleep 0.3; done; IMG=$(awk \"{print \\$1}\" \"$HOME/.config/dusky/settings/dusky_theme/current_image\" 2>/dev/null); [ -f \"$IMG\" ] || IMG=\"$HOME/Pictures/wallpapers/active_theme/1083.jpg\"; awww img \"$IMG\" --transition-type none'")
    hl.exec_cmd("$HOME/user_scripts/waybar/waybar_toggle.sh")
end)
