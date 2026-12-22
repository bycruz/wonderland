-- Pictures, as the gpu holds them: one texture per picture, made when the picture is uploaded, of
-- exactly the size the picture is.
--
-- There is no atlas and no array for a whole screen to share, and nothing to size before an app
-- starts: a picture costs what it is and no more, a four thousand pixel photograph next to an
-- eight pixel icon being the two of them. What an atlas would buy -- one draw call for the whole
-- screen -- is bought by the batch instead: the quads that share a picture are a run, and a run is
-- a draw call. See `wonderland.QuadBatch` and `wonderland.plugin.Render:recordFrame`.
--
--   local logo = textures:upload(image)
--   textures:bindGroup(logo) -- what a draw call of its quads is given
--
-- A picture is uploaded in bands -- rows of it, stacked as layers of one array texture -- because
-- of how an upload reaches the gpu: hood stages one through host visible memory, and the memory a
-- driver hands out that way is a small window rather than the whole card. Uploading a picture
-- whole asks for a window the size of the picture, which is what fails once the window is busy
-- with other things; in bands, what one upload holds is bounded, and a picture of any size is a
-- handful of them.
--
-- A band is a layer, so where in its texture a picture is depends on how far down it a pixel is:
-- the shader works that out from what a picture records here -- the layer its bands start at, how
-- many of them a picture of its height spans, and the last of them. That is `slots`, one per
-- picture, read by the shader through the texture id a quad was drawn with.
local ffi = require("ffi")
local backend = require("wonderland.backend")

--- What a texture is uploaded from: a plain RGBA buffer and its shape. What the `image` package
--- decodes is this shape as well, which is what makes a picture a file came in uploadable as it is.
---@class wonderland.Image
---@field width number
---@field height number
---@field channels number
---@field pixels ffi.ptr<ffi.uint8_t>
---@field buffer string?

---@alias Texture number # Which picture a quad samples: a slot of this manager's

--- One texture, and the bind group every quad drawn from it is given.
---@class TextureManager.Texture
---@field texture hood.Texture
---@field view hood.TextureView
---@field bindGroup hood.BindGroup
---@field layers number
---@field channels number # One for a picture of coverage, four for one of colours
---@field owned boolean?

--- A picture, as the shader needs it: the texture it is in, the layer its first band is, how many
--- layers its rows span, and the last of them.
---@class TextureManager.Slot
---@field width number
---@field height number
---@field texture number # Which of the manager's textures it is in
---@field base number
---@field scale number
---@field last number
---@field channels number # One where the texture holds coverage in one channel
---@field missing boolean? # Whether this is the picture a slot given back is drawn with

-- The sampler's binding is one of its own on Vulkan, where a sampler and the texture it reads are
-- two objects, and the texture's own unit on OpenGL, where they are one.
local SAMPLER_BINDING = backend.isVulkan and 1 or 0

-- Where the shader reads a picture's bands from, and how much of it is one picture: a vec4 of
-- base layer, layers spanned, last layer, and whether the picture is coverage in one channel.
local SLOT_BINDING = 2
local SLOT_FLOATS = 4
local SLOT_BYTES = SLOT_FLOATS * ffi.sizeof("float")

-- The four numbers a slot is written from, kept between writes: a slot's metadata is one vec4, and
-- a `ffi.new` a write is a cdata the collector has to take back -- and the table initializer that
-- fills it is what the recorder gives up on ("bad argument type"). `writeBuffer` copies what it is
-- handed before it returns, so one buffer serves every write.
local slotEntry = ffi.new("float[4]")

-- The descriptor a picture is written with, likewise kept: a band is copied into staging before
-- `writeTexture` returns, and a table a band is one the collector would have to take back.
local layerWrite = { layer = 0, y = 0, width = 0, height = 0, offset = 0, bytesPerRow = 0, rowLength = 0 }

-- How large a texture may be, a side. Vulkan's own floor is 4096 and OpenGL's is 1024, and every
-- driver this runs on is well past both, so a picture bigger than this is refused by name rather
-- than by whatever a driver does about it.
local MAX_SIZE = 8192

-- How many layers one texture may have: 256 is Vulkan's floor for `maxImageArrayLayers`, and an
-- animation with more frames than that takes more textures rather than one longer one.
local MAX_LAYERS = 256

