local ffi = require("ffi")
local hood = require("hood")
-- Only a screenshot writes an image; a normal frame never loads the decoder.
local function image() return require("image") end

local VertexLayout = require("hood").VertexLayout
local TextureManager = require("wonderland.util.texture_manager")
local Assets = require("wonderland.util.assets")
local QuadBatch = require("wonderland.util.quad_batch")
local FontManager = require("wonderland.util.font_manager")
local backend = require("wonderland.backend")

local shaderType = backend.shaderType
local shaderExt = backend.shaderExt

-- The depth attachment, in the order a format is tried. depth24plus carries a depth a frame can be
-- ordered by at 24 bits, which is more than the millionth of the range a style's z comes to, and is
-- what OpenGL has always drawn; Vulkan's X8_D24 is a packed format a driver is allowed not to have,
-- which is why 32-bit float is beside it. The first one a device draws a pipeline with is the one
-- every depth attachment of this plugin is made in.
local DEPTH_FORMATS = backend.isVulkan and { "depth24plus", "depth32float" } or { "depth24plus" }

-- The formats a swapchain of this library's is made in, in the order tried, and the same on every
-- platform so the look does not depend on what a driver happens to list first. What this library's
-- shaders write is sRGB-encoded colour: a theme's colour is the bytes of its hex string, a picture
-- is uploaded as rgba8unorm, and the fragment shader converts between encoded and linear nowhere.
-- The swapchain must therefore store those bytes as they are -- an unorm format -- rather than an
-- `-srgb` one, which would make the hardware encode every value a second time: that is the
-- washed-out look. B8G8R8A8 is what desktop drivers present natively, R8G8B8A8 what Android's
-- surface offers.
---@type hood.TextureFormat[]
local SURFACE_FORMATS = { "bgra8unorm", "rgba8unorm" }

---@class wonderland.plugin.Render.Context
---@field window wonderland.RenderWindow
---@field swapchain hood.Swapchain?
---@field surfaceLost boolean? # The window's surface was taken away on an unmap: no frame until the map that brings a new one
---@field capture wonderland.plugin.Render.Capture?
---@field clear wonderland.Color
---@field quadPipeline hood.Pipeline
---@field frames wonderland.plugin.Render.Frame[] # The gpu's copies of the frame, one a frame the swapchain can have in flight
---@field drawn wonderland.plugin.Render.Frame? # The copy the last frame was drawn from
---@field instances ffi.cdata* # uint8_t*, the instances of the frame's quads as the ui handed them over
---@field instanceBytes number # How many bytes of them the frame is
---@field corners ffi.cdata* # wl_corner*, the four corners every quad of it is drawn as
---@field version number # Counts the frames handed over, so a copy behind it is written again
---@field quadIndex hood.Buffer
---@field target hood.Texture? # What this frame draws into, taken before the screen is built for it
---@field targetView hood.TextureView?
---@field targetWidth number # And how big it is, which is what a screen of this frame is laid out at
---@field targetHeight number
---@field quadRuns ffi.cdata*? # uint32_t*, the texture and first quad of each run
---@field instanceCapacity number # Bytes `instances` holds before it grows
---@field cornerCapacity number # How many corners there are, which never changes
---@field runCapacity number # How many runs of quads fit before the run buffer grows
---@field runCount number # How many the frame the gpu has was drawn with
---@field quads number # And how many quads it was, which is where the last run ends
---@field depthBuffer hood.Texture
---@field depthBufferView hood.TextureView
---@field ui? wonderland.Element
---@field screen? wonderland.Layout.Screen
---@field root? number
---@field drawRetries number? # Frames asked for in a row with no texture to draw into
---@field pass hood.RenderPassDescriptor? # What a frame's pass is described by, kept and written into: see `recordFrame`
---@field copyDescriptor { source: hood.ImageCopyTexture, target: hood.ImageCopyBuffer, size: hood.Extent3D }? # And the shapes of a readback copy, for the same reason: see `recordCopy`

--- The gpu's copy of a frame, for one of the frames a swapchain has in flight.
---
--- A frame is drawn while the next is being built, and a mapped buffer is written by the cpu the
--- moment it is written to: one buffer for every frame is a frame whose instances change under it
--- while the gpu is still drawing it -- a glyph drawn from a picture's band, a picture from a sheet
--- of glyphs, a quad from where the next frame put it, which is a screen that flashes whenever it
--- changes. A copy per frame in flight is written only once the swapchain has waited for the frame
--- that last drew from it.
---@class wonderland.plugin.Render.Frame
---@field instance hood.Buffer?
---@field instanceCapacity number # Bytes the instance buffer holds
---@field corner hood.Buffer
---@field version number # Which handed-over frame the buffers hold

--- An offscreen target a frame can be read back from.
---
--- It has a depth buffer of its own rather than the one the frame draws with: a screenshot is a
--- frame recorded while the frame it is a screenshot of is still in flight, and that pass clears
--- the depth it tests against -- which would be the depth of a frame the display has not been given
--- yet. Two targets, two depth buffers, one command buffer each.
---@class wonderland.plugin.Render.Capture
---@field texture hood.Texture
---@field view hood.TextureView
---@field depth hood.Texture?
---@field depthView hood.TextureView?
---@field buffer hood.Buffer?
---@field width number
---@field height number

---@class wonderland.plugin.Render.SharedResources
---@field textureManager TextureManager
---@field fontManager FontManager
---@field assets wonderland.Assets

