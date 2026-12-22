-- The app: the class an application is. The plugins a screen needs are already in it, so an
-- app says what its screen looks like and what a message does, and nothing else.
--
--   ---@class MyApp: wonderland.App
--   ---@field clicks number
--   local App = wonderland.app("Wonderland")
--
--   function App:init() self.clicks = 0 end
--   function App:view() return div():style(SCREEN) end
--   function App:update(message) ... end
--
--   App:run()
--
-- The calls an app may define are the ones the shell makes -- `init`, `view`, `update` and
-- `event` -- and one it leaves out is simply not made. What the app knows about itself it
-- keeps on itself, and the class the app is declared with says what those fields are: `self`
-- is the app, in every method.
local winit = require("winit")
local Atlas = require("wonderland.font.atlas")
local WindowPlugin = require("wonderland.plugin.window")
local RenderPlugin = require("wonderland.plugin.render")
local TextPlugin = require("wonderland.plugin.text")
local LayoutPlugin = require("wonderland.plugin.layout")
local UIPlugin = require("wonderland.plugin.ui")

local app = {}

--- What update is told when a window has been made. The plugins are attached to that window
--- before the app hears about it, so anything the app does with this message has a screen to
--- do it on.
---@type { type: "windowCreated" }
local WINDOW_CREATED = { type = "windowCreated" }

--- A window the shell created. winit owns the underlying window; `kind` is an
--- application-defined tag so an app can tell its own windows apart.
---@class wonderland.Window: winit.Window
---@field kind string? # Application-defined tag from the createWindow task

---@alias wonderland.Task
--- | { type: "createWindow", width: number?, height: number?, kind: string? }
--- | { type: "closeWindow" }

--- Something that adds itself to an app. It is handed the app when it is added, and asked for
--- a message on every event, in the order the plugins were added: the first one to return a
--- message is the one update hears from.
---@class wonderland.Plugin<Message = unknown>
---@field name string? # For an app that wants to find it again
---@field build (fun(self: wonderland.Plugin<Message>, app: wonderland.App<Message>): unknown?)? # Called when it is added
---@field event (fun(self: wonderland.Plugin<Message>, event: wonderland.Event, handler: winit.EventManager): Message?)?

--- The assets a view is handed. A view loads images, gifs and streams through these.
---@interface wonderland.App.Assets
---@field image fun(self: wonderland.App.Assets, path: string): wonderland.Asset?
---@field gif fun(self: wonderland.App.Assets, path: string): wonderland.Stream
---@field stream fun(self: wonderland.App.Assets, opts: { width: number?, height: number?, layers: number?, delay: number?, source: wonderland.FrameSource? }): wonderland.Stream

--- An application. What an app keeps on itself is declared as a class that extends this one,
--- and the app is then a value of that class, so `self` is typed in every method:
---
---   ---@class MyApp: wonderland.App
---   ---@field clicks number
---   local App = wonderland.app("Wonderland")
---
---   function App:init() self.clicks = 0 end
---
--- An app's own fields are the app's own typing, and each `wonderland.app()` call is its own
--- app, so two apps keep two of everything. The four calls an app may define are fields here
--- rather than methods, so defining one is a definition of something the shell looks for.
---@class wonderland.App<Message = unknown>
---@field title string
---@field font string? # A family name, or a ttf to draw text with: this machine's own sans otherwise
---@field pixelHeight number # How tall the default font is drawn, in pixels
---@field characters string # What the default font is baked for, before anything else is packed
---@field assets wonderland.Assets? # Pictures, decoded once and uploaded: see `wonderland.Assets`
---@field clipboard winit.Clipboard? # What the system's clipboard holds, where the platform has one
---@field plugins wonderland.Plugin<Message>[] # In the order they were added
---@field pendingTicks { fn: wonderland.Tick, window: wonderland.RenderWindow?, cancelled: boolean? }[] # Registered before a screen was
---@field onTick fun(self: wonderland.App, fn: wonderland.Tick, window: wonderland.RenderWindow?): wonderland.plugin.UI.Ticker
---@field every fun(self: wonderland.App, seconds: number, fn: wonderland.Tick): wonderland.plugin.UI.Ticker
---@field present fun(self: wonderland.App, window: wonderland.RenderWindow)
---@field init (fun(self: wonderland.App<Message>): unknown?)? # Once the shell has filled the app in
---@field view fun(self: wonderland.App<Message>, window: wonderland.RenderWindow, assets: wonderland.App.Assets): wonderland.Element<Message> # What the screen looks like
---@field update (fun(self: wonderland.App<Message>, message: Message, window: winit.Window?): wonderland.Task?)? # What a message does
---@field event (fun(self: wonderland.App<Message>, event: winit.Event, handler: winit.EventManager): Message?)? # Events no plugin claimed
---@field installed boolean
-- The plugins the shell installed, kept as typed fields rather than looked up by name. They
-- are the shell's own: an app that wants one asks for it with `getPlugin`.
---@field windowPlugin wonderland.plugin.Window<Message>?
---@field renderPlugin wonderland.plugin.Render<Message>?
---@field textPlugin wonderland.plugin.Text<Message>?
---@field layoutPlugin wonderland.plugin.Layout<Message>?
---@field uiPlugin wonderland.plugin.UI<Message>?
local App = {}
App.__index = App

