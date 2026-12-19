-- Programs used throughout the config
local M = {}
M.terminal = "kitty"
M.fileManager = "thunar"
M.browser = "firefox"
M.menu = "rofi -show apps"
M.clipboard = "cliphist list | rofi -dmenu -p clipboard | cliphist decode | wl-copy"
M.mainMod = "SUPER"
-- from the breeze-cursors package (Breeze_Light is the white variant)
M.cursorTheme = "breeze_cursors"
M.cursorSize = 24
-- Desktop background, read at startup:
--   "animated": livewall (config in ~/.config/livewall/config)
--   "picture":  the image from ~/.config/backgrounds, shown by awww
-- A host can override it in host.lua: require("conf.variables").wallpaper = "picture"
M.wallpaper = "animated"
return M