---@class wonderland.plugin.Render<Message>: wonderland.Plugin, { onWindowCreate: Message }
---@field windowPlugin wonderland.plugin.Window<any>
---@field mainCtx wonderland.plugin.Render.Context?
---@field contexts table<wonderland.RenderWindow, wonderland.plugin.Render.Context>
---@field targets { surface: wonderland.Surface, draw: fun(encoder: hood.CommandEncoder, view: hood.TextureView, width: number, height: number), width: number, height: number }[] # The surfaces the app fills, in the order they were made
---@field sharedResources wonderland.plugin.Render.SharedResources?
---@field device hood.Device? # Made when a window is first registered: see `RenderPlugin:getDevice`
---@field depthFormat string? # The depth format this device draws with, worked out with the first pipeline
---@field presentMode string # How frames reach the display
---@field draw fun(self: wonderland.plugin.Render, context: wonderland.plugin.Render.Context)
---@field getContext fun(self: wonderland.plugin.Render, window: wonderland.RenderWindow): wonderland.plugin.Render.Context
---@field getDevice fun(self: wonderland.plugin.Render): hood.Device
---@field size fun(self: wonderland.plugin.Render, window: wonderland.RenderWindow): number, number
---@field getPixels fun(self: wonderland.plugin.Render, context: wonderland.plugin.Render.Context): string?, string?
---@field target fun(self: wonderland.plugin.Render, width: number, height: number, opts: { format: string?, draw: fun(encoder: hood.CommandEncoder, view: hood.TextureView, width: number, height: number)? }?): wonderland.Surface
local RenderPlugin = {}

-- How many frames in a row may be asked for while there is still nothing to draw into.
local DRAW_RETRIES = 3
RenderPlugin.__index = RenderPlugin

--- A window whose surface the platform takes away -- an Android app leaving the screen -- gives up
--- its swapchain with it, before the surface is destroyed under the swapchain; the map that shows
--- the window again brings a new surface (see `wonderland.plugin.Window`), and its swapchain is
--- made here, before the frame that map asks for is drawn.
---
--- A resize that leaves the swapchain at another size makes it again here. Most platforms say so
--- by refusing the next image, which `retarget` answers; Android does not -- a phone turned on
--- its side keeps handing out images of the old shape, which the compositor squeezes into the
--- new one.
---@param event winit.Event
function RenderPlugin:event(event)
	if event.name ~= "unmap" and event.name ~= "map" and event.name ~= "resize" then
		return nil
	end

	local ctx = self.contexts[event.window]
	if ctx == nil then
		return nil
	end

	if event.name == "unmap" and event.surfaceLost then
		local windowCtx = assert(self.windowPlugin:getContext(event.window))
		self:getDevice().queue:waitIdle()
		ctx.target, ctx.targetView = nil, nil
		if ctx.swapchain then
			ctx.swapchain:destroy()
			ctx.swapchain = nil
		end
		if windowCtx.surface then
			windowCtx.surface:destroy()
			windowCtx.surface = nil
		end
		ctx.surfaceLost = true
	elseif event.name == "resize" then
		local swapchain = ctx.swapchain
		if swapchain ~= nil and not ctx.surfaceLost
			and (swapchain.width ~= event.window.width or swapchain.height ~= event.window.height) then
			self:resize(ctx)
		end
	elseif event.name == "map" and ctx.surfaceLost then
		if self:resize(ctx) then
			ctx.surfaceLost = nil
		end
	end

	return nil
end

---@class wonderland.plugin.Render.Options
---@field presentMode string? # "fifo" waits for the display, "immediate" does not

---@param windowPlugin wonderland.plugin.Window
---@param opts wonderland.plugin.Render.Options?
---@return wonderland.plugin.Render
function RenderPlugin.new(windowPlugin, opts)
	return setmetatable({
		contexts = {},
		targets = {},
		windowPlugin = windowPlugin,

		-- Frames are waited for by the display unless an app says otherwise: a redraw that
		-- is not waited for is a render loop, and a render loop takes the machine with it.
		presentMode = (opts and opts.presentMode) or "fifo",
	}, RenderPlugin)
end

--- A frame writes the instances of its quads into this, so it starts at a screenful and grows when
--- a bigger one comes along, rather than reserving the worst case for every app.
---@param ctx wonderland.plugin.Render.Context
---@param instanceBytes number
function RenderPlugin:reserve(ctx, instanceBytes)
	if instanceBytes <= ctx.instanceCapacity then
		return
	end

	local instanceCapacity = math.max(ctx.instanceCapacity, 1)
	while instanceCapacity < instanceBytes do
		instanceCapacity = instanceCapacity * 2
	end

	ctx.instances = ffi.new("uint8_t[?]", instanceCapacity)
	ctx.instanceCapacity = instanceCapacity
end

--- The frame the ui just built, handed over as the memory it was written into: one instance a quad,
--- the four corners every quad is drawn as, and the runs of quads that share a picture, which are
--- the draw calls it comes to.
---
--- All of it is copied rather than referred to, because the batch the ui writes into is one batch
--- and a screen with two windows in it is two frames: what a context is drawn from is what it was
--- handed, not what the window after it put there. It reaches the gpu when it is drawn: see
--- `RenderPlugin:upload`.
---@param window wonderland.RenderWindow
---@param batch wonderland.QuadBatch
function RenderPlugin:setRenderData(window, batch)
	local ctx = self:getContext(window)

	local instanceSize = batch:instanceBytes()

	self:reserve(ctx, instanceSize)
	self:reserveRuns(ctx, batch.runCount)

	ffi.copy(ctx.instances, batch.instances, instanceSize)
	ffi.copy(ctx.corners, batch.corners, ffi.sizeof("wl_corner") * QuadBatch.CORNERS)
	ctx.instanceBytes = instanceSize
	ctx.version = ctx.version + 1

	local quadRuns = ctx.quadRuns --[[@as ffi.cdata*]]
	ffi.copy(quadRuns, batch.runs, batch.runCount * QuadBatch.RUN_NUMBERS * ffi.sizeof("uint32_t"))

	ctx.runCount = batch.runCount
	ctx.quads = batch.quads
end