--- The plugins the shell installs, by the names an app asks for them by.
---@class wonderland.App.Plugins<Message = unknown>
---@field window wonderland.plugin.Window<Message>
---@field render wonderland.plugin.Render<Message>
---@field text wonderland.plugin.Text<Message>
---@field layout wonderland.plugin.Layout<Message>
---@field ui wonderland.plugin.UI<Message>

--- An app with the plugins a screen needs, which are installed when it is run: what they are
--- is not something an app has to think about.
---@generic Message = unknown
---@param title string?
---@return wonderland.App<Message>
function app.new(title)
	return setmetatable({
		title = title or "Wonderland",
		-- A machine with something else in mind says so with FONT=, which is how a test draws the
		-- same screen on two machines.
		font = os.getenv("FONT"),
		pixelHeight = 18,
		characters = Atlas.ASCII,
		plugins = {},
		pendingTicks = {},
	}, App)
end

--- Adds a plugin, after everything already in the app: it is the app's own, so it is asked
--- for a message after the ones the shell installed.
---@generic Message
---@param plugin wonderland.Plugin<Message>
---@return wonderland.App<Message>
---@param self wonderland.App<Message>
function App:plugin(plugin)
	self.plugins[#self.plugins + 1] = plugin

	if plugin.build then
		plugin:build(self)
	end

	return self
end

---@generic Message = unknown
---@overload fun(self: wonderland.App<Message>, name: "layout"): wonderland.plugin.Layout<Message>?
---@overload fun(self: wonderland.App<Message>, name: "render"): wonderland.plugin.Render<Message>?
---@overload fun(self: wonderland.App<Message>, name: "text"): wonderland.plugin.Text<Message>?
---@overload fun(self: wonderland.App<Message>, name: "ui"): wonderland.plugin.UI<Message>?
---@overload fun(self: wonderland.App<Message>, name: "window"): wonderland.plugin.Window<Message>?
---@param name string
---@return wonderland.Plugin<Message>?
---@param self wonderland.App<Message>
function App:getPlugin(name)
	for _, plugin in ipairs(self.plugins) do
		if plugin.name == name then
			return plugin
		end
	end
end

--- Work of the app's own, asked for on the clock the screen is on: what a thing the app is doing
--- with a file, a device or a network answers with when nothing else is happening. The callback is
--- handed the time it was called at and the window it is for, and answers how many seconds it
--- wants before it is called again -- nothing at all to be done with.
---
--- It may be called before the app is run, which is where an app's own setup usually goes: the
--- registrations are kept and handed to the screen when there is one. See `wonderland.Tick`, and
--- `App:every` for the case that only wants a callback at a rate.
---@param fn wonderland.Tick
---@param window wonderland.RenderWindow?
---@return wonderland.plugin.UI.Ticker
---@param self wonderland.App
function App:onTick(fn, window)
	if self.uiPlugin then
		return self.uiPlugin:onTick(fn, window)
	end

	-- What is kept is the registration, and what is answered is a handle on it: a cancelled
	-- registration is one the screen is never told about, so what it is cancelled on is what is
	-- kept rather than what was handed back.
	local kept = { fn = fn, window = window }

	self.pendingTicks[#self.pendingTicks + 1] = kept

	---@type wonderland.plugin.UI.Ticker
	local pending = {
		fn = fn,
		window = window,
		cancel = function()
			kept.cancelled = true
		end,
		present = function()
			if window ~= nil then
				window.shouldRedraw = true
			end
		end,
	}

	return pending
end

--- The same, for a callback that just wants to be called at a rate: a clock the app draws, a
--- file it is reading, a device it is polling. The screen is drawn again after each call, because
--- what an app asks to be woken this way for is usually something it is showing.
---@param seconds number
---@param fn wonderland.Tick
---@return wonderland.plugin.UI.Ticker
---@param self wonderland.App
function App:every(seconds, fn)
	return self:onTick(function(at, window)
		fn(at, window)
		self:present(window)

		return seconds
	end)
end

--- How long a frame of a window's display lasts, in seconds: what an animation of the app's own is
--- stepped at, so it moves at the rate the display shows rather than a rate guessed for it. See
--- `UI:intervalOf`.
---@param window wonderland.RenderWindow
---@return number
---@param self wonderland.App
function App:frameInterval(window)
	if self.uiPlugin then
		return self.uiPlugin:intervalOf(window)
	end
	return 1 / 60
end

--- A frame now, rather than at the display's own rate: what an app that has just been given
--- something new to show asks for. See `UI:present`.
---@param window wonderland.RenderWindow
---@param self wonderland.App
function App:present(window)
	if self.uiPlugin then
		self.uiPlugin:present(window)
	else
		window.shouldRedraw = true
	end
end

-- The screen, as the plugins it is made of. Each is handed the one before it, because the
-- window owns the gpu instance, the renderer owns the device, text is measured into that, the
-- layout needs the text, and the ui is the layout's quads in the renderer.
---@generic Message
---@param self wonderland.App<Message>
local function screenPlugins(self)
	-- The view is handed the assets rather than reaching for them, because it is called again by
	-- the layout and the field is only filled in when a window is made: see `App:created`.
	local windowPlugin = WindowPlugin.new(WINDOW_CREATED --[[@as Message]])
	local renderPlugin = RenderPlugin.new(windowPlugin)
	local textPlugin = TextPlugin.new(renderPlugin)
	---@param w wonderland.RenderWindow
	local function view(w)
		local draw = assert(self.view)
		local assets = assert(self.assets)
		return draw(self, w, assets)
	end

	local layoutPlugin = LayoutPlugin.new(view, textPlugin, renderPlugin)
	local uiPlugin = UIPlugin.new(layoutPlugin, renderPlugin)
	self.windowPlugin, self.renderPlugin, self.textPlugin = windowPlugin, renderPlugin, textPlugin
	self.layoutPlugin, self.uiPlugin = layoutPlugin, uiPlugin

	-- Named as well, so an app that wants the renderer, or to replace one of these, can ask
	-- for it by name.
	windowPlugin.name, renderPlugin.name = "window", "render"
	textPlugin.name, layoutPlugin.name, uiPlugin.name = "text", "layout", "ui"
end

--- Everything a screen needs, before the event loop starts: the plugins, and then the app's
--- own `init`, once the shell has filled its fields in. `run` does this; it is here for an app
--- that wants the plugins and no loop, and for a test.
---@generic Message
---@param ... wonderland.Plugin<Message>? # The plugins to run: none of them names the defaults, nil names none
---@return wonderland.App<Message>
---@param self wonderland.App<Message>
function App:setup(...)
	if self.installed then
		return self
	end

	self.installed = true

	if select("#", ...) == 0 then
		screenPlugins(self)

		self:plugin(assert(self.windowPlugin))
		self:plugin(assert(self.renderPlugin))
		self:plugin(assert(self.textPlugin))
		self:plugin(assert(self.layoutPlugin))
		self:plugin(assert(self.uiPlugin))
	else
		for index = 1, select("#", ...) do
			local plugin = select(index, ...)

			if plugin then
				self:plugin(plugin)
			end
		end
	end

	if self.init then
		self:init()
	end

	-- What the app asked to be woken for before there was a screen to ask: an app registers these
	-- in its own setup, which runs long before a window exists.
	if self.uiPlugin then
		for _, pending in ipairs(self.pendingTicks) do
			if not pending.cancelled then
				self.uiPlugin:onTick(pending.fn, pending.window)
			end
		end

		self.pendingTicks = {}
	end

	return self
end

--- The screen, as a function of the state it shows. Empty by default: an app that has not said
--- what its screen looks like draws nothing. `assets` is what an image or a gif is loaded with,
--- and it is an argument rather than a field an app reads because the first screen is built
--- before the app is handed one.
---@param _window wonderland.RenderWindow
---@param _assets wonderland.App.Assets
---@return wonderland.Element
---@param self wonderland.App
function App:view(_window, _assets)
	return require("wonderland").div()
end

--- A window being made is where the plugins attach to it: the gpu, the font, the screen.
---@param window winit.Window
---@param self wonderland.App
function App:created(window)
	window:setTitle(self.title)

	local render = self.renderPlugin
	local layout = self.layoutPlugin

	if render then
		render:register(window)

		-- What a view function loads pictures with. It is taken here rather than by the app,
		-- because it only exists once there is a device: this is the window being made, which is
		-- before the first screen is built. See `App:view`.
		self.assets = assert(render.sharedResources).assets

		-- What text is drawn in unless it names a font of its own: a family or a file the app
		-- named, or whatever this machine draws with where it named nothing. Nothing is baked
		-- here: a glyph is packed when a line holding it is first measured, and the characters
		-- an app named are the ones packed before that -- see `wonderland.font.Atlas`.
		local fonts = assert(render.sharedResources).fontManager

		fonts:setDefault({
			family = self.font,
			pixelHeight = self.pixelHeight,
			characters = self.characters,
		})
	end

	if layout then
		layout:register(window)
	end
end

--- Events go down the plugins in the order they were added, and whatever none of them claimed
--- is handed to the app's own `event`, if it has one. The first message either of them hands
--- back is the one update is given.
---
--- The shell does nothing with an event itself: a window being drawn is the ui plugin's, and one
--- that changed size is the ui plugin's too, so this is a walk down the plugins and then, for
--- whatever none of them claimed, the app.
---@generic Message
---@param event winit.Event
---@param handler winit.EventManager
---@return Message?
---@param self wonderland.App<Message>
function App:dispatch(event, handler)
	local setMode = handler.setMode --[[@as fun(self: winit.EventManager, mode: winit.EventLoopMode)]]
	setMode(handler, "wait")

	for _, plugin in ipairs(self.plugins) do
		if plugin.event then
			local message = plugin:event(event, handler)

			if message ~= nil then
				-- What a key did to a field's caret or its selection is the screen's own business: the
				-- app is not told of it, so the frame that shows it is asked for here.
				if type(message) == "table" and message.type == "_inputRefresh"
				and self.uiPlugin and event.window ~= nil then
					self.uiPlugin:requestRedraw(event.window)
				end

				return message
			end
		end
	end

	if self.event then
		return self:event(event, handler)
	end
end

--- A message is what an event came to: the app does what it does with it, and the frame that
--- shows what it did is asked for -- not built, because a frame is built once however many
--- events asked for one, and a drag is hundreds of them. See `app.run`: the loop is what turns
--- what the events asked for into the frames that come out of it. A screen that comes out the
--- same as the one before it is not uploaded, so a frame that changed nothing costs the layout
--- and no more.
---@generic Message
---@param message Message
---@return wonderland.Task?
---@param self wonderland.App<Message>
---@param window winit.Window?
function App:handle(message, window)
	if type(message) == "table" and message.type == "windowCreated" and window ~= nil then
		self:created(window)
	end

	local task = self.update and self:update(message, window)

	if self.uiPlugin and window ~= nil then
		self.uiPlugin:requestRedraw(window)
	end

	return task
end

--- Runs the app: the plugins, the app's own `init`, and then the window and its event loop.
--- Called with no plugins it is the screen's own; with `nil` it is none of them, which is how
--- an app that wires its own screen, or has no window at all, says so.
---@param ... wonderland.Plugin?
---@param self wonderland.App
function App:run(...)
	self:setup(...)

	return app.run(self)
end

-- The event loop, the main window, and the two calls it makes on the app: an event goes down
-- the plugins and comes back as a message, and the message goes to the app.
--
-- Nothing is torn down when the loop ends. Giving the gpu's resources back takes real time --
-- a texture array, a swapchain, a device -- and an app whose last window has closed is on its
-- way out, where the process ending is what reclaims them and costs nothing. A screen that is
-- not the end of the process is the case that wants it, and says so: see `RenderPlugin:destroy`
-- and `wonderland.headless`'s `close`.
---@param self wonderland.App
function app.run(self)
	local eventLoop = winit.EventLoop.new()
	winit.Window.fromEventLoop(eventLoop)

	-- What the program copies to and pastes from, and what a paste in a field comes out of: the
	-- system's clipboard is the program's rather than a window's -- a paste lands wherever the
	self.clipboard = winit.Clipboard.new(eventLoop)

	if self.layoutPlugin then
		self.layoutPlugin.clipboard = self.clipboard
	end

	-- Whether events are coming in faster than the loop can take them one at a time, which is what
	-- decides whether the loop waits for the next event or takes what is already queued. Only an
	-- event that came to something counts: a pointer being moved is an event either way, and an
	-- event that changed nothing is one the loop should wait out rather than take more of.
	local flowed = false

	-- What each window was last known to be on screen, because a window that comes back is a
	-- window whose frame is out of date by however long it was away: it is asked for one as soon
	-- as it is visible again rather than waiting for something else to happen to it. A window no
	-- backend tracks the visibility of is one that is shown, as it is below.
	---@type table<winit.Window, boolean>
	local hiddenWindows = {}

	eventLoop:run(function(event, handler)
		---@cast event winit.Event
		---@cast handler winit.EventManager
		local eventWindow = nil
		if event.name ~= "aboutToWait" and event.name ~= "mouseMotion" then
			eventWindow = event.window
		end
		-- A frame is a screen, and a screen is built once for it: what an event does is what the
		-- app does with the message it came to, and what it leaves behind is the frame the loop
		-- draws next. See `App:handle`, which is where that frame is asked for.
		local message = self:dispatch(event, handler)

		-- A window that is not on screen is not drawn, and so what its events left behind is not a
		-- burst to keep up with: taking what is already queued would be the loop spinning while
		-- nothing is shown. See the wait below, which such a window does not cut short either.
		if message and eventWindow and eventWindow.visible ~= false then
			flowed = true
		end

		if message and not (type(message) == "table" and message.type == "_inputRefresh") then
			local task = self.handle and self.handle(self, message, eventWindow)

			if task then
				if task.type == "createWindow" then
					local w = winit.Window.new(eventLoop, task.width or 800, task.height or 600)
					---@cast w wonderland.Window
					if task.kind then w.kind = task.kind end
					eventLoop:register(w)
				elseif task.type == "closeWindow" and eventWindow ~= nil then
					hiddenWindows[eventWindow] = nil

					local closeWindow = handler.close --[[@as fun(self: winit.EventManager, window: winit.Window)]]
					closeWindow(handler, eventWindow)
				end
			end
		end

		if event.name == "aboutToWait" then
			-- What a screen has to do on its own -- a caret that blinks, a key held down in a field
			-- repeating -- is asked about here, and this is where the loop can be given an end to its
			-- wait: the loop has no timer in it, so a screen with something to do is one that says
			-- when it wants waking.
			local owes = false

			for _, window in pairs(eventLoop.windows) do
				---@cast window winit.Window
				local isHidden = window.visible == false
				local wasHidden = hiddenWindows[window]

				if wasHidden == nil then
					hiddenWindows[window] = isHidden
				elseif wasHidden ~= isHidden then
					hiddenWindows[window] = isHidden

					-- Back on screen with the frame it was left with: a frame of what is there now
					-- is asked for once, as a screen presented rather than a window the manager
					-- asked for -- nothing else may happen to it to ask for one. What the app asked
					-- to be called back for is due at once too: it was kept to the hidden tick, and
					-- the loop is about to wait for a second of it. See `UI:resume`.
					if not isHidden then
						if self.uiPlugin then
							self.uiPlugin:resume(window --[[@as wonderland.RenderWindow]])
						end
						self:present(window)
					end
				end

				if self.uiPlugin then
					-- A repeated key is a key: what it edited is the app's, so the message that comes
					-- of it goes to the app the way an event's does, and the frame that shows what it
					-- did is asked for with it. Nothing else a screen does on its own has anything to
					-- say to the app -- a caret blinking is the screen's own business.
					local repeated = self.uiPlugin:tick(window, handler)

					if repeated then
						if self.handle then
							self.handle(self, repeated, window)
						end
					end
				end

				-- A window that is not on screen owes no frame: `shouldRedraw` is not cleared by a
				-- frame that is never drawn, and the frame it is shown with is the one its being
				-- mapped or restored asks for. Counting it here would have the loop take what is
				-- queued for a window nothing will be drawn in, which is a loop that spins for as
				-- long as the window is in the tray. A window no backend tracks the visibility of
				-- is one that is shown.
				if window.shouldRedraw and window.visible ~= false then
					owes = true
				end
			end

			-- Whether the loop waits for the next event or takes what is already queued. Waiting is
			-- what an idle window does, and it is what keeps a screen that nothing has happened to
			-- from spinning. Taking what is queued is what a burst is for, and a pointer being
			-- dragged across a window is one: its events are taken in one go, so the frame that
			-- comes out of them is the pointer where it is now rather than a frame per event, each
			-- one drawn -- and each one waiting for the display -- from a state already behind the
			-- one the event after it left. That is what makes a drag lag behind the pointer, and
			-- what a wheel turned hard was made to stop doing. A frame that is owed is the same
			-- thing by another route, and it is what a screen that asked for one while the loop was
			-- about to wait is waiting for.
			local setMode = handler.setMode --[[@as fun(self: winit.EventManager, mode: winit.EventLoopMode)]]
			setMode(handler, (flowed or owes) and "poll" or "wait")
			flowed = false
		end
	end)
end

return app
