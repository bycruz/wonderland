-- The pictures glyphs are packed into, shared by every font of a screen.
--
-- One set for all of them, because a run of quads is drawn with one picture bound: a row of a list is
-- a title, a line under it and a few icons, each of them another font, and a picture a font was as
-- many draw calls a row. It is also what fills a picture up: a font draws a few dozen characters of
-- what it could, and a picture of its own is mostly room nothing is ever packed in.
--
-- A sheet is filled from the top down in rows of glyphs, and another one is made when it is full. None
-- of them grows, since that would move the glyphs already packed in it. Only the one being filled
-- keeps its pixels in memory, and only the rows that gained a glyph are written to the gpu. Several
-- sheets are layers of one texture, so that a line drawn from two of them is still one draw call.
--
-- There are two kinds. A shape is coverage, one byte a pixel where the texture manager can sample one
-- channel, which the shader draws the text's colour through. A picture -- an emoji -- is its own
-- colours, four bytes a pixel. What holds one is not room for the other.
local ffi = require("ffi")

-- Named here so that another module's declaration of either cannot clash with these.
ffi.cdef [[
	void *wl_sheet_calloc(size_t count, size_t size) __asm__("calloc");
	void wl_sheet_free(void *pointer) __asm__("free");
]]

---@class wonderland.font.SheetMemory
---@field wl_sheet_calloc fun(count: number, size: number): ffi.ptr<ffi.uint8_t>
---@field wl_sheet_free fun(pointer: ffi.ptr<ffi.uint8_t>)
local C = ffi.C --[[@as wonderland.font.SheetMemory]]

--- The pixels of a sheet, all nought. They come from the C library rather than from LuaJIT because a
--- block this size is fresh from the system there: the rows no glyph has reached are nothing the process
--- holds, where LuaJIT writes a nought into every one of them.
---@param bytes number
---@return ffi.ptr<ffi.uint8_t>
local function blank(bytes)
	local pointer = C.wl_sheet_calloc(1, bytes)
	assert(pointer ~= nil, "Out of memory for a sheet of glyphs")

	return ffi.gc(ffi.cast("uint8_t *", pointer), C.wl_sheet_free) --[[@as ffi.ptr<ffi.uint8_t>]]
end

--- How many bytes a pixel of a sheet takes: one where the sheet is coverage only, which is what a
--- glyph of a shape is, and four where it is a picture's own colours.
local COVERAGE_BYTES = 1
local COLOUR_BYTES = 4

-- The side a sheet is made at: a power of two, so that its rows are whole words of memory. A quarter
-- of a megabyte of coverage holds the letters of a few fonts; four bytes a pixel is four times that,
-- and a screen draws few emoji. A glyph that takes more than half of the side is
-- given a sheet of a bigger one.
local COVERAGE_SIDE = 512
local COLOUR_SIDE = 256

-- How many sheets of coverage a texture is made with room for.
local COVERAGE_LAYERS = 4

-- How much room is left around a glyph. Sampling is linear, so a glyph a fraction of a pixel off the
-- grid of its sheet would blend with its neighbour: the padding is what keeps that from reaching it.
local PADDING = 1

--- One picture of packed glyphs.
---@class wonderland.font.Sheet
---@field image wonderland.Image
---@field texture number # 0 where there is no gpu to upload it to
---@field pixels ffi.ptr<ffi.uint8_t> # The sheet's own bytes, one or four a pixel, written in place
---@field channels number # One where the sheet is coverage only, four where it is a picture
---@field width number
---@field height number
---@field nextX number
---@field nextY number
---@field rowHeight number
---@field dirtyFrom number # The rows a glyph has been packed in since they were last written
---@field dirtyTo number # And the one after the last of them: none where it is not past the first

---@class wonderland.font.Sheets
---@field pictures TextureManager? # Where a sheet is put, where there is one
---@field coverageChannels number # One where coverage is packed in one channel, four where it is in alpha
---@field side number? # The side of a sheet of either kind, where a test names one
---@field textures number[] # The picture of every sheet there is
---@field coverage wonderland.font.Sheet? # The sheet shapes are being packed into
---@field colours wonderland.font.Sheet? # And the one pictures are
---@field texture number? # The texture the next sheet of coverage is a layer of, where it has one left
---@field layer number # And which layer that is
---@field livePixels number # How much of them holds a glyph of a font that still has it
---@field deadPixels number # And how much holds one no font has any more
local Sheets = {}
Sheets.__index = Sheets

---@param pictures TextureManager?
---@param side number?
---@return wonderland.font.Sheets
function Sheets.new(pictures, side)
	return setmetatable({
		pictures = pictures,
		-- A texture manager that draws coverage from one channel says so; one that does not --
		-- the OpenGL backend, whose textures are all four channels -- keeps the coverage in the
		-- alpha of a white sheet.
		coverageChannels = pictures ~= nil and pictures.coverageChannels or COVERAGE_BYTES,
		side = side,
		textures = {},
		layer = 0,
		livePixels = 0,
		deadPixels = 0,
	}, Sheets)
end

--- Moves a sheet's cursor to where a glyph of this size goes, and answers whether it had the room.
---@param sheet wonderland.font.Sheet
---@param width number
---@param height number
---@return boolean
local function takeRoom(sheet, width, height)
	if sheet.nextX + width + PADDING > sheet.width then
		sheet.nextX = PADDING
		sheet.nextY = sheet.nextY + sheet.rowHeight + PADDING
		sheet.rowHeight = 0
	end

	if sheet.nextY + height + PADDING > sheet.height then
		return false
	end

	sheet.rowHeight = math.max(sheet.rowHeight, height)

	return true
