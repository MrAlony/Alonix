-- ==============================================================================
-- ALONIX DEFAULT APPLICATIONS & ROFI AUTO-DISMISS WRAPPER
-- ==============================================================================
terminal    = "kitty"
fileManager = "thunar"
menu        = "rofi -show drun"
browser     = os.execute("command -v zen-browser >/dev/null 2>&1") and "zen-browser" or "firefox"
textEditor  = "mousepad"

-- Auto-dismiss any open Rofi menu when non-Rofi Hyprland shortcuts fire.
do
    local orig_bind = hl.bind
    local rofi_desc_hints = {
        "rofi", "spotlight", "launch menu", "power menu", "emoji", "calculator",
        "clipboard", "notification", "shader", "animation", "glance",
        "screenshot", "keybind", "matugen theme", "windows in dusky", "dusky gpu",
    }
    local function is_rofi_bind(opts)
        if type(opts) ~= "table" then return false end
        if opts.mouse or opts.repeating or opts.release or opts.non_consuming or opts.transparent then
            return true
        end
        local desc = type(opts.description) == "string" and opts.description:lower() or ""
        for _, hint in ipairs(rofi_desc_hints) do
            if desc:find(hint, 1, true) then
                return true
            end
        end
        return false
    end

    hl.bind = function(key, action, opts)
        if is_rofi_bind(opts) or action == nil then
            return orig_bind(key, action, opts)
        end
        local wrapped = function()
            hl.exec_cmd("pkill -x rofi 2>/dev/null || true")
            if type(action) == "function" then
                return action()
            end
            return hl.dispatch(action)
        end
        return orig_bind(key, wrapped, opts)
    end
end