--- The gpu's copy of the frame for the frame being drawn, written if it is behind.
---
--- A swapchain's frame is one of the frames it has in flight, and taking its texture waited for
--- the last frame drawn in the same place: that frame's copy is free, and no other one is. A screen
--- with no swapchain waits for the queue instead, since nothing waited for the frame before it.
---@param ctx wonderland.plugin.Render.Context
---@return wonderland.plugin.Render.Frame
function RenderPlugin:upload(ctx)
	local swapchain = ctx.swapchain
	---@diagnostic disable-next-line: undefined-field
	local slot = swapchain and swapchain.currentFrame or 1
	local device = self:getDevice()
	local frame = ctx.frames[slot]

	if frame == nil then
		-- Mapped, because a screen is written again every time it changes: without it each
		-- write is a staged upload with a submit and a queue wait behind it, which measured
		-- four tenths of a millisecond per repaint however small the screen was.
		frame = {
			instanceCapacity = 0,
			version = -1,
			corner = device:createBuffer({
				size = ffi.sizeof("wl_corner") * QuadBatch.CORNERS,
				usages = { "VERTEX", "COPY_DST" },
				mapped = true
			}),
		}
		ctx.frames[slot] = frame
	end

	if frame.version ~= ctx.version then
		if not swapchain then
			device.queue:waitIdle()
		end

		if frame.instanceCapacity < ctx.instanceCapacity then
			if frame.instance then
				frame.instance:destroy()
			end

			frame.instance = device:createBuffer({
				size = ctx.instanceCapacity,
				usages = { "VERTEX", "COPY_DST" },
				mapped = true
			})
			frame.instanceCapacity = ctx.instanceCapacity
		end

		device.queue:writeBuffer(assert(frame.instance), ctx.instanceBytes, ctx.instances,
			nil, ctx.instanceCapacity)
		device.queue:writeBuffer(frame.corner, ffi.sizeof("wl_corner") * QuadBatch.CORNERS,
			ctx.corners, nil, ffi.sizeof("wl_corner") * QuadBatch.CORNERS)
		frame.version = ctx.version
	end

	ctx.drawn = frame

	return frame
end

--- How many runs of quads fit before the buffer they are handed over in grows. A run is two
--- numbers, and a frame is drawn with far fewer of them than it has quads.
---@param ctx wonderland.plugin.Render.Context
---@param runs number
function RenderPlugin:reserveRuns(ctx, runs)
	if runs <= ctx.runCapacity then
		return
	end

	local capacity = math.max(ctx.runCapacity, 1)
	while capacity < runs do
		capacity = capacity * 2
	end

	ctx.quadRuns = ffi.new("uint32_t[?]", capacity * QuadBatch.RUN_NUMBERS)
	ctx.runCapacity = capacity
end

-- A quad is four vertices and six indices, and this many of them fit before either
-- buffer has to grow.
local INITIAL_QUADS = 4096

---@param window winit.Window
function RenderPlugin:register(window)
	local windowCtx = self.windowPlugin:getContext(window)
	assert(windowCtx, "Window context not found for render plugin")

	local swapchain = windowCtx.surface:configure(self:getDevice(), {
		presentMode = self.presentMode,
		preferredFormats = SURFACE_FORMATS,
	}) --[[@as hood.Swapchain?]]

	return (self.createContext --[[@as fun(self: wonderland.plugin.Render, window: wonderland.RenderWindow, swapchain: hood.Swapchain?): wonderland.plugin.Render.Context]])(self, window, swapchain)
end

--- A picture of somebody else's, shown by a screen: a texture another renderer drew -- one built
--- on hood, the way this is -- or a shader of an app's own.
---
---   local slot = render:texture(myTexture)
---   div():style(sty():fill():image(slot))
---
--- What is wrapped is shown where a screen draws a picture, which means it is drawn over by what
--- is over it, cut by the pane it is in and rounded by the style it is given -- a picture is a
--- picture. What a pass of the app's own draws into is what it keeps: what this does with it is
--- make a view of it as the array the shader samples.
---@param texture hood.Texture
---@param opts { owned: boolean? }? # Whether giving it back is giving the texture back, which a texture of an app's own is not
---@return wonderland.Surface
function RenderPlugin:texture(texture, opts)
	return assert(self.sharedResources).textureManager:wrap(texture, opts)
end

