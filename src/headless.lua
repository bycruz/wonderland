-- A screen with no window behind it: the plugins are wired the same way, the render
-- plugin draws into an offscreen target instead of a swapchain, and events are handed
-- in by hand.
--
--   local screen = headless.new(function(window, assets) return view end, { width = 800, height = 600 })
--   screen:draw()
--   screen:save("ui.png")
--
-- This is how a screen gets checked in a test, and how it gets rendered on a machine
-- with no display at all.
local WindowPlugin = require("wonderland.plugin.window")
local RenderPlugin = require("wonderland.plugin.render")
local TextPlugin = require("wonderland.plugin.text")
local LayoutPlugin = require("wonderland.plugin.layout")
local UIPlugin = require("wonderland.plugin.ui")

-- The atlas holds one glyph per character, so a font is baked for printable ASCII.
local CHARACTERS = " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"

local DEFAULT_PIXEL_HEIGHT = 18

-- How many moves a drag is handed in: enough that what a selection does between two of them is
-- exercised, which is nothing -- it is one selection from where it started to where it is now.
local DRAG_STEPS = 3

--- The screen, as a function of the state it shows: this is what gets rendered. `assets` is
--- what an image or a gif is loaded with, and it is handed over because the first screen is
--- built while the screen itself is still being made.
---@alias wonderland.Headless.View<Message = unknown> fun(window: wonderland.RenderWindow, assets: wonderland.Assets): wonderland.Element<Message>

---@class wonderland.headless
local headless = {}

--- A clipboard for a screen with no window: what a copy is put in and a paste comes out of, which
--- is all a test of either needs. A screen with no window has no system to ask.
local function memoryClipboard()
	local held = nil

	---@param text string
	local function setText(_, text)
		held = text
	end

	---@return string?
	local function getText()
		return held
	end

	local function clear()
		held = nil
	end

	local clipboard = { setText = setText, getText = getText, clear = clear }

	return clipboard --[[@as winit.Clipboard]]
end

---@class wonderland.Headless.Options<Message = unknown>
---@field width number
---@field height number
---@field fontPath string? # A ttf or otf to rasterise the default font from
---@field onMessage fun(message: Message)? # Called with every message the screen produces

---@class wonderland.Headless.Plugins<Message = unknown>
---@field window wonderland.plugin.Window<Message>
---@field render wonderland.plugin.Render<Message>
---@field text wonderland.plugin.Text<Message>
---@field layout wonderland.plugin.Layout<Message>
---@field ui wonderland.plugin.UI<Message>

--- A key pressed on a window: the member of `wonderland.Event` that types text.
---@class wonderland.KeyPressEvent
---@field window wonderland.RenderWindow
---@field name "keyPress"
---@field key winit.KeyName
---@field modifiers winit.KeyModifiers
---@field text string?
---@field repeated boolean?

--- An event as the plugins see it: winit's events with the window a screen draws against.
---@alias wonderland.Event
--- | { name: "aboutToWait" }
--- | { window: wonderland.RenderWindow, name: "windowClose" }
--- | { window: wonderland.RenderWindow, name: "redraw" }
--- | { window: wonderland.RenderWindow, name: "resize" }
--- | { window: wonderland.RenderWindow, name: "map" }
--- | { window: wonderland.RenderWindow, name: "create" }
--- | { window: wonderland.RenderWindow, name: "unmap", surfaceLost: boolean? }
--- | { window: wonderland.RenderWindow, name: "minimize" }
--- | { window: wonderland.RenderWindow, name: "restore" }
--- | { window: wonderland.RenderWindow, name: "trayClick" }
--- | { window: wonderland.RenderWindow, name: "trayMenu", id: string }
--- | { window: wonderland.RenderWindow, name: "mouseMove", x: number, y: number, touch: boolean? }
--- | { window: wonderland.RenderWindow, name: "mouseLeave" }
--- | { name: "mouseMotion", dx: number, dy: number }
--- | { window: wonderland.RenderWindow, name: "mouseScroll", dx: number, dy: number, x: number?, y: number?, pixels: boolean? }
--- | { window: wonderland.RenderWindow, name: "mousePress", x: number, y: number, button: number, touch: boolean? }
--- | { window: wonderland.RenderWindow, name: "mouseRelease", x: number, y: number, button: number, touch: boolean? }
--- | wonderland.KeyPressEvent
--- | { window: wonderland.RenderWindow, name: "keyRelease", key: winit.KeyName, modifiers: winit.KeyModifiers, repeated: boolean? }
--- | { window: wonderland.RenderWindow, name: "focusIn" }
--- | { window: wonderland.RenderWindow, name: "focusOut" }
--- | { window: wonderland.RenderWindow, name: "fileDrop", paths: string[], x: number, y: number }
--- | { window: wonderland.RenderWindow, name: "mediaKey", action: winit.MediaAction }
--- | { window: wonderland.RenderWindow, name: "touchStart", id: number, x: number, y: number, pressure: number }
--- | { window: wonderland.RenderWindow, name: "touchMove", id: number, x: number, y: number, pressure: number }
--- | { window: wonderland.RenderWindow, name: "touchEnd", id: number, x: number, y: number, pressure: number }
--- | { window: wonderland.RenderWindow, name: "touchCancel", id: number, x: number, y: number, pressure: number }

