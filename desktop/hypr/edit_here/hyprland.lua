-- Alonix User Configuration Overlay (immune to system package updates)
-- Loaded last by ~/.config/hypr/hyprland.lua
local ok, _ = pcall(require, "edit_here.source.alonix_keybinds")
if not ok then
  -- Fallback before first `alonix render`
end
