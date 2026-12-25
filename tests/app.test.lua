-- The app shell: what an app defines, the plugins it is made of, and what a message does.
--
-- These are the parts that need no window: a plugin is added, an event goes down the plugins
-- in the order they were added, and what a message comes to is handed to the app.
local test = require("lde-test")
local wonderland = require("wonderland")
local hasVulkan = require("tests.fixtures.vulkan")

---@generic T
---@param list T[]?
---@param index number
---@return T
local function itemAt(list, index)
	local value = list ~= nil and list[index] or nil
	if value == nil then error("missing item at " .. tostring(index)) end
	return value
end

--- The handler the event loop hands an event over with, so an event can be sent by hand.
---@return winit.EventManager, { mode: winit.EventLoopMode? }
local function handler()
	---@type { mode: winit.EventLoopMode? }
	local seen = {}

	---@type winit.EventManager
	local manager = {
		setMode = function(_, mode) seen.mode = mode end,
		setTimeout = function() end,
		exit = function() end,
		close = function() end,
		requestRedraw = function() end,
	}

	return manager, seen
end

--- A window nothing is drawn in: these tests are about what a message does, not about what it
--- is drawn into.
local function aWindow()
	local window = {}

	---@cast window winit.Window
	return window
end

---@param name "resize"|"keyPress"?
---@return winit.Event
local function anEvent(name)
	local window = aWindow()

	if name == "keyPress" then
		return {
			name = "keyPress",
			window = window,
			key = "a",
			modifiers = { shift = false, lock = false, ctrl = false, alt = false, super = false },
		}
	end

	return { name = "resize", window = window }
end

--- A view's window and assets: the default view reads neither, so these are the smallest
--- typed stand-ins that satisfy the surface an app view is handed.
---@return wonderland.RenderWindow, wonderland.App.Assets
local function aViewSurface()
	local window = { width = 0, height = 0 }
	local assets = {
		image = function(_, _)
			return nil
		end,
		gif = function(_, _)
			error("this test's view has no gif")
		end,
		stream = function(_, _)
			error("this test's view has no stream")
		end,
	}

	return window, assets
end

--- A plugin of the smallest kind there is: it remembers the app it was added to, and answers
--- every event with the message it was made with.
---@param name string
---@param message unknown
---@return wonderland.Plugin, { app: wonderland.App?, event: string? }
local function plugin(name, message)
	---@type { app: wonderland.App?, event: string? }
	local taken = {}

	---@type wonderland.Plugin
	local built = {
		name = name,
		build = function(_, app) taken.app = app end,
		event = function(_, event)
			taken.event = event.name
			return message
		end,
	}

	return built, taken
end