-- How much of a picture one upload stages through host visible memory, in pixels: one megabyte.
-- Every driver this runs on hands out a window of that memory rather than the whole card -- a
-- resizable BAR is what a machine with a large one has -- and an upload that asks for more than is
-- free is the one that fails, so a picture is uploaded in bands of this much however large it is.
-- Keeping the window small is also what keeps an idle app's resident memory small; the extra
-- bands of a very large picture are cheap next to holding eight megabytes that are usually empty.
local DEFAULT_UPLOAD_PIXELS = 256 * 1024

-- How many channels a picture of coverage is uploaded with. Vulkan samples a single channel texture
-- as (coverage, coverage, coverage, coverage) at the shader, so a font sheet of coverage is a
-- quarter of the memory the same sheet in four channels is; the OpenGL backend here has only four
-- channel pictures and says so, and a sheet of coverage is uploaded as white with the coverage in
-- the alpha there.
local COVERAGE_CHANNELS = backend.isVulkan and 1 or 4

--- A picture this library did not draw itself: a texture somebody else rendered -- another
--- renderer built on hood, a shader of an app's own -- or one this library made to be drawn into.
--- What an element is shown with, and what a pass draws into.
---
---   local stage = render:target(1024, 1024)   -- draw your shader into stage.view
---   div():style(sty():fill():image(stage))
---
--- A style takes one of these where it takes a picture's place: see `wonderland.StyleBuilder:image`.
---@class wonderland.Surface
---@field slot Texture # Which picture it is, as a quad names one
---@field texture hood.Texture # The texture itself, which is what a pass draws into
---@field view hood.TextureView # And the view of it a pass is given
---@field format hood.TextureFormat? # What its format is called, where this library made it: a texture of somebody else's is whatever they made it
---@field width number
---@field height number

---@class TextureManager
---@field device hood.Device
---@field sampler hood.Sampler
---@field layout hood.BindGroupLayout # The layout every texture's bind group is made with
---@field slots table<number, TextureManager.Slot> # What each picture is drawn by, by the id a quad holds: nought based
---@field slotCount number # How many of them there are, since the array is not a Lua one
---@field slotBuffer hood.Buffer # And those, in the buffer the shader reads them from
---@field slotCapacity number # How many it holds before it is made again
---@field textures table<number, TextureManager.Texture> # By the id a quad holds, nought based, with a hole where a picture was given back
---@field textureCount number # How many ids there have been, which is one past the last
---@field uploadPixels number # Pixels one upload may hold: the bands a picture is split into
---@field pendingSlots number[] # Slots written since the last frame was drawn, parallel to pendingImages
---@field pendingImages wonderland.Image[] # And the pictures written into them
---@field pendingFrom number[] # The first row of each that is written
---@field pendingRows number[] # And how many of them are
---@field stage ffi.ptr<ffi.uint8_t>? # The buffer a band is staged in, kept: a gif has one per frame
---@field stagePixels number # How much of a band it holds
---@field whiteTexture Texture # The picture a box with no picture of its own is drawn with
---@field errorTexture Texture # And the one that says a texture id was not one
---@field missingTexture TextureManager.Slot? # What every slot a picture was given back from names
---@field coverageChannels number # One where a picture of coverage is one channel, four where it is not
local TextureManager = {}
TextureManager.__index = TextureManager

---@param device hood.Device
---@param opts { uploadPixels: number? }? # What one upload may hold, for a machine that knows better
---@return TextureManager
function TextureManager.new(device, opts)
	local sampler = device:createSampler({
		minFilter = "linear",
		magFilter = "linear",
		mipmapFilter = "linear",
		addressModeU = "clamp-to-edge",
		addressModeV = "clamp-to-edge",
		addressModeW = "clamp-to-edge"
	})

	local layout = device:createBindGroupLayout({
		{ type = "texture", binding = 0, visibility = { "FRAGMENT" } },
		{ type = "sampler", binding = SAMPLER_BINDING, visibility = { "FRAGMENT" } },
		{ type = "storage-buffer", binding = SLOT_BINDING, visibility = { "FRAGMENT" } },
	})

	local this = setmetatable({
		device = device,
		sampler = sampler,
		layout = layout,
		uploadPixels = (opts and opts.uploadPixels) or DEFAULT_UPLOAD_PIXELS,
		pendingSlots = {},
		pendingImages = {},
		pendingFrom = {},
		pendingRows = {},
		stagePixels = 0,
		slots = {},
		slotCount = 0,
		slotBuffer = device:createBuffer({ size = 64 * SLOT_FLOATS * ffi.sizeof("float"),
			usages = { "STORAGE", "COPY_DST" } }),
		slotCapacity = 64,
		textures = {},
		textureCount = 0,
		coverageChannels = COVERAGE_CHANNELS,
	}, TextureManager)

	-- A box with no picture is drawn with the first of these, which is why it is uploaded first:
	-- the white texture is texture nought, and the quads of a background, a border or a caret ask
	-- for nought rather than for their own.
	this.whiteTexture = this:upload({
		width = 1,
		height = 1,
		channels = 4,
		pixels = ffi.new("uint8_t[?]", 4, { 255, 255, 255, 255 }),
		buffer = "",
	})
	this.errorTexture = this:upload({
		width = 2,
		height = 2,
		channels = 4,
		pixels = ffi.new("uint8_t[?]", 16, {
			255, 0, 255, 255,
			0, 0, 0, 255,
			0, 0, 0, 255,
			255, 0, 255, 255,
		}),
		buffer = "",
	})

	return this