---@class wonderland.Headless<Message = unknown>
---@field width number
---@field height number
---@field shouldRedraw boolean?
---@field assets wonderland.Assets # Pictures, decoded once and uploaded: see `wonderland.Assets`
---@field window wonderland.RenderWindow # The stand-in the plugins lay out against
---@field clipboard winit.Clipboard # What a copy is put in and a paste comes out of, in memory
---@field plugins wonderland.Headless.Plugins<Message>
---@field order wonderland.Plugin[] # The plugins, in the order an event goes down them
---@field handler winit.EventManager # What an event is handed with, which a screen with no loop does nothing with
---@field windowPlugin wonderland.plugin.Window<Message>
---@field renderPlugin wonderland.plugin.Render<Message>
---@field textPlugin wonderland.plugin.Text<Message>
---@field layoutPlugin wonderland.plugin.Layout<Message>
---@field uiPlugin wonderland.plugin.UI<Message>
---@field view fun(self: wonderland.Headless<Message>, window: wonderland.RenderWindow, assets: wonderland.Assets): wonderland.Element<Message>
---@field onMessage fun(message: Message)?
local Headless = {}
Headless.__index = Headless

---@generic Message
---@param view wonderland.Headless.View<Message>
---@param opts wonderland.Headless.Options<Message>
---@return wonderland.Headless<Message>
function headless.new(view, opts)
	assert(view, "headless.new needs a view function")

	---@param window wonderland.RenderWindow
	---@param assets wonderland.Assets
	local function drawView(_, window, assets)
		return view(window, assets)
	end

	local self = setmetatable({
		width = opts.width,
		height = opts.height,
		view = drawView,
		onMessage = opts.onMessage,
		plugins = {},
	}, Headless)

	local windowPlugin = WindowPlugin.new({ type = "onWindowCreate" } --[[@as Message]])
	windowPlugin.headless = true
	self.plugins.window = windowPlugin
	local renderPlugin = RenderPlugin.new(windowPlugin)
	self.plugins.render = renderPlugin
	self.plugins.text = TextPlugin.new(renderPlugin)

	-- The view is called as an app's is -- as a method of what it draws -- rather than as the
	-- function it was handed, so that a thing wired over a screen is wired over an app the same
	-- way: see `wonderland.devtools`, which wraps whichever of the two it was built on.
	local layoutPlugin = LayoutPlugin.new(function(window)
		return self:view(window, self.assets)
	end, self.plugins.text, renderPlugin)
	self.plugins.layout = layoutPlugin
	self.plugins.ui = UIPlugin.new(layoutPlugin, renderPlugin)
	self.windowPlugin = windowPlugin
	self.renderPlugin = renderPlugin
	self.textPlugin = self.plugins.text
	self.layoutPlugin = layoutPlugin
	self.uiPlugin = self.plugins.ui

	-- Named as the shell names them, because what is wired here is the same screen: a panel over a
	-- screen asks for the layout, or the renderer, by the name an app asks for it by.
	self.plugins.window.name, self.plugins.render.name = "window", "render"
	self.plugins.text.name, self.plugins.layout.name, self.plugins.ui.name = "text", "layout", "ui"

	-- The same order the window shell asks the plugins in: an event goes down them, and the
	-- first message is the one the app hears, so a screen without a window behaves like one
	-- with. The layout is asked before the ui because it is the layout that knows where the
	-- pointer is, and a pointer that moved may be what a repaint is for.
	---@type wonderland.Plugin<Message>[]
	local order = {
		self.plugins.window,
		self.plugins.render,
		self.plugins.text,
		self.plugins.layout,
		self.plugins.ui,
	}

	self.order = order

	-- The window is only a size and a redraw flag: everything else a window offers is
	-- about being on screen, which this one is not. The plugins key their contexts on
	-- it, so it has to be the same table everywhere.
	---@type wonderland.RenderWindow
	self.window = { width = opts.width, height = opts.height, shouldRedraw = false }

	-- A window loop hands a handler to every event, and the plugins are written for one: a
	-- screen with no loop has none, so the events that would ask it for something do nothing.
	self.handler = {
		setMode = function() end,
		setTimeout = function() end,
		exit = function() end,
		close = function() end,
		requestRedraw = function() end,
	}
	self.plugins.render:registerHeadless(self.window)

	-- What a view function loads pictures with, as an app is handed one when its window is made.
	self.assets = assert(self.plugins.render.sharedResources).assets

	local fontManager = assert(self.plugins.render.sharedResources).fontManager

	fontManager:setDefault({
		family = opts.fontPath,
		pixelHeight = DEFAULT_PIXEL_HEIGHT,
		characters = CHARACTERS,
	})

	-- What a paste in a field comes out of and what a copy goes into, which a screen with no
	-- window keeps in memory: see `wonderland.headless`'s `clipboard`.
	self.clipboard = memoryClipboard()
	self.plugins.layout.clipboard = self.clipboard

	self.plugins.layout:register(self.window)

	---@type wonderland.Headless<Message>
	local finished = self

	return finished