--- A texture to draw into and show, made here: what an app that renders with a shader of its own,
--- or with a renderer built on hood, needs of this library.
---
---   local meter = render:target(512, 256, { draw = function(encoder, view, width, height)
---       encoder:beginRendering({ colorAttachments = { { texture = view, op = { type = "clear" } } } })
---       -- ... your own pipeline, your own geometry
---       encoder:endRendering()
---   end })
---
---   div():style(sty():fill():image(meter))
---
--- What `draw` is given is the frame's own command encoder, before the pass the screen is drawn in,
--- so a pass of the app's is the first pass of the frame: what it drew is drawn in the frame that
--- drew it, with nothing waited for and nothing submitted twice. It is called for every frame the
--- screen is drawn, including the frames of a caret blinking; an app whose own drawing changes less
--- often than that is one that says so itself, and records nothing on a frame it has not changed.
---
--- A surface with no `draw` is one the app fills itself: what it draws into is `surface.view`, with
--- `surface.texture` as the colour attachment, and it hands the result to a queue of its own. What
--- that costs is making sure the frame that samples it comes after the pass that filled it.
---
--- The format is `rgba8unorm` unless another is named, which is the format a picture is sampled in.
--- A shader of an app's own compiles its pipeline against whichever it asked for: see `surface.format`.
---@param width number
---@param height number
---@param opts { format: string?, draw: fun(encoder: hood.CommandEncoder, view: hood.TextureView, width: number, height: number)? }?
---@return wonderland.Surface
function RenderPlugin:target(width, height, opts)
	local surface = assert(self.sharedResources).textureManager:renderTarget(width, height, opts)
	local draw = opts ~= nil and opts.draw or nil

	if draw ~= nil then
		self.targets[#self.targets + 1] = { surface = surface, draw = draw, width = width, height = height }
	end

	return surface
end

--- What a surface was shown by, given back: a texture of this library's is freed, and one of the
--- app's own is not. What is drawn with a surface that has been given back is nothing at all, so a
--- screen that was drawing it is a screen to build again without it.
---@param surface wonderland.Surface
function RenderPlugin:release(surface)
	assert(self.sharedResources).textureManager:release(surface)

	for at = #self.targets, 1, -1 do
		if self.targets[at].surface == surface then
			table.remove(self.targets, at)
		end
	end
end

--- The device every frame is drawn with, made when a window first needs one.
---
--- An app with its plugins installed and no window yet -- which is every app between `App:setup`
--- and its first window -- is not holding a gpu device for a screen it cannot draw, and neither is
--- a test that only wants to know which plugins an app is made of. What a device costs is not the
--- memory alone: a machine hands out a few of them and no more, so an app that took one for each
--- of its own setups is an app that fails to take the one it draws with.
---@return hood.Device
function RenderPlugin:getDevice()
	if self.device == nil then
		local adapter = self.windowPlugin.instance:requestAdapter({ powerPreference = "high-performance" })

		self.device = adapter:requestDevice()
	end

	return assert(self.device, "A window was registered with no device to draw it with")
end

--- A headless context draws into an offscreen target the size of its window instead
--- of a swapchain, so a screen can be rendered, read back and checked without one.
---@param window wonderland.RenderWindow
---@return wonderland.plugin.Render.Context
function RenderPlugin:registerHeadless(window)
	return (self.createContext --[[@as fun(self: wonderland.plugin.Render, window: wonderland.RenderWindow, swapchain: hood.Swapchain?): wonderland.plugin.Render.Context]])(self, window, nil)
end

---@param window wonderland.RenderWindow
---@param swapchain hood.Swapchain?
---@return wonderland.plugin.Render.Context
function RenderPlugin:createContext(window, swapchain)

	-- What a quad is, taken from the batch that writes them: the ui writes these itself, so they are
	-- described in one place -- what each field is, how wide it is and where in the instance it sits
	-- -- and this is built from that. A field narrowed into a byte or a half is normalized, which is
	-- how a colour of 255 reaches the shader as the 1.0 it was. The stride is the struct itself,
	-- since the fields are where it puts them and it is padded to a whole number of four byte steps:
	-- a stride that is not is one the gpu refuses.
	local cornerDescriptor = VertexLayout.new({ stride = ffi.sizeof("wl_corner"), stepMode = "vertex" })
	local instanceDescriptor = VertexLayout.new({ stride = QuadBatch.INSTANCE_SIZE, stepMode = "instance" })

	for _, attribute in ipairs(QuadBatch.CORNER_ATTRIBUTES) do
		cornerDescriptor:withAttribute(attribute)
	end

	for _, attribute in ipairs(QuadBatch.INSTANCE_ATTRIBUTES) do
		instanceDescriptor:withAttribute(attribute)
	end

	assert(QuadBatch.INSTANCE_SIZE % 4 == 0, "An instance is not a whole number of four byte steps")
	assert(ffi.sizeof("wl_corner") % 4 == 0, "A corner is not a whole number of four byte steps")

	-- Room for a full screen of text to start with: 368 KB of instances, where the vertices and
	-- indices of the same screen used to be a megabyte of them.
	local instanceCapacity = QuadBatch.INSTANCE_SIZE * INITIAL_QUADS

	-- The indices every quad is drawn with: written once, since they are nothing a quad says, and
	-- read by every frame alike.
	local quadIndex = self:getDevice():createBuffer({
		size = ffi.sizeof("uint16_t") * 6,
		usages = { "INDEX", "COPY_DST" },
		mapped = true
	})

	self:getDevice().queue:writeBuffer(quadIndex, ffi.sizeof("uint16_t") * 6, QuadBatch.QUAD_INDICES)

	-- What every context of this plugin shares: one device's textures, the fonts uploaded into
	-- them, and the pictures an app draws. Made before the pipeline, because the layout a texture
	-- bind group is made with is the layout the pipeline is drawn with.
	if not self.sharedResources then
		local textureManager = TextureManager.new(self:getDevice())

		self.sharedResources = {
			textureManager = textureManager,
			fontManager = FontManager.new(textureManager),
			assets = Assets.new(textureManager)
		}
	end

	local quadLayout = assert(self.sharedResources).textureManager.layout

	-- hood does not expose the swapchain format to the language server, and a headless
	-- context has no swapchain: it draws into an rgba8unorm texture.
	local targetFormat = "rgba8unorm"
	if swapchain then
		targetFormat = (swapchain --[[@as { format: string }]]).format
	end

	local descriptor = ({
		layout = quadLayout,
		vertex = {
			module = { type = shaderType, source = require("wonderland.shaders.main.vert." .. shaderExt) },
			buffers = { cornerDescriptor, instanceDescriptor }
		},
		fragment = {
			module = { type = shaderType, source = require("wonderland.shaders.main.frag." .. shaderExt) },
			targets = {
				{
					blend = "alpha-blending",
					writeMask = hood.ColorWrites.All,
					format = targetFormat
				}
			}
		},
		depthStencil = {
			depthWriteEnabled = true,
			depthCompare = "less-equal",
		}
	}) --[[@as hood.PipelineDescriptor]]

	-- Which depth format this device draws with, worked out once by making the pipeline with the
	-- first one it accepts: a driver that cannot draw a format refuses the pipeline that names
	-- it. A plugin that has drawn a frame already knows, so every context after the first makes
	-- its pipeline with the format the device answered with.
	local depthFormat = self.depthFormat
	local quadPipeline
	local firstError

	local device = self:getDevice()

	if depthFormat ~= nil then
		descriptor.depthStencil.format = depthFormat
		quadPipeline = device:createPipeline(descriptor)
	else
		for _, candidate in ipairs(DEPTH_FORMATS) do
			descriptor.depthStencil.format = candidate

			local ok, made = pcall(device.createPipeline, device, descriptor)

			if ok then
				depthFormat, quadPipeline = candidate, made
				self.depthFormat = candidate
				break
			end

			firstError = firstError or made
		end

		assert(quadPipeline, firstError or "No depth format this device draws with")
	end

	-- The depth attachment is the size of what is drawn into, which is the swapchain and not always
	-- the size the window says it is: an attachment of another size is a pass that cannot be made.
	local depthWidth, depthHeight = window.width, window.height

	if swapchain then
		---@diagnostic disable-next-line: undefined-field
		depthWidth, depthHeight = swapchain.width, swapchain.height
	end

	local depthBuffer = self:getDevice():createTexture({
		extents = { dim = "2d", width = depthWidth, height = depthHeight, count = 1 },
		format = assert(depthFormat),
		usages = { "RENDER_ATTACHMENT" }
	}) --[[@as hood.PipelineDescriptor]]

	local ctx = {
		window = window,
		swapchain = swapchain,
		frames = {},
		instances = ffi.new("uint8_t[?]", instanceCapacity),
		instanceBytes = 0,
		instanceCapacity = instanceCapacity,
		corners = ffi.new("wl_corner[?]", QuadBatch.CORNERS),
		version = 0,
		cornerCapacity = QuadBatch.CORNERS,
		clear = { r = 0.0, g = 0.0, b = 0.0, a = 1.0 },
		quadPipeline = quadPipeline,
		quadIndex = quadIndex,
		runCapacity = 0,
		runCount = 0,
		quads = 0,
		depthBuffer = depthBuffer,
		depthBufferView = depthBuffer:createView({}),
		targetWidth = window.width,
		targetHeight = window.height,
	} --[[@as wonderland.plugin.Render.Context]]

	self.contexts[window] = ctx
	self.mainCtx = self.mainCtx or ctx
	return ctx
end

--- SAFETY: Returns non-nil as we will assume user registers all windows properly :)
---@param window wonderland.RenderWindow
---@return wonderland.plugin.Render.Context
function RenderPlugin:getContext(window)
	return self.contexts[window]