test.it("an app keeps its own state, which is what its class names", function()
	---@class ClicksApp: wonderland.App
	---@field clicks number
	local app = wonderland.app("Wonderland")

	test.equal(app.title, "Wonderland")
	test.equal(#app.plugins, 0, "nothing is installed until it is run")
	test.falsy(app.init, "and nothing is set up until an app says so")

	local seen = 0
	function app:init()
		self.clicks = 3
		seen = self.clicks
	end

	app:setup(nil)
	test.equal(seen, 3, "what init sets is set on the app")
end)

test.skipIf(not hasVulkan)("two apps are two apps: each has its own state, plugins and window", function()
	-- The state an app keeps is its own, so it is read back through the app's own calls.
	local pressed, otherPressed = nil, nil

	---@class FirstApp: wonderland.App
	---@field clicks number
	---@field press fun(self: FirstApp)
	local first = wonderland.app("first")

	function first:init()
		self.clicks = 0
	end
	function first:press()
		self.clicks = self.clicks + 1
		pressed = self.clicks
	end

	---@class SecondApp: wonderland.App
	---@field clicks number
	---@field press fun(self: SecondApp)
	local second = wonderland.app("second")

	function second:init()
		self.clicks = 0
	end
	function second:press()
		self.clicks = self.clicks + 1
		otherPressed = self.clicks
	end

	first:setup()
	second:setup(nil)

	first:press()
	test.equal(pressed, 1, "the first app counts its own presses")
	test.equal(otherPressed, nil, "and the second has not been pressed at all")

	second:press()
	test.equal(otherPressed, 1, "the second counts its own")
	test.equal(pressed, 1, "and the first is where it was")

	test.equal(first.title, "first")
	test.equal(second.title, "second")
	test.equal(#first.plugins, 5, "one has the plugins a screen needs")
	test.equal(#second.plugins, 0, "and the other was told it wants none")
	test.falsy(first.windowPlugin == second.windowPlugin, "no window, no renderer, nothing shared")
end)

test.skipIf(not hasVulkan)("the plugins a screen needs are installed by setup, in the order they hang off each other", function()
	local app = wonderland.app():setup()

	test.equal(#app.plugins, 5)
	test.equal(itemAt(app.plugins, 1).name, "window")
	test.equal(itemAt(app.plugins, 2).name, "render")
	test.equal(itemAt(app.plugins, 3).name, "text")
	test.equal(itemAt(app.plugins, 4).name, "layout")
	test.equal(itemAt(app.plugins, 5).name, "ui")
	test.equal(app:getPlugin("ui"), itemAt(app.plugins, 5))
	test.equal(app:getPlugin("nothing"), nil, "and one that is not there is nothing")
end)

test.skipIf(not hasVulkan)("a plugin is added after them, and told about the app", function()
	local mine, taken = plugin("mine")
	local app = wonderland.app():setup():plugin(mine)

	test.equal(#app.plugins, 6)
	test.equal(app.plugins[6], mine, "after the ones the shell installed")
	test.equal(taken.app, app)
end)

test.it("an app can say it wants none of them, and name its own", function()
	local mine = plugin("mine")
	local none = wonderland.app():setup(nil)
	local some = wonderland.app():setup(mine)

	test.equal(#none.plugins, 0, "nil names none of them")
	test.equal(#some.plugins, 1)
	test.equal(some.plugins[1], mine, "and a plugin names itself")
end)

test.skipIf(not hasVulkan)("init runs once the shell has filled the app's fields in", function()
	local seen = {}

	---@class InitApp: wonderland.App
	---@field clicks number
	local app = wonderland.app()
	function app:init()
		seen.title = self.title
		seen.plugins = #self.plugins
		self.clicks = 7
		seen.clicks = self.clicks
	end

	app:setup()

	test.equal(seen.title, "Wonderland", "the shell's fields are there first")
	test.equal(seen.plugins, 5, "and so are its plugins")
	test.equal(seen.clicks, 7, "so what init sets is set on the app")
end)

test.it("an event goes down the plugins in order, and the first message is the one update gets", function()
	local first, firstTaken = plugin("first")
	local second, secondTaken = plugin("second", "from the second plugin")

	local app = wonderland.app():setup(first, second)
	local events, seen = handler()

	test.equal(app:dispatch(anEvent(), events), "from the second plugin")
	test.equal(firstTaken.event, "resize", "the first plugin was asked first, and said nothing")
	test.equal(secondTaken.event, "resize")
	test.equal(seen.mode, "wait", "and the loop is told to wait for the next event")
end)

test.it("the app's own event is handed what the plugins did not claim", function()
	---@class EventApp: wonderland.App<string>
	local app = wonderland.app()
	local asked, seen = {}, {}

	app.event = function(_, event, _handler)
		---@cast event winit.Event
		seen[#seen + 1] = event.name
		return "mine"
	end

	app:setup({
		name = "keys",
		event = function(_, event)
			---@cast event winit.Event
			asked[#asked + 1] = event.name

			if event.name == "keyPress" then
				return "claimed"
			end
		end,
	})

	local events = handler()

	test.equal(app:dispatch(anEvent("keyPress"), events), "claimed", "a plugin claimed it, so the app is not asked")
	test.equal(#seen, 0)

	test.equal(app:dispatch(anEvent("resize"), events), "mine", "an event nothing claimed is the app's")
	test.equal(seen[1], "resize")
	test.equal(#asked, 2, "and the plugin was asked about both")
end)

test.it("a message is handed to the app, and what it returns is the task", function()
	local seen = {}

	local app = wonderland.app()
	app.update = function(_, message)
		seen[#seen + 1] = message
		return { type = "closeWindow" }
	end

	local task = app:handle("pressed", aWindow())

	test.equal(#seen, 1)
	test.equal(seen[1], "pressed")
	test.equal(task and task.type, "closeWindow")
end)

test.it("a view is empty until the app says what it looks like", function()
	local app = wonderland.app():setup(nil)

	local window, assets = aViewSurface()
	test.equal(app:view(window, assets).childCount, 0)
end)

-- What the loop does when a window it knows about owes a frame: it takes what is queued and draws
-- it. A window that is not on screen is not drawn, so a frame it owes is not a reason for the loop
-- to spin -- which is the difference between an app in the tray that sits still and one that keeps
-- the loop busy doing nothing at all. The loop itself is stubbed: this is what `app.run` decides.
test.skipIf(not hasVulkan)("a window that is not on screen is not one the loop waits on", function()
	local winit = require("winit")

	-- The one window the loop knows about: it is owed a frame, and whether it is on screen is what
	-- decides whether that frame is the loop's to draw.
	local window = aWindow()
	window.width, window.height = 10, 10
	window.shouldRedraw, window.visible = true, false

	local callback = nil ---@type winit.EventHandler?
	local mode = nil ---@type winit.EventLoopMode?

	local loop = { windows = { one = window } }

	---@param self winit.EventLoop
	---@param given winit.Window
	loop.register = function(self, given) end

	---@param self winit.EventLoop
	---@param given winit.Window
	loop.close = function(self, given) end

	---@param given winit.EventHandler
	loop.run = function(_, given)
		callback = given
	end

	loop.new = function() return loop end

	---@type winit.EventLoop
	local typedLoop = loop

	local loopNew = winit.EventLoop.new
	local fromEventLoop = winit.Window.fromEventLoop
	local clipboardNew = winit.Clipboard.new

	-- The plugins are the real ones: what is stubbed is the window they draw in and the loop that
	-- asks about it, which is the part a test has no display for.
	local clipboard = {
		setText = function() end,
		getText = function() end,
		clear = function() end,
	}

	---@type winit.Clipboard
	local typedClipboard = clipboard

	---@diagnostic disable-next-line: inject-field
	winit.EventLoop.new = function() return typedLoop end
	winit.Window.fromEventLoop = function(_) return window end
	winit.Clipboard.new = function() return typedClipboard end

	local ok, err = pcall(function()
		wonderland.app():run()

		local handler = {
			---@param given winit.EventLoopMode
			setMode = function(_, given) mode = given end,
			setTimeout = function() end,
		}
		---@cast handler winit.EventManager

		local run = assert(callback)
		run({ name = "aboutToWait" }, handler)
		test.equal(mode, "wait", "a frame owed by a window that is not on screen does not wake the loop")

		window.visible = true
		window.shouldRedraw = true
		run({ name = "aboutToWait" }, handler)
		test.equal(mode, "poll", "and one owed by a window that is on screen does")
	end)

	winit.EventLoop.new, winit.Window.fromEventLoop, winit.Clipboard.new = loopNew, fromEventLoop, clipboardNew

	assert(ok, err)
end)

test.it("a key that only moved a field's caret or its selection asks for the frame that shows it", function()
	local app = wonderland.app():setup({
		name = "keys",
		event = function()
			return { type = "_inputRefresh" }
		end
	})
	local asked = 0
	local ui = app.uiPlugin
	if ui == nil then
		ui = setmetatable({}, { __index = require("wonderland.plugin.ui") }) --[[@as wonderland.plugin.UI]]
		app.uiPlugin = ui
	end
	ui.requestRedraw = function() asked = asked + 1 end

	app:dispatch(anEvent("keyPress"), (handler()))
	test.equal(asked, 1)
end)