end

function TextureManager:destroy()
	-- By id rather than by walking the table: a given-back picture leaves a hole, and a walk of a
	-- nought-based table that starts at one both misses the white picture and stops at that hole.
	for id = 0, self.textureCount - 1 do
		local texture = self.textures[id]

		if texture ~= nil then
			texture.bindGroup:destroy()
			texture.view:destroy()

			-- A texture that was wrapped rather than made here is the caller's, and what this gives
			-- back is the view it was shown through.
			if texture.owned then
				texture.texture:destroy()
			end
		end
	end

	self.textures = {}
	self.textureCount = 0
	self.slots = {}
	self.slotCount = 0
	self.pendingSlots = {}
	self.pendingImages = {}
	self.stage, self.stagePixels = nil, 0

	self.slotBuffer:destroy()
	self.sampler:destroy()
	self.layout:destroy()
end

--- How a picture of this size is laid out: the rows one band holds, and how many bands that is.
--- The bands come out equal whatever the picture is, so what an upload holds is bounded by the
--- width of the picture rather than by its height.
---@param width number
---@param height number
---@param uploadPixels number # What one upload may hold
---@return number layerHeight
---@return number bands
local function banding(width, height, uploadPixels)
	local rows = math.max(1, math.floor(uploadPixels / width))
	local bands = math.ceil(height / rows)

	return math.ceil(height / bands), bands
end

--- A texture of as many layers as the pictures going into it, and the bind group every quad drawn
--- from it is given.
---@param width number # The width of a layer, which is the width of the pictures
---@param height number # And its height, which is the rows of one band
---@param layers number
---@param format hood.TextureFormat? # The format of a pixel: rgba8unorm, or r8unorm for coverage
---@param channels number? # One where the format holds coverage, four where it holds colours
---@return number # Its place in `textures`
function TextureManager:createTexture(width, height, layers, format, channels)
	assert(width <= MAX_SIZE and height <= MAX_SIZE and layers <= MAX_LAYERS,
		string.format("A texture of %dx%dx%d is larger than this renderer makes", width, height, layers))

	channels = channels or 4
	format = format or "rgba8unorm"

	local texture = self.device:createTexture({
		extents = { dim = "2d", width = width, height = height, count = layers },
		format = format,
		usages = { "TEXTURE_BINDING", "COPY_DST" }
	})

	-- The shader samples every picture as an array of layers -- a picture's bands are its layers --
	-- so the view it is bound through is one, even for a picture of a single layer.
	local view = texture:createView({ dimension = "2d_array" })
	local id = self.textureCount

	self.textures[id] = {
		texture = texture,
		view = view,
		layers = layers,
		channels = channels,
		bindGroup = self:createBindGroup(view),
		owned = true,
	}

	self.textureCount = id + 1

	return id
end

---@param view hood.TextureView
---@return hood.BindGroup
function TextureManager:createBindGroup(view)
	return self.device:createBindGroup({
		layout = self.layout,
		entries = {
			{ type = "texture", binding = 0, texture = view, visibility = { "FRAGMENT" } },
			{ type = "sampler", binding = SAMPLER_BINDING, sampler = self.sampler,
				visibility = { "FRAGMENT" } },
			{ type = "storage-buffer", binding = SLOT_BINDING, buffer = self.slotBuffer,
				visibility = { "FRAGMENT" } },
		}
	})