end

local bytePointer = ffi.typeof("const uint8_t*")

--- An offscreen target the size of the context's window, kept around because a
--- screenshot may be asked for more than once, and made when one is asked for: a window that is
--- never read back never holds a picture of itself.
---@param ctx wonderland.plugin.Render.Context
---@return wonderland.plugin.Render.Capture
function RenderPlugin:ensureCapture(ctx)
	local width, height = ctx.window.width, ctx.window.height
	local capture = ctx.capture

	if capture and capture.width == width and capture.height == height then
		return capture
	end

	if capture then
		capture.view:destroy()
		capture.texture:destroy()

		if capture.depthView ~= nil then
			capture.depthView:destroy()
			capture.depthView = nil
		end

		if capture.depth ~= nil then
			capture.depth:destroy()
			capture.depth = nil
		end

		if capture.buffer ~= nil then
			capture.buffer:destroy()
			capture.buffer = nil
		end
	end

	local texture = self:getDevice():createTexture({
		extents = { dim = "2d", width = width, height = height, count = 1 },
		format = "rgba8unorm",
		usages = { "RENDER_ATTACHMENT", "COPY_SRC" }
	})

	---@type wonderland.plugin.Render.Capture
	capture = {
		texture = texture,
		view = texture:createView({}),
		width = width,
		height = height
	}

	ctx.capture = capture
	-- The shapes of the copy are made again: they name the buffer, which this capture may not
	-- have yet.
	ctx.copyDescriptor = nil

	return capture
end

--- The depth a screenshot's own pass tests against, made with the format the device draws with.
--- A headless screen does not need it: its frames are drawn into the capture with the depth
--- attachment of the context, and the capture's depth would only be a second buffer nobody reads.
---@param capture wonderland.plugin.Render.Capture
---@return hood.TextureView
function RenderPlugin:ensureCaptureDepth(capture)
	if capture.depth == nil then
		local depth = self:getDevice():createTexture({
			extents = { dim = "2d", width = capture.width, height = capture.height, count = 1 },
			format = assert(self.depthFormat),
			usages = { "RENDER_ATTACHMENT" }
		})

		capture.depth = depth
		capture.depthView = depth:createView({})
	end

	return assert(capture.depthView)
end

--- Where a readback goes, made when a screenshot is asked for: the pixels of a frame that is
--- never read back are never copied off the gpu either.
---@param capture wonderland.plugin.Render.Capture
---@return hood.Buffer
function RenderPlugin:ensureReadback(capture)
	if capture.buffer == nil then
		capture.buffer = self:getDevice():createBuffer({
			size = capture.width * capture.height * 4,
			usages = { "MAP_READ" }
		})
	end

	return capture.buffer
end

--- What the app draws itself into the frame's command buffer, before the screen: a pass of the
--- app's is a pass of this frame, so nothing about what the frame samples has to be waited for --
--- the queue draws the passes of one buffer in the order they were recorded.
---
--- A function of its own rather than a loop in `recordFrame`: the frame's recording is a long run
--- of hood calls, and a loop inside it is a trace the recorder starts at the loop and then follows
--- into every call it makes, which is the "trace too long" that leaves the frame in the
--- interpreter. A loop of its own is a trace of its own.
---@param self wonderland.plugin.Render
---@param encoder hood.CommandEncoder
local function drawTargets(self, encoder)
	local targets = self.targets

	for index = 1, #targets do
		local target_ = targets[index]

		target_.draw(encoder, target_.surface.view, target_.width, target_.height)
	end
end

