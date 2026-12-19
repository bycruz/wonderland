local hood = require("hood")
local backend = require("wonderland.backend")

---@class wonderland.plugin.Window.Context
---@field window winit.Window
---@field surface hood.Surface? # Nil between an unmap that took the surface away and the next map

---@class wonderland.plugin.Window<Message = unknown>: wonderland.Plugin<Message>
---@field mainCtx wonderland.plugin.Window.Context?
---@field contexts table<winit.Window | wonderland.RenderWindow, wonderland.plugin.Window.Context>
---@field const onWindowCreate Message
---@field const instance hood.Instance
---@field headless boolean? # A stand-in screen has no surface to create on map
local WindowPlugin = {}
WindowPlugin.__index = WindowPlugin

---@generic Message
---@param onWindowCreate Message
---@return wonderland.plugin.Window<Message>
function WindowPlugin.new(onWindowCreate)
	local isDebug = os.getenv("DEBUG") and true or false

	local instance = hood.Instance.new({ backend = backend.name, flags = isDebug and { "validate" } or {} })

	return setmetatable({ contexts = {}, instance = instance, onWindowCreate = onWindowCreate }, WindowPlugin)
end

---@param window winit.Window | wonderland.RenderWindow
function WindowPlugin:register(window)
	local native = window --[[@as winit.Window]]
	local surface = self.instance:createSurface(native)

	local windowCtx = {
		window = native,
		surface = surface,
	}

	self.mainCtx = self.mainCtx or windowCtx
	self.contexts[window] = windowCtx
end

---@param window winit.Window | wonderland.RenderWindow
---@return wonderland.plugin.Window.Context?
function WindowPlugin:getContext(window)
	return self.contexts[window]
end

---@param event wonderland.Event
---@param handler winit.EventManager
function WindowPlugin:event(event, handler)
	if self.headless then
		-- A headless window is a stand-in, not a platform window: there is no surface to create on
		-- map. A close still reaches here and asks the loop to end, as it does for a real one.
		if event.name == "windowClose" then
			handler:exit()
		end

		return nil
	end

	-- onWindowCreate is not passed the window as the update will be triggered
	-- with the new window anyway.
	if event.name == "map" then
		if not self:getContext(event.window) then
			self:register(event.window)
			return self.onWindowCreate
		end

		-- A window whose surface the platform took away on its unmap -- Android does whenever the
		-- app leaves the screen -- has a new one now; the renderer makes its swapchain for it.
		local ctx = assert(self:getContext(event.window))
		if ctx.surface == nil then
			ctx.surface = self.instance:createSurface(event.window --[[@as winit.Window]])
		end
	elseif event.name == "create" then
		self:register(event.window)
		return self.onWindowCreate
	elseif event.name == "windowClose" then
		local ctx = self:getContext(event.window)
		if ctx == self.mainCtx then
			handler:exit()
		else
			self.contexts[event.window] = nil
			local closeWindow = handler.close --[[@as fun(self: winit.EventManager, window: winit.Window)]]
			closeWindow(handler, event.window --[[@as winit.Window]])
		end
	end
end

return WindowPlugin