end

--- Writes a picture into the layers of a texture, a band at a time: the layers `first` to
--- `first + bands - 1` hold it, its top band first.
---
--- Every band is written whole, the rows a picture does not reach being nothing at all, so what a
--- pixel reads past the bottom of a picture is transparent rather than what was there before.
---
--- What is held at once is one band's worth of pixels, which is what keeps a photograph from being
--- an upload the size of the photograph.
---@param texture number
---@param first number # The layer its first band goes in
---@param image wonderland.Image
---@param layerHeight number
---@param bands number
function TextureManager:writeBands(texture, first, image, layerHeight, bands)
	local width, height = image.width, image.height
	local layer = assert(self.textures[texture])
	local channels = layer.channels
	local rowBytes = width * channels

	-- Rows are staged one after another from the start of a 4 byte boundary, so that a row of
	-- coverage -- a byte a pixel rather than four -- reaches the gpu at the stride it has. What a
	-- copy into an image names is a row length in texels, so padded rows name their padded length
	-- in texels and the last row is padded rather than bleeding into the next.
	local stride = math.ceil(rowBytes / 4) * 4
	local rowLength = stride / channels
	local pixels = stride * layerHeight

	-- Kept rather than made per band: a gif is a band of a frame per frame, and a buffer of that
	-- size asked for and thrown away once per frame is churn for nothing.
	if self.stagePixels < pixels then
		self.stage = ffi.new("uint8_t[?]", pixels)
		self.stagePixels = pixels
	end

	local stage = assert(self.stage)

	for band = 0, bands - 1 do
		local top = band * layerHeight
		local rows = math.min(layerHeight, height - top)

		ffi.fill(stage, stride * layerHeight)

		for row = 0, rows - 1 do
			ffi.copy(stage + row * stride, image.pixels + (top + row) * rowBytes, rowBytes)
		end

		self.device.queue:writeTexture(layer.texture,
			{ layer = first + band, width = width, height = layerHeight, bytesPerRow = stride,
				rowLength = rowLength }, stage)
	end
end

--- Records what the shader needs to place a picture: the layer its bands start at, how many of
--- them a picture of its height spans, and the last of them.
---@param width number
---@param height number
---@param texture number
---@param first number
---@param layerHeight number
---@param bands number
---@return Texture
function TextureManager:addSlot(width, height, texture, first, layerHeight, bands)
	-- Counted rather than taken from `#slots`: a slot is nought based -- the shader reads the one
	-- a quad was drawn with -- and the length of a table whose keys start at nought is not a
	-- number Lua gives an answer for.
	local slot = self.slotCount

	if slot >= self.slotCapacity then
		self:growSlots(slot + 1)
	end

	self.slots[slot] = {
		width = width,
		height = height,
		texture = texture,
		base = first,
		scale = height / layerHeight,
		last = first + bands - 1,
		channels = assert(self.textures[texture]).channels,
	}

	self.slotCount = slot + 1

	self:writeSlot(slot, self.slotBuffer)

	return slot
end

---@param slot number
---@param buffer hood.Buffer
function TextureManager:writeSlot(slot, buffer)
	local metadata = assert(self.slots[slot])
	-- The fourth number tells the shader that what it samples is coverage in one channel rather
	-- than a white picture with the coverage in its alpha: the two read the same at the shader.
	local mono = metadata.channels == 1 and 1 or 0
	local entry = slotEntry

	entry[0], entry[1], entry[2], entry[3] = metadata.base, metadata.scale, metadata.last, mono

	self.device.queue:writeBuffer(buffer, SLOT_BYTES, entry, slot * SLOT_BYTES)
end