--- The runs of the frame's batch, drawn in the order the walk wrote them: every quad of a run
--- samples the picture the run names, so the bind group changes between runs and not between
--- quads -- and the picture's own bands are read by the shader from the id each instance carries.
--- A line of text is one run and one draw call, and a screen of pictures is as many as it has of
--- them.
---
--- What is drawn is the four corners every quad is, once for each of the run's instances, so the
--- instance buffer is bound at the run rather than the frame: the offset is what the corners of
--- this run's quads are written from. The backend with no `firstInstance` is why it is an offset
--- rather than a first instance, and an offset is what both of them take.
---
--- A function of its own for the reason `drawTargets` is one: the loop is the trace, and the hood
--- calls around it stay out of it.
---@param self wonderland.plugin.Render
---@param ctx wonderland.plugin.Render.Context
---@param encoder hood.CommandEncoder
---@param frame wonderland.plugin.Render.Frame
local function drawRuns(self, ctx, encoder, frame)
	local manager = assert(self.sharedResources).textureManager
	local runs = assert(ctx.quadRuns)
	local count = ctx.runCount

	for run = 0, count - 1 do
		local at = run * QuadBatch.RUN_NUMBERS
		local texture = runs[at + QuadBatch.RUN_TEXTURE]
		local first = runs[at + QuadBatch.RUN_FIRST]
		-- Where this run ends: the quad the next one starts at, or the end of the frame.
		local after = run + 1 < count
				and runs[at + QuadBatch.RUN_NUMBERS + QuadBatch.RUN_FIRST]
			or ctx.quads

		encoder:setBindGroup(0, manager:bindGroup(texture))
		encoder:setVertexBuffer(1, assert(frame.instance), first * QuadBatch.INSTANCE_SIZE)
		encoder:drawIndexed(6, after - first, 0, 0, 0)
	end
end

--- Records one frame of whatever the context was last told to draw.
---@param ctx wonderland.plugin.Render.Context
---@param encoder hood.CommandEncoder
---@param target hood.TextureView
---@param width number
---@param height number
---@param depthView hood.TextureView? # What it tests against, which is the frame's unless a screenshot brings its own
function RenderPlugin:recordFrame(ctx, encoder, target, width, height, depthView)
	-- What an animation has read since the last frame goes into this one, before the pass it is
	-- drawn in: a copy is not something a render pass can have recorded inside it, and going
	-- through the queue instead would be this frame waiting for the gpu to be idle.
	local shared = self.sharedResources

	if shared then
		-- What a font packed since the last frame -- a glyph of a character no screen had drawn
		-- before -- goes into the frame being recorded: a line measured in a face's atlas this
		-- frame is drawn from a picture that has the glyph in it this frame.
		shared.fontManager:flush()
		shared.textureManager:flush(encoder)
	end

	-- What the app draws itself, before the screen: see `drawTargets`.
	drawTargets(self, encoder)

	-- What the pass is described by is kept and written into rather than made a table a frame: the
	-- description is the same every frame but for the two views it draws into, and a frame that makes
	-- it is a handful of tables the collector has to take back sixty times a second.
	local pass = ctx.pass

	if pass == nil then
		pass = {
			colorAttachments = {
				{
					op = { type = "clear", color = ctx.clear },
					texture = target
				}
			},
			depthStencilAttachment = {
				op = { type = "clear", depth = 1 },
				texture = depthView or ctx.depthBufferView
			}
		} --[[@as hood.RenderPassDescriptor]]
		ctx.pass = pass
	else
		local colour = pass.colorAttachments[1]
		local depth = pass.depthStencilAttachment

		if colour ~= nil then
			colour.texture = target
		end

		if depth ~= nil then
			depth.texture = depthView or ctx.depthBufferView
		end
	end

	encoder:beginRendering(assert(pass))
	encoder:setPipeline(ctx.quadPipeline)
	encoder:setViewport(0, 0, width, height)
	-- The copy of the frame this one was uploaded into: see `RenderPlugin:upload`.
	local frame = assert(ctx.drawn, "a frame is recorded after it is uploaded")
	encoder:setVertexBuffer(0, frame.corner)
	encoder:setIndexBuffer(ctx.quadIndex, "u16")

	-- A run at a time, in the order the walk wrote them: see `drawRuns`.
	if ctx.runCount > 0 then
		drawRuns(self, ctx, encoder, frame)
	end

	encoder:endRendering()
end

--- The size a frame of this window is drawn into, which is what its screen is laid out at.
---
--- It is the target the frame is drawn into -- taken by `retarget`, before the screen is built --
--- rather than the size the window says it is: an X11 window and the surface it is drawn into are
--- told about a resize at different moments, and a screen laid out against the window while it is
--- drawn into a surface of another size is a screen the compositor stretches to fit.
---
--- A screen with no window behind it is the size it says, since there is nothing else for it to be.
---@param window wonderland.RenderWindow
---@return number width
---@return number height
function RenderPlugin:size(window)
	local ctx = self.contexts[window]

	if ctx and ctx.target then
		return ctx.targetWidth, ctx.targetHeight
	end

	if ctx and ctx.swapchain then
		return ctx.swapchain.width, ctx.swapchain.height
	end

	return window.width, window.height
end

--- Takes the target this frame draws into, so that a screen can be laid out at the size of what it
--- is drawn into rather than at the size of what the last frame was drawn into.
---
--- A swapchain whose surface changed under it is reconfigured here, before any of the screen is
--- built: a frame built for the old size and drawn into the new one is a frame the compositor
--- stretches, and during a resize that is every frame of the drag.
---
--- Answers with whether there is anything to draw into; a frame with nothing is one the caller
--- drops, and the redraw it asks for is what tries again.
---@param window wonderland.RenderWindow
---@return boolean
function RenderPlugin:retarget(window)
	local ctx = self:getContext(window)

	if not ctx then
		return false
	end

	if ctx.target then
		-- A target is the frame being built. One that names another swapchain than the context
		-- has is a target a resize has since replaced, and its view went with that swapchain:
		-- nothing can be drawn into it, so it is dropped and this frame takes an image of the
		-- swapchain there is now.
		---@diagnostic disable-next-line: undefined-field
		if ctx.target.swapchain == ctx.swapchain then
			return true
		end

		ctx.target, ctx.targetView = nil, nil
	end

	if ctx.surfaceLost then
		return false
	end

	if not ctx.swapchain then
		-- A screen with no window behind it draws into the capture it is read back from.
		return true
	end

	local texture = ctx.swapchain:getCurrentTexture()

	if not texture then
		-- A window that is minimized, or one being dragged, has no size for a swapchain to be
		-- made for, and the surface answers that with nothing rather than with an error: what
		-- it is left holding is the swapchain it already had, and this frame is dropped --
		-- nothing is asked of a swapchain that cannot hand an image over, and a window that
		-- has a size again is a window whose next frame makes one: see `resize`.
		if not self:resize(ctx) then
			self:drop(ctx)

			return false
		end

		texture = ctx.swapchain:getCurrentTexture()
	end

	if not texture then
		self:drop(ctx)

		return false
	end

	ctx.drawRetries = 0
	ctx.target = texture
	ctx.targetView = texture:createView()
	ctx.targetWidth, ctx.targetHeight = ctx.swapchain.width, ctx.swapchain.height

	return true