end

---@param colour boolean
---@param least number # The longest side of the glyph it is made for
---@return wonderland.font.Sheet
function Sheets:make(colour, least)
	local side = self.side or (colour and COLOUR_SIDE or COVERAGE_SIDE)

	while side < (least + PADDING) * 2 do
		side = side * 2
	end

	local channels = colour and COLOUR_BYTES or self.coverageChannels
	local pixels = blank(side * side * channels)

	if not colour and channels == COLOUR_BYTES then
		-- What the shader multiplies by the text colour is white, so the sheet is white everywhere
		-- and the alpha is what says where there is ink.
		for at = 0, side * side - 1 do
			pixels[at * 4], pixels[at * 4 + 1], pixels[at * 4 + 2] = 255, 255, 255
		end
	end

	---@type wonderland.Image
	local image = { width = side, height = side, channels = channels, pixels = pixels }
	local pictures = self.pictures
	local texture = 0

	if pictures ~= nil and (colour or side ~= COVERAGE_SIDE) then
		texture = pictures:upload(image)
	elseif pictures ~= nil then
		if self.texture == nil then
			self.texture, self.layer = pictures:uploadLayers(side, side, COVERAGE_LAYERS, channels), 0
		end

		texture = pictures:createSlot(side, side, self.texture, self.layer)
		self.layer = self.layer + 1

		-- What a layer holds before anything is written into it is nothing in particular.
		pictures:writeRows(texture, image, 0, side)

		if self.layer == COVERAGE_LAYERS then
			self.texture = nil
		end
	end

	self.textures[#self.textures + 1] = texture

	return {
		image = image,
		texture = texture,
		pixels = pixels,
		channels = channels,
		width = side,
		height = side,
		nextX = PADDING,
		nextY = PADDING,
		rowHeight = 0,
		dirtyFrom = side,
		dirtyTo = 0,
	}
end

--- What has been packed into a sheet since it was last written, handed to the texture manager.
---@param pictures TextureManager
---@param sheet wonderland.font.Sheet?
local function write(pictures, sheet)
	if sheet == nil or sheet.dirtyTo <= sheet.dirtyFrom then
		return
	end

	pictures:writeRows(sheet.texture, sheet.image, sheet.dirtyFrom, sheet.dirtyTo - sheet.dirtyFrom)
	sheet.dirtyFrom, sheet.dirtyTo = sheet.height, 0
end

--- Room for a glyph of this size, which is at `nextX` and `nextY` of the sheet that is answered: the
--- caller writes its pixels there, before asking for another.
---@param width number
---@param height number
---@param colour boolean # Whether the glyph is a picture rather than a shape
---@return wonderland.font.Sheet sheet
---@return number x
---@return number y
function Sheets:room(width, height, colour)
	-- Not `and` and `or`: before the first picture there is no sheet for one, and a sheet of coverage
	-- has a quarter of the memory.
	local sheet = self.coverage
	if colour then sheet = self.colours end

	if sheet == nil or not takeRoom(sheet, width, height) then
		-- What is left of the full one is let go of: its pixels are written with the next frame,
		-- and the picture is all that is kept of it after that.
		if self.pictures ~= nil then
			write(self.pictures, sheet)
		end

		sheet = self:make(colour, math.max(width, height))
		takeRoom(sheet, width, height)

		if colour then
			self.colours = sheet
		else
			self.coverage = sheet
		end
	end

	local x, y = sheet.nextX, sheet.nextY

	sheet.nextX = x + width + PADDING
	sheet.dirtyFrom = math.min(sheet.dirtyFrom, y)
	sheet.dirtyTo = math.max(sheet.dirtyTo, y + height)
	self.livePixels = self.livePixels + Sheets.area(width, height)

	return sheet, x, y
end

--- How much of a sheet a glyph of this size takes.
---@param width number
---@param height number
---@return number
function Sheets.area(width, height)
	return (width + PADDING) * (height + PADDING)
end

--- Says that a font no longer has the glyphs it packed, which took this much room. The room is not
--- used again until the sheets are: see `wasteful`.
---@param pixels number
function Sheets:forget(pixels)
	self.livePixels = self.livePixels - pixels
	self.deadPixels = self.deadPixels + pixels
end

--- Whether more of the sheets holds glyphs that were forgotten than ones that were not, and at least a
--- sheet of them: that is when packing what is still drawn into new ones gives anything back.
---@return boolean
function Sheets:wasteful()
	return self.deadPixels > self.livePixels and self.deadPixels > COVERAGE_SIDE * COVERAGE_SIDE
end

--- Gives every sheet back. Every font has to have forgotten its glyphs.
function Sheets:release()
	local pictures = self.pictures

	if pictures ~= nil then
		for index = 1, #self.textures do
			pictures:release({ slot = self.textures[index] })
		end
	end

	self.textures = {}
	self.coverage, self.colours, self.texture = nil, nil, nil
	self.livePixels, self.deadPixels = 0, 0
end

--- What has been packed since the last frame, put into the pictures the screen samples.
function Sheets:flush()
	local pictures = self.pictures

	if pictures ~= nil then
		write(pictures, self.coverage)
		write(pictures, self.colours)
	end
end

return Sheets