--- More room for what the shader reads, and a bind group per texture made again with it: a bind
--- group holds the buffer it was made with, and what a screen draws with has to be the slots as
--- they are now.
---@param slots number
function TextureManager:growSlots(slots)
	local capacity = self.slotCapacity
	while capacity < slots do
		capacity = capacity * 2
	end

	local buffer = self.device:createBuffer({ size = capacity * SLOT_FLOATS * ffi.sizeof("float"),
		usages = { "STORAGE", "COPY_DST" } })

	for slot = 0, self.slotCount - 1 do
		if self.slots[slot] ~= nil then self:writeSlot(slot, buffer) end
	end

	local old = self.slotBuffer

	self.slotBuffer = buffer
	self.slotCapacity = capacity

	-- Every picture is rebound, by its place in the array rather than by walking it: a released
	-- picture leaves a hole, and a walk that stops at one leaves every picture after it bound to
	-- the band buffer that is about to be given back -- which samples as the top row of the picture
	-- stretched down every column, because the metadata it reads is no longer there.
	local replaced = {}
	for id = 0, self.textureCount - 1 do
		local texture = self.textures[id]
		if texture ~= nil then
			replaced[#replaced + 1] = texture.bindGroup
			texture.bindGroup = self:createBindGroup(texture.view)
		end
	end

	-- What the old bind groups held is what a frame still in flight may be reading: hood gives
	-- them back once those submissions have finished, as it does a picture.
	for _, bindGroup in ipairs(replaced) do bindGroup:destroy() end
	old:destroy()
end

--- A texture of a picture's size and as many layers as an animation cycles through, which is what
--- a streamed animation is drawn out of: a few frames of room that the frames of the file are
--- written into one after another, rather than one layer for every frame of it.
---
--- What the layers hold until something is written into them is nothing, so a frame is drawn only
--- once it has been read.
---@param width number
---@param height number
---@param layers number
---@param channels number? # One for layers of coverage, four for ones of colours, which is the default
---@return number # The texture's place in `textures`
function TextureManager:uploadLayers(width, height, layers, channels)
	assert(width > 0 and height > 0 and width <= MAX_SIZE and height <= MAX_SIZE, string.format(
		"A %dx%d picture is larger than the %d pixels a side this renderer uploads a texture of.",
		width, height, MAX_SIZE))

	return self:createTexture(width, height, layers, channels == 1 and "r8unorm" or "rgba8unorm", channels)
end

--- What a picture drawn from a texture of layers is: the layer it starts at, and how many of them
--- its rows span, which for a frame is one.
---
--- A slot per frame a stream has reached is what makes a picture that has moved on a screen that
--- has changed: two frames of an animation share the texture they are drawn out of, and it is the
--- slot a quad names that says which of them it is.
---@param width number
---@param height number
---@param texture number
---@param first number
---@return Texture
function TextureManager:createSlot(width, height, texture, first)
	return self:addSlot(width, height, texture, first, height, 1)
end

--- One picture for a texture nobody uploaded: a texture made to be drawn into, or one another
--- renderer drew, shown like any other picture.
---
--- What is kept of it is a view of it as the array the shader samples, which is one layer of a
--- picture that is one layer: a quad samples it at the layer its slot names and at the row its
--- texture coordinates say, so a texture of one layer and one band draws as it is.
---@param texture hood.Texture
---@param opts { owned: boolean?, format: hood.TextureFormat? }? # Whether giving it back frees it, which a texture of somebody else's is not, and what its format is called where that is known
---@return wonderland.Surface
function TextureManager:wrap(texture, opts)
	local measured = texture --[[@as { width: number?, height: number? }]]
	local width, height = measured.width, measured.height

	assert(width ~= nil and height ~= nil, "A texture of somebody else's says how big it is")

	-- The array view the shader samples through.
	local view = texture:createView({ dimension = "2d_array" })
	local id = self.textureCount

	self.textures[id] = {
		texture = texture,
		view = view,
		layers = 1,
		channels = 4,
		bindGroup = self:createBindGroup(view),
		owned = opts ~= nil and opts.owned == true or nil,
	}

	self.textureCount = id + 1

	return {
		slot = self:createSlot(width, height, id, 0),
		texture = texture,
		view = view,
		format = opts ~= nil and opts.format or nil,
		width = width,
		height = height,
	}
end

--- A texture to draw into and show: what a shader of an app's own, or another renderer built on
--- hood, needs of this library -- a place for its output that a screen can draw.
---
--- It is made to be both drawn into and sampled, and in the format a picture is sampled in unless
--- the caller names another: a picture of a shader's own that holds more than a screen's worth of
--- light wants a wider one, and a texture of floats is sampled as the numbers in it are.
---@param width number
---@param height number
---@param opts { format: hood.TextureFormat? }?
---@return wonderland.Surface
function TextureManager:renderTarget(width, height, opts)
	assert(width > 0 and height > 0 and width <= MAX_SIZE and height <= MAX_SIZE, string.format(
		"A %dx%d texture is larger than the %d pixels a side this renderer makes.",
		width, height, MAX_SIZE))

	local name = (opts and opts.format) or "rgba8unorm"
	local texture = self.device:createTexture({
		extents = { dim = "2d", width = width, height = height, count = 1 },
		format = name,
		-- Drawn into by a pass, sampled by a screen, and written into by a picture an app read out
		-- of a file or worked out itself: what a target of an app's own is used for is all three.
		usages = { "TEXTURE_BINDING", "RENDER_ATTACHMENT", "COPY_DST" },
	})

	return self:wrap(texture, { owned = true, format = name })
end

--- Gives a surface back, which is what a texture of this library's own is freed with: the picture
--- it was is gone, and a quad that names it draws the one that says there is nothing there. What
--- a surface wrapped from somebody else's texture frees is the view it was shown through, and not
--- the texture: that one is the caller's.
---@param surface { slot: Texture }
function TextureManager:release(surface)
	local slot = surface.slot
	local metadata = self.slots[slot]
	if metadata == nil then return end
	local at = metadata.texture

	if metadata.missing then
		return
	end

	-- Destroying a texture a frame in flight still samples is undefined Vulkan and, on a
	-- driver that notices, a lost device. Covers are released while a page changes, which is
	-- exactly when the previous frame may still be in flight: hood holds each of these handles
	-- until the submissions that could read it have finished, so nothing is waited for here.
	--
	-- A texture of several pictures goes with the first of them: they are given back together.
	local texture = self.textures[at]

	if texture ~= nil then
		texture.bindGroup:destroy()
		texture.view:destroy()

		if texture.owned then
			texture.texture:destroy()
		end

		self.textures[at] = nil
	end

	-- The slot stays, naming the picture that says a picture is missing: a quad of a frame the
	-- screen still has may name it, and one that reads a slot that is not there is one the shader
	-- samples with layers that are not either. What it draws from then is the whole of that
	-- picture, one layer of it, which is what `bindGroup` answers with.
	local missing = self.missingTexture
	if missing == nil then
		local error = assert(self.slots[self.errorTexture])

		missing = {
			width = error.width,
			height = error.height,
			texture = error.texture,
			base = error.base,
			scale = error.scale,
			last = error.last,
			channels = error.channels,
			missing = true,
		}
		self.missingTexture = missing
	end

	self.slots[slot] = missing
	self:writeSlot(slot, self.slotBuffer)
end

--- Writes a picture into the layer a slot names, which is what a frame of a streamed animation is
--- read into.
---
--- What it does is hold it until the next frame is recorded, rather than upload it here: an upload
--- through the queue is a submit and a wait for the queue to go idle, and a frame of an animation
--- every tenth of a second waiting for the frame the gpu is drawing is a window that stutters.
--- See `flush`, which is where it becomes the gpu's.
---@param slot number
---@param image wonderland.Image
function TextureManager:writeLayer(slot, image)
	self:writeRows(slot, image, 0, image.height)
end

--- Some of the rows of a picture, written the same way: what a sheet of glyphs that gained one is.
---@param slot number
---@param image wonderland.Image # The whole of the picture, whatever is written of it
---@param from number # The first row that is written
---@param rows number
function TextureManager:writeRows(slot, image, from, rows)
	local metadata = assert(self.slots[slot])

	if image.width ~= metadata.width or image.height ~= metadata.height then
		assert(false, string.format("A %dx%d picture does not fit the %dx%d frame this layer holds", image.width,
			image.height, metadata.width, metadata.height))
	end

	assert(assert(image.channels) == metadata.channels, "A picture of another channel count does not fit this layer")

	-- The slot and the picture, in two arrays that are the same length: a table a written layer
	-- is a table the collector has to take back, and a frame of a streamed animation writes one
	-- several times a second while the atlas writes its sheets.
	local slots, images = self.pendingSlots, self.pendingImages

	slots[#slots + 1] = slot
	images[#images + 1] = image
	self.pendingFrom[#slots], self.pendingRows[#slots] = from, rows
end

--- Records some of a picture's rows into the frame, a copy for each of the bands they are in.
---@param encoder hood.CommandEncoder
---@param layer TextureManager.Texture
---@param metadata TextureManager.Slot
---@param image wonderland.Image
---@param from number
---@param rows number
local function recordRows(encoder, layer, metadata, image, from, rows)
	local width, channels = image.width, layer.channels

	-- A row is named in bytes, and a copy into an image names a row length in texels: a
	-- picture of coverage has one byte a pixel, so its rows are read at their own stride
	-- rather than at four bytes a pixel. A sheet is a power of two a side, so its rows are
	-- whole words and carry no padding.
	local bytesPerRow = width * channels

	if bytesPerRow % 4 ~= 0 then
		assert(false, string.format("A %d pixel row of %d channels is not a whole number of words", width,
			channels))
	end

	local bandRows = math.floor(metadata.height / metadata.scale + 0.5)
	local last = from + rows

	while from < last do
		local band = math.floor(from / bandRows)
		local y = from - band * bandRows
		local count = math.min(bandRows - y, last - from)

		layerWrite.layer, layerWrite.y = metadata.base + band, y
		layerWrite.width, layerWrite.height = width, count
		layerWrite.offset, layerWrite.bytesPerRow = from * bytesPerRow, bytesPerRow
		layerWrite.rowLength = width

		encoder:writeTexture(layer.texture, layerWrite, image.pixels)
		from = from + count
	end
end

--- Records the pictures written since the last frame into the frame about to be drawn: the copy is
--- the frame's own, so a frame that reads an animation costs the memcpy of one frame's pixels and
--- nothing waits for the gpu at all.
---
--- A frame that is not drawn -- one that came out the same as the one on screen -- leaves what is
--- pending for the next one, which is a frame later than the picture was read and no worse than
--- not being read at all.
---@param encoder hood.CommandEncoder
function TextureManager:flush(encoder)
	local slots, images = self.pendingSlots, self.pendingImages

	for index = 1, #slots do
		local slot, image = slots[index], images[index]
		if slot == nil or image == nil then error("a pending texture upload is missing") end

		local metadata = assert(self.slots[slot])

		-- A picture given back before the frame that would have shown it is not written: its slot
		-- names the one that says a picture is missing.
		if not metadata.missing then
			recordRows(encoder, assert(self.textures[metadata.texture]), metadata, image,
				assert(self.pendingFrom[index]), assert(self.pendingRows[index]))
		end

		slots[index], images[index] = nil, nil
	end
end

--- A picture, uploaded into a texture of its own and known by the id it comes back as. There is
--- nothing to allocate ahead of a picture: the picture is what is allocated.
---@param image wonderland.Image
---@return Texture
function TextureManager:upload(image)
	local width, height = image.width, image.height

	assert(width > 0 and height > 0 and width <= MAX_SIZE and height <= MAX_SIZE, string.format(
		"A %dx%d picture is larger than the %d pixels a side this renderer uploads a texture of.",
		width, height, MAX_SIZE))

	-- A picture is either colours, four channels sampled as four, or coverage, one channel the
	-- shader reads as a whole pixel. Anything else has no format here to be uploaded as.
	assert(image.channels == 4 or image.channels == 1, "A texture takes four channels or one")

	local channels = image.channels
	local format = channels == 1 and "r8unorm" or "rgba8unorm"
	local layerHeight, bands = banding(width, height, self.uploadPixels)
	local texture = self:createTexture(width, layerHeight, bands, format, channels)

	self:writeBands(texture, 0, image, layerHeight, bands)

	-- A picture is its bands one after another, so the shader finds the layer a pixel is in by how
	-- far down the picture it is.
	return self:addSlot(width, height, texture, 0, layerHeight, bands)
end

--- The bind group of the picture that says a picture is missing: what a slot that was given back,
--- or one nothing made, draws with. A released picture leaves its slot naming that one, so this is
--- only the second answer.
---@return hood.BindGroup
function TextureManager:errorBindGroup()
	local metadata = assert(self.slots[self.errorTexture])

	return assert(self.textures[metadata.texture]).bindGroup
end

---@param slot Texture
---@return hood.BindGroup
function TextureManager:bindGroup(slot)
	local metadata = self.slots[slot]

	if metadata == nil then
		return self:errorBindGroup()
	end

	local texture = self.textures[metadata.texture]

	if texture == nil then
		return self:errorBindGroup()
	end

	return texture.bindGroup
end

--- The size of the picture a slot is, which is the size it was uploaded at.
---@param slot Texture
---@return number, number
function TextureManager:getSize(slot)
	local metadata = self.slots[slot]

	assert(metadata, "Texture does not exist")

	return metadata.width, metadata.height
end

return TextureManager