end

--- A frame with nothing to draw into: it is asked for again -- but only a few times in a row, so
--- that a window that is gone, or one being dragged, is not a loop that draws as fast as it can.
--- See `drawRetries`. What happens after those is nothing until something else asks for a frame,
--- which is what a window that has been restored does: a resize, an expose, or the app's own work.
---@param ctx wonderland.plugin.Render.Context
function RenderPlugin:drop(ctx)
	ctx.drawRetries = (ctx.drawRetries or 0) + 1

	if ctx.drawRetries <= DRAW_RETRIES then
		ctx.window.shouldRedraw = true
	end
end

--- Reconfigures a swapchain whose surface changed under it, which is what a resize
--- looks like from here.
---
--- A window with no size -- one that is minimized, or one being dragged -- has no swapchain to
--- make, and what comes back is nothing: the swapchain the context already has is left where it
--- is, since throwing it away would leave the window with a surface and nothing at all to draw
--- into it once it is restored, and this answers that it made none.
---@param ctx wonderland.plugin.Render.Context
---@return boolean resized # Whether there is a swapchain this frame can be drawn into
function RenderPlugin:resize(ctx)
	-- What a frame taken and not drawn yet holds is an image of the swapchain that is about to be
	-- replaced, and the view it draws through is that swapchain's own: it goes with the swapchain,
	-- so it is let go here rather than after a frame has drawn into a view that no longer exists.
	-- Nothing is waiting on the image: the swapchain is destroyed below, which waits the queue
	-- idle and retires everything acquired from it.
	ctx.target, ctx.targetView = nil, nil

	local windowCtx = assert(self.windowPlugin:getContext(ctx.window))
	local swapchain = windowCtx.surface:configure(self:getDevice(), {
		presentMode = self.presentMode,
		preferredFormats = SURFACE_FORMATS,
	}, ctx.swapchain)
	---@cast swapchain hood.Swapchain?

	if not swapchain then
		return false
	end

	ctx.swapchain = swapchain

	local oldBufferView, oldBuffer = ctx.depthBufferView, ctx.depthBuffer
	ctx.depthBuffer = self:getDevice():createTexture({
		extents = { dim = "2d", width = ctx.swapchain.width, height = ctx.swapchain.height, count = 1 },
		format = assert(self.depthFormat),
		usages = { "RENDER_ATTACHMENT" }
	})
	ctx.depthBufferView = ctx.depthBuffer:createView({})

	oldBufferView:destroy()
	oldBuffer:destroy()

	return true
end

--- The command buffer a frame is recorded into. A frame that goes into a swapchain is recorded
--- into the swapchain's own, one per image, which is the one that is free: an image is not handed
--- out again until the frame that used it is done, so the recording that goes with it is done
--- too. A frame recorded into a fresh command buffer instead is a pool of them -- the driver's to
--- size, hundreds of kilobytes of it -- for every frame, which is a window that grows by a pool a
--- frame for as long as it is drawn, and a process that runs out of memory for it.
---
--- A screen that is read back rather than shown has no swapchain to take one from, so it records
--- into a command buffer of its own: it is not a frame, and it happens when a screenshot or a
--- test asks for one rather than every frame.
---@param ctx wonderland.plugin.Render.Context
---@return hood.CommandEncoder
function RenderPlugin:frameEncoder(ctx)
	if ctx.swapchain then
		return ctx.swapchain:createCommandEncoder()
	end

	return self:getDevice():createCommandEncoder()
end

--- A frame is not drawn into a window that is not on screen: the compositor has taken its surface
--- away, and a present into it blocks -- which is a loop stopped, and whatever the loop was feeding
--- stopped with it. What the window shows again is drawn by the frame its being mapped asks for;
--- see `wonderland.plugin.UI:frame`, which does not build one for such a window in the first place.
---@param ctx wonderland.plugin.Render.Context
---@return boolean drawn # false when there was nothing to draw into
function RenderPlugin:draw(ctx)
	if ctx.window.visible == false then
		-- A frame that took a target and cannot be presented leaves its swapchain image acquired
		-- and never shown, so that slot would never be safe to acquire again. The swapchain is
		-- left behind instead: the frame that shows the window again makes another one.
		if ctx.target and ctx.swapchain then
			ctx.swapchain.stale = true
		end

		ctx.target, ctx.targetView = nil, nil

		return false
	end

	local view, width, height

	if not ctx.swapchain then
		-- A screen with no window behind it draws into the capture it is read back from, which is
		-- the only thing it has to draw into. The capture is made with the first frame rather than
		-- with the context, so a screen that is never drawn -- a test that only builds its view --
		-- holds no picture of itself.
		local capture = self:ensureCapture(ctx)
		view, width, height = capture.view, capture.width, capture.height
	else
		-- What the frame draws into, taken before the screen was built for it: see `retarget`, which
		-- is what a frame that has not been through it yet is given here.
		if not ctx.target then
			return false
		end

		view, width, height = assert(ctx.targetView), ctx.targetWidth, ctx.targetHeight
	end

	local encoder = self:frameEncoder(ctx)

	self:upload(ctx)
	self:recordFrame(ctx, encoder, view, width, height)

	-- What a headless frame drew stays in the capture: a readback is the copy a screenshot asks
	-- for, and a frame that nothing reads back copies nothing off the gpu.
	self:getDevice().queue:submit(encoder:finish())

	if ctx.swapchain then
		self:getDevice().queue:present(ctx.swapchain)
	end

	ctx.target, ctx.targetView = nil, nil

	return true
