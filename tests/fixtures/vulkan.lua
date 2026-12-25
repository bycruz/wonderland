--- Whether an app can be set up here. The plugins of a screen open Vulkan before there is a window,
--- and a build machine may have none: say why, and let the tests which need it skip.
local WindowPlugin = require("wonderland.plugin.window")

local ok, err = pcall(WindowPlugin.new, {})
if not ok then print("tests of a whole app skipped: " .. tostring(err)) end

---@type boolean
return ok