end

--- Solves the view again and draws it, so the offscreen target holds what a window
--- would be showing.
---
--- A screen drawn by hand is built and drawn whatever it comes out to, which is what a windowed
--- screen asks for rather than is given: what an app draws into the frame itself -- the shapes of a
--- canvas, a texture another renderer has just filled -- is in the frame and not in the solve.
function Headless:draw()
	self.plugins.ui:refreshView(self.window)
	self.window.shouldRedraw = false

	local ctx = assert(self.plugins.render:getContext(self.window))
	self.plugins.render:draw(ctx)
end

--- The screen as RGBA with the top row first, which is what an image writer wants.
---@return string? pixels
---@return string? err
function Headless:getPixels()
	local ctx = assert(self.plugins.render:getContext(self.window))

	return self.plugins.render:getPixels(ctx)
end

---@param path string
---@return boolean? ok
---@return string? err
function Headless:save(path)
	local ctx = assert(self.plugins.render:getContext(self.window))

	return self.plugins.render:saveScreenshot(ctx, path)
end

--- Hands an event to the screen the way the window loop would, and passes whatever
--- message comes back to onMessage.
---@generic Message
---@param self wonderland.Headless<Message>
---@param event wonderland.Event
---@return Message? message
function Headless:event(event)
	local message

	for _, plugin in ipairs(self.order) do
		if plugin.event then
			message = plugin:event(event, self.handler)

			if message ~= nil then
				break
			end
		end
	end

	if message then
		-- A message is what an event came to, and what it left behind is owed a frame: this is the
		-- half of the window loop an app gets from `App:handle`, which a screen with no loop has to
		-- be told by whoever is driving it.
		self.plugins.ui:requestRedraw(self.window)

		if not (type(message) == "table" and message.type == "_inputRefresh") and self.onMessage then
			self.onMessage(message)
		end
	end

	return message
end

--- Presses and releases the left button at a point, then draws again.
---@generic Message
---@param self wonderland.Headless<Message>
---@param x number
---@param y number
---@return Message? message
function Headless:click(x, y)
	-- The events a window loop would hand over carry the window they happened in, and
	-- ours is the stand-in above: it is what the plugins key their contexts on.
	local window = self.window

	self:event({ name = "mousePress", window = window, x = x, y = y, button = 1 })
	local message = self:event({ name = "mouseRelease", window = window, x = x, y = y, button = 1 })

	self:draw()

	return message
end

--- Presses the left button at a point, moves it to another and lets it go -- which is what a drag
--- is, and what a selection with a pointer is made by -- then draws again.
---@generic Message
---@param self wonderland.Headless<Message>
---@param fromX number
---@param fromY number
---@param toX number
---@param toY number
---@return Message? message
function Headless:drag(fromX, fromY, toX, toY)
	local window = self.window

	self:event({ name = "mousePress", window = window, x = fromX, y = fromY, button = 1 })

	-- A few moves rather than one, which is what a hand does and what a drag is checked against:
	-- where the pointer went in between is not something the frame that comes out can tell.
	for step = 1, DRAG_STEPS do
		local at = step / DRAG_STEPS

		self:event({ name = "mouseMove", window = window,
			x = math.floor(fromX + (toX - fromX) * at + 0.5),
			y = math.floor(fromY + (toY - fromY) * at + 0.5) })
	end

	local message = self:event({ name = "mouseRelease", window = window, x = toX, y = toY, button = 1 })

	self:draw()

	return message
end

--- The plugins a screen is made of, by the names an app knows them by: what a thing that is about a
--- screen -- a panel over it, a test that wants the batch it wrote -- asks for rather than reaching
--- into the table the plugins are kept in.
---@generic Message = unknown, K: keyof wonderland.Headless.Plugins<Message>
---@param name K
---@return wonderland.Headless.Plugins<Message>[K]?
---@param self wonderland.Headless<Message>
function Headless:getPlugin(name)
	for _, plugin in ipairs(self.order) do
		if plugin.name == name then
			return plugin
		end
	end
end

function Headless:close()
	self.plugins.render:destroy(self.window)
end
return headless