end

---@param ctx wonderland.plugin.Render.Context
---@param encoder hood.CommandEncoder
function RenderPlugin:recordCopy(ctx, encoder)
	local capture = assert(ctx.capture)
	local buffer = self:ensureReadback(capture)

	-- The shapes of the copy are kept with the capture rather than made for every screenshot, the
	-- same reason the pass's are.
	local copy = ctx.copyDescriptor

	if copy == nil then
		copy = {
			source = { texture = capture.texture },
			target = { buffer = buffer, bytesPerRow = capture.width * 4 },
			size = { width = capture.width, height = capture.height },
		}
		ctx.copyDescriptor = copy
	else
		copy.source.texture = capture.texture
		copy.target.buffer = buffer
		copy.target.bytesPerRow = capture.width * 4
		copy.size.width, copy.size.height = capture.width, capture.height
	end

	encoder:copyTextureToBuffer(copy.source, copy.target, copy.size)
end

--- What the context last drew, as RGBA with the top row first. It costs a render, so
--- it is for a screenshot or a test rather than a frame loop.
---@param ctx wonderland.plugin.Render.Context
---@return string? pixels
---@return string? err
function RenderPlugin:getPixels(ctx)
	if ctx.swapchain then
		local capture = self:ensureCapture(ctx)
		local depthView = self:ensureCaptureDepth(capture)
		-- A command buffer of its own rather than the frame's: what is drawn here is drawn into the
		-- capture and not into the swapchain, and a frame's buffer is one per swapchain image, which
		-- is not free again until the frame that used it is presented -- so a screenshot taken twice
		-- without a frame between them would be the same buffer recorded twice over.
		local encoder = self:getDevice():createCommandEncoder()

		-- What the screen was last handed, which no frame may have been drawn from yet. The frames
		-- in flight are waited for, so the copy the swapchain is at is free to be written.
		self:getDevice().queue:waitIdle()
		self:upload(ctx)
		self:recordFrame(ctx, encoder, capture.view, capture.width, capture.height, depthView)
		self:recordCopy(ctx, encoder)
		self:getDevice().queue:submit(encoder:finish())
	else
		-- What the last frame drew is in the capture, which a headless frame is drawn into: only
		-- the copy off the gpu is made here, with the buffer it reads into.
		local capture = ctx.capture

		if capture == nil then
			return nil, "Nothing has been drawn to read back"
		end

		local encoder = self:getDevice():createCommandEncoder()

		self:getDevice().queue:waitIdle()
		self:recordCopy(ctx, encoder)
		self:getDevice().queue:submit(encoder:finish())
	end

	local capture = assert(ctx.capture)

	-- The copy has to have finished before the buffer can be read.
	self:getDevice().queue:waitIdle()

	local buffer = assert(capture.buffer, "A screenshot reads back through a buffer")
	buffer:mapAsync()
	local raw = ffi.cast(bytePointer, buffer:getMappedRange())
	local pixels = ffi.string(raw, capture.width * capture.height * 4)
	buffer:unmap()

	return pixels
end

--- Writes what the context last drew to a file, in the format its extension names: png, jpg,
--- bmp, tga, qoi and the rest of what the image package writes. It costs a render and a read
--- back, so it is for a screenshot or a test rather than a frame.
---@param ctx wonderland.plugin.Render.Context
---@param path string
---@return boolean? ok
---@return string? err
function RenderPlugin:saveScreenshot(ctx, path)
	local pixels, err = self:getPixels(ctx)
	if not pixels then
		return nil, err
	end

	local capture = assert(ctx.capture)

	-- What was read back is a string, and the encoder takes the buffer a texture is written
	-- from, so it is copied into one rather than handed over: a string is not a pointer, and
	-- the encode happens inside the call below.
	local buffer = ffi.new("uint8_t[?]", #pixels)
	ffi.copy(buffer, pixels, #pixels)

	return image().new(capture.width, capture.height, 4, buffer):save(path)
end

--- Frees what a context holds, and what the contexts shared once the last one goes.
--- Something that makes a screen per test wants this: the shared resources alone hold every
--- picture the app has uploaded.
---
--- Waiting first, because a frame is submitted and not waited for -- the display paces it, and a
--- screen with no display behind it is paced by nothing -- so what the last frame copied into is
--- still being written when this is called. A capture freed under the driver's own submit thread is
--- a crash inside the driver rather than an error here, which is what a screen that drew and then
--- closed used to leave behind every few closes.
---@param window wonderland.RenderWindow
function RenderPlugin:destroy(window)
	local ctx = self.contexts[window]
	if not ctx then
		return
	end

	self:getDevice().queue:waitIdle()

	if ctx.capture then
		ctx.capture.view:destroy()
		ctx.capture.texture:destroy()

		if ctx.capture.depthView ~= nil then ctx.capture.depthView:destroy() end
		if ctx.capture.depth ~= nil then ctx.capture.depth:destroy() end
		if ctx.capture.buffer ~= nil then ctx.capture.buffer:destroy() end
	end

	ctx.depthBufferView:destroy()
	ctx.depthBuffer:destroy()
	for _, frame in pairs(ctx.frames) do
		if frame.instance then
			frame.instance:destroy()
		end
		frame.corner:destroy()
	end
	ctx.quadIndex:destroy()
	ctx.quadPipeline:destroy()

	self.contexts[window] = nil

	if self.mainCtx == ctx then
		self.mainCtx = nil
	end

	if next(self.contexts) ~= nil then
		return
	end

	local shared = self.sharedResources
	if shared then
		shared.textureManager:destroy()
		self.sharedResources = nil
	end
end

-- What a render plugin is asked for is nothing: a frame is the ui plugin's -- it is the one that
-- knows what the screen came out to and whether it is worth drawing -- and what the renderer
-- draws with is what the ui handed it. See `wonderland.plugin.UI:frame`.
return RenderPlugin
