-- Glyphs, drawn into the pictures a screen samples: one atlas per face and pixel height, packed
-- when a character is first drawn rather than when the atlas is made, so any string an app hands
-- over is drawable.
--
-- A sheet is small and more of them are made as a face and a size come to need, rather than one
-- picture that grows: growing one would move every glyph already packed in it, and a line measured
-- against the old positions is drawn from the wrong place. Which sheet a glyph is in is written into
-- the glyph, so nothing is measured twice.
--
-- The side of a sheet comes from what is packed in it rather than from the size of the text: a face
-- draws glyphs no taller than its pixel height, so a sheet two glyphs across and two down is enough
-- room to start with, and an icon face that draws a dozen marks at sixty pixels keeps a sheet of 128
-- rather than reserving half a megabyte of picture it never fills. A glyph bigger than the sheet --
-- an emoji a fallback face draws, which is taller than the line -- grows the side for the sheets
-- made after it. What a sheet is, is a picture a glyph is sampled from and not a size the text is
-- drawn at: the same glyphs, packed into a sheet of another side, read the same.
local ffi = require("ffi")
local reader = require("wonderland.font.reader")
local utf8 = require("utf8")

--- How many bytes a pixel of a sheet takes: one where the sheet is coverage only, which is what a
--- glyph of a shape is, and four where it is a picture's own colours.
local COVERAGE_BYTES = 1
local COLOUR_BYTES = 4

--- The smallest side a sheet is made at, which is room for a handful of small glyphs. A sheet this
--- small is sixteen kilobytes of coverage, so a face that draws one character costs that and no
--- more.
local MIN_SIDE = 64

--- The side a sheet of a font at this pixel height starts at: room for two glyphs across and two
--- down, rounded up to the next power of two so that a sheet's rows are whole words of memory and a
--- shader can find a glyph in it by dividing by its side.
---@param pixelHeight number
---@return number
local function sheetSide(pixelHeight)
	local side = MIN_SIDE

	while side < pixelHeight * 2 do
		side = side * 2
	end

	return side
end

-- How much ink one face and one size may pack, in pixels: sixteen 512 squares, which is every glyph
-- of a language the size of Japanese drawn at one size on one screen. A smaller sheet holds fewer
-- glyphs and takes more of them, so that the room a font has does not depend on the side of the sheet
-- it happens to pack into. Past the room a character is drawn as the advance it takes and no ink.
local MAX_SHEET_PIXELS = 16 * 512 * 512

-- How much room is left around a glyph. Sampling is linear, so a glyph a fraction of a pixel off the
-- grid of its sheet would blend with its neighbour: the padding is what keeps that from reaching it.
local PADDING = 1

-- How many fractions of a pixel a glyph is kept at. A pen is fractional -- a shaper's advances are,
-- and so is a line set against the right of its box -- and a glyph whose bitmap sits on the pixel it
-- is drawn at is spread over two of them by the sampler. At four, a copy is never more than an eighth
-- of a pixel from where the pen is, which is a fraction of a pixel of softness at any size.
local PHASES = 4

--- One glyph, packed: where its ink is in its sheet and where that ink sits against the pen and
--- the baseline.
---@class wonderland.font.Glyph
---@field texture number # The picture the sheet it is in is, which a quad samples
---@field x number
---@field y number
---@field width number
---@field height number
---@field u0 number
---@field v0 number
---@field u1 number
---@field v1 number
---@field advance number # How far the pen moves for it, in whole pixels
---@field left number # Where the ink starts from the pen, in whole pixels
---@field top number # And from the baseline, downwards, in whole pixels
---@field colour boolean? # Whether the picture is its own colours rather than a shape to draw in one

--- One picture of packed glyphs, with room left in it.
---@class wonderland.font.Sheet
---@field image wonderland.Image
---@field texture number # 0 where there is no gpu to upload it to
---@field pixels ffi.ptr<ffi.uint8_t> # The sheet's own bytes, one or four a pixel, written in place
---@field channels number # One where the sheet is coverage only, four where it is a picture
---@field width number
---@field height number
---@field dirty boolean # Whether a glyph has been packed since it was last written
---@field colour boolean # Whether what it holds is a picture's own colours rather than coverage
---@field nextX number
---@field nextY number
---@field rowHeight number

--- One face at one pixel height, and the glyphs of it that have been drawn.
---@class wonderland.font.Atlas
---@field face wonderland.font.Face
---@field pixelHeight number
---@field ascent number
---@field descent number
---@field lineHeight number
---@field glyphs table<number, wonderland.font.Glyph>
---@field glyphIds table<number, wonderland.font.Glyph> # The same, by the glyph's own number
---@field phases number # How many fractions of a pixel a glyph is kept at: one where the reader cannot
---@field sheets wonderland.font.Sheet[]
---@field pictures TextureManager? # Where a packed sheet is put, where there is one
---@field size number # The side a sheet is made at now, which grows when a glyph needs more
---@field baseSize number # And the side it started at, restored when the atlases are given back
---@field usedPixels number # How much room sheets have taken, which is what the budget counts
---@field dirty boolean # Whether a sheet has been packed since the last flush
---@field coverageChannels number # One where coverage is packed in one channel, four where it is in alpha
local Atlas = {}
Atlas.__index = Atlas

-- Every character a screen is likely to draw, for an app that has not said which ones it draws.
-- Nothing outside it is refused: a character that is not baked here is baked when it is drawn.
Atlas.ASCII = " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"


---@param face wonderland.font.Face
---@param pixelHeight number
---@param opts { pictures: TextureManager?, characters: string?, size: number? }?
---@return wonderland.font.Atlas
function Atlas.new(face, pixelHeight, opts)
	local ascent, descent = face:metrics(pixelHeight)
	assert(ascent and descent)
	local pictures = opts and opts.pictures
	local size = (opts and opts.size) or sheetSide(pixelHeight)

	---@type wonderland.font.Atlas
	local atlas = setmetatable({
		face = face,
		pixelHeight = pixelHeight,
		ascent = ascent,
		descent = descent,
		lineHeight = ascent - descent,
		glyphs = {},
		glyphIds = {},
		phases = reader.subpixel() and PHASES or 1,
		sheets = {},
		pictures = pictures,
		size = size,
		baseSize = size,
		usedPixels = 0,
		-- Whether a sheet has been packed since the last flush. A frame with nothing new in the
		-- font is most frames, and the flush then has no sheet to write: the walk of the sheets
		-- is skipped rather than entered and left, which is a trace abort a frame -- see `flush`.
		dirty = false,
		-- A texture manager that draws coverage from one channel says so; one that does not --
		-- the OpenGL backend, whose textures are all four channels -- keeps the coverage in the
		-- alpha of a white sheet.
		coverageChannels = pictures ~= nil and pictures.coverageChannels or COVERAGE_BYTES,
	}, Atlas)

	-- What an app said it would draw is baked now rather than on the first line that draws it,
	-- which is a screen of text that draws without a frame of packing. Everything else waits.
	local characters = opts and opts.characters

	if characters ~= nil then
		for at = 1, #characters do
			atlas:glyph(characters:byte(at))
		end
	end

	return atlas
end

--- A face and a size, from a font file: what a test measuring lines with no screen draws with.
---@param config { pixelHeight: number?, characters: string?, size: number?, pictures: TextureManager? }?
---@param path string
---@param index number?
---@return wonderland.font.Atlas? atlas
---@return string? err
function Atlas.fromPath(config, path, index)
	local face, err = reader.open(path, index)

	if face == nil then
		return nil, err
	end

	local opts = config or {}

	return Atlas.new(face, opts.pixelHeight or 16, {
		pictures = opts.pictures,
		characters = opts.characters,
		size = opts.size,
	})
end

--- A face and a size, from the bytes of a font rather than a file: what an app that carries a face
--- in a Lua module draws with when it has no screen.
---@param config { pixelHeight: number?, characters: string?, size: number?, pictures: TextureManager? }?
---@param content string
---@param index number?
---@return wonderland.font.Atlas? atlas
---@return string? err
function Atlas.fromBytes(config, content, index)
	local face, err = reader.openBytes(content, index)

	if face == nil then
		return nil, err
	end

	local opts = config or {}

	return Atlas.new(face, opts.pixelHeight or 16, {
		pictures = opts.pictures,
		characters = opts.characters,
		size = opts.size,
	})
end

---@param content string
---@return boolean
function Atlas.isValid(content)
	return reader.isValid(content)
end

--- Moves a sheet's cursor past room for a glyph of this size, and answers whether it had that room.
--- The cursor is advanced only when the glyph fits, so a sheet that is too small for this one is
--- left where it was for the next glyph that does fit.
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

--- A sheet with room for a glyph of this size, or a new one: what a full sheet is, and what
--- running out of them is, are both answered here rather than by the caller.
---
--- A glyph bigger than the sheets this atlas makes grows the side the ones after it are made at.
--- Glyphs already packed keep the picture they were packed into: what a glyph records is where in
--- its own sheet it is, so a sheet of another side reads the same.
---@param width number
---@param height number
---@param colour boolean? # Whether the glyph is a picture rather than a shape
---@return wonderland.font.Sheet? sheet
function Atlas:room(width, height, colour)
	if width + PADDING * 2 > self.size or height + PADDING * 2 > self.size then
		local needed = math.max(width, height) + PADDING * 2
		local size = self.size

		while size < needed do
			size = size * 2
		end

		self.size = size
	end

	local wantColour = colour == true
	local sheets = self.sheets

	-- A sheet of one kind is not room for a glyph of the other: what holds a shape is white where
	-- nothing is packed, and what holds a picture is nothing.
	for index = #sheets, 1, -1 do
		local sheet = sheets[index]

		if sheet.colour == wantColour and takeRoom(sheet, width, height) then
			return sheet
		end
	end

	-- What is left of the room this face and size may pack, counted in pixels whatever the side of
	-- the sheet it is packed into: a smaller sheet holds fewer glyphs and takes more of them.
	local pixels = self.size * self.size

	if self.usedPixels + pixels > MAX_SHEET_PIXELS then
		return nil
	end

	local sheet = self:sheet(colour)

	if not takeRoom(sheet, width, height) then
		return nil
	end

	return sheet
end

--- Makes one more sheet.
---
--- A sheet of a shape holds coverage: one byte a pixel where the texture manager can sample one
--- channel, so a sheet is a quarter of the memory a white picture with the coverage in its alpha
--- would be and the shader reads the same value out of it. Where the backend has only four channel
--- pictures the sheet is white everywhere and the coverage is its alpha; either way what is drawn is
--- the text colour where there is ink and nothing where there is not. A glyph a font draws as a
--- picture of its own -- an emoji -- goes in a sheet of the other kind: nothing where there is no
--- ink and the picture's own colours where there is. The two kinds cannot share a sheet.
---@param colour boolean? # Whether the sheet is for pictures rather than for shapes
---@return wonderland.font.Sheet
function Atlas:sheet(colour)
	local size = self.size
	local isColour = colour == true
	local channels = isColour and COLOUR_BYTES or self.coverageChannels
	local pixels = ffi.new("uint8_t[?]", size * size * channels)

	if not isColour and channels == COLOUR_BYTES then
		-- What the shader multiplies by the text colour is white, so the sheet is white everywhere
		-- and the alpha is what says where there is ink: a pixel with no ink is not drawn at all.
		local white = ffi.new("uint8_t[?]", size * 4)

		for index = 0, size - 1 do
			white[index * 4], white[index * 4 + 1], white[index * 4 + 2] = 255, 255, 255
		end

		for row = 0, size - 1 do
			ffi.copy(pixels + row * size * 4, white, size * 4)
		end
	end

	---@type wonderland.Image
	local image = { width = size, height = size, channels = channels, pixels = pixels }

	---@type wonderland.font.Sheet
	local sheet = {
		image = image,
		texture = self.pictures ~= nil and self.pictures:upload(image) or 0,
		pixels = pixels,
		channels = channels,
		width = size,
		height = size,
		dirty = false,
		colour = isColour,
		nextX = PADDING,
		nextY = PADDING,
		rowHeight = 0,
	}

	self.usedPixels = self.usedPixels + size * size
	self.sheets[#self.sheets + 1] = sheet

	return sheet
end

--- Whether this face draws the character at all.
---@param codepoint number
---@return boolean
function Atlas:hasGlyph(codepoint)
	return self.face:hasGlyph(codepoint)
end

--- Which copy of a glyph is nearest where a pen is, and the pixel that pen is in: the glyph's own ink
--- is measured from a whole pixel, so the fraction of a pixel it sits at is the copy that is drawn.
---
--- A reader that draws a glyph at the pixel it is at has one copy, and the position comes back as it
--- was: what is drawn there is a bitmap on the grid, and where it lands is the line's own business.
---@param position number
---@return number phase
---@return number x
function Atlas:phaseOf(position)
	if self.phases == 1 then
		return 0, position
	end

	local whole = math.floor(position)
	local phase = math.floor((position - whole) * self.phases + 0.5)

	-- Rounded up to the far side of the pixel, which is the next pixel's first copy.
	if phase == self.phases then
		return 0, whole + 1
	end

	return phase, whole
end

--- Where a character's ink goes, packed into a sheet now if this is the first line that draws it.
---@param codepoint number
---@param phase number? # Which fraction of a pixel it is drawn at, where the reader draws one there
---@return wonderland.font.Glyph
function Atlas:glyph(codepoint, phase)
	phase = phase or 0

	local key = codepoint * self.phases + phase
	local known = self.glyphs[key]

	if known ~= nil then
		return known
	end

	local advance = math.floor(self.face:advance(codepoint, self.pixelHeight) + 0.5)
	local ink = self.face:ink(codepoint, self.pixelHeight, self:offset(phase))
	local glyph = self:pack(ink, advance)

	self.glyphs[key] = glyph

	return glyph
end

--- How far past the pixel a glyph is asked for, as the fraction of one it is kept at: the reader's
--- own, or nothing where it draws every glyph at the pixel it sits on.
---@param phase number
---@return number?
function Atlas:offset(phase)
	if self.phases == 1 or phase == 0 then
		return nil
	end

	return phase / self.phases
end

--- Where one glyph of a font goes, by the number the font gave it rather than by the character it was
--- asked for: a shaper answers with glyphs -- of a letter, a ligature, a mark -- and what is packed is
--- what it named. The advance is the one it was first packed with: a shaped run moves its pen by the
--- advance the shaper gave for that occurrence, which differs across a kerned pair.
---@param glyph number # Which glyph of the face it is
---@param advance number # How far the pen moved for it, in whole pixels
---@param phase number? # Which fraction of a pixel it is drawn at: see `Atlas.offset`
---@return wonderland.font.Glyph
function Atlas:byGlyph(glyph, advance, phase)
	phase = phase or 0

	local key = glyph * self.phases + phase
	local known = self.glyphIds[key]

	if known ~= nil then
		return known
	end

	local ink = reader.ink(self.face, glyph, self.pixelHeight, self:offset(phase))
	if ink == nil then error("the glyph has no ink") end
	local packed = self:pack(ink, advance)

	self.glyphIds[key] = packed

	return packed
end

--- One glyph of a font, packed into a sheet, which is what a character of one comes to.
---@param ink wonderland.font.Ink
---@param advance number
---@return wonderland.font.Glyph
function Atlas:pack(ink, advance)
	local pixels = ink.pixels
	local sheet = ink.width > 0 and ink.height > 0 and self:room(ink.width, ink.height, ink.colour) or nil

	---@type wonderland.font.Glyph
	local glyph = {
		texture = 0,
		x = 0,
		y = 0,
		width = 0,
		height = 0,
		u0 = 0,
		v0 = 0,
		u1 = 0,
		v1 = 0,
		advance = advance,
		left = ink.left,
		top = ink.top,
		colour = ink.colour or nil,
	}

	if sheet ~= nil then
		pixels = assert(pixels)
		local x, y = sheet.nextX, sheet.nextY
		local width, height = ink.width, ink.height

		-- A shape writes the sheet's coverage channel: one byte a pixel, or the alpha of a white
		-- picture where the backend has only four channel textures.
		--
		-- A picture -- an emoji -- writes all four: the platform's order, each byte already
		-- multiplied by the alpha, which is divided back out here because the shader blends by it.
		if ink.colour then
			for row = 0, height - 1 do
				local from = pixels + row * width * 4
				local into = sheet.pixels + ((y + row) * sheet.width + x) * 4

				for column = 0, width - 1 do
					local at = column * 4
					local alpha = from[at + 3]

					if alpha == 0 then
						into[at], into[at + 1], into[at + 2], into[at + 3] = 0, 0, 0, 0
					else
						local scale = 255 / alpha

						-- What a face hands over is blue, green, red and alpha, and what a sheet is
						-- holds red, green, blue and the alpha of it.
						into[at] = math.min(255, math.floor(from[at + 2] * scale + 0.5))
						into[at + 1] = math.min(255, math.floor(from[at + 1] * scale + 0.5))
						into[at + 2] = math.min(255, math.floor(from[at] * scale + 0.5))
						into[at + 3] = alpha
					end
				end
			end
		elseif sheet.channels == COVERAGE_BYTES then
			for row = 0, height - 1 do
				local from = pixels + row * width
				local into = sheet.pixels + (y + row) * sheet.width + x

				for column = 0, width - 1 do
					into[column] = from[column]
				end
			end
		else
			for row = 0, height - 1 do
				local from = pixels + row * width
				local into = sheet.pixels + ((y + row) * sheet.width + x) * 4 + 3

				for column = 0, width - 1 do
					into[column * 4] = from[column]
				end
			end
		end

		sheet.nextX = sheet.nextX + width + PADDING
		sheet.dirty = true
		self.dirty = true

		glyph.texture = sheet.texture
		glyph.x, glyph.y, glyph.width, glyph.height = x, y, width, height
		glyph.u0, glyph.v0 = x / sheet.width, y / sheet.height
		glyph.u1, glyph.v1 = (x + width) / sheet.width, (y + height) / sheet.height
	end

	self.face:freeInk(ink)

	return glyph
end

--- The quad a character draws, as the atlas holds it: where its ink is in its sheet and where
--- that ink sits against the pen and the baseline. The character is packed by this call if it is
--- the first time anything has drawn it.
---@param char string
---@return wonderland.font.Glyph
function Atlas:getCharUVs(char)
	local codepoint = utf8.one(char)

	return self:glyph(codepoint)
end

--- What has been packed since the last frame, written into the pictures the screen samples. A
--- sheet is written whole because a texture is written in bands here, and a patch of one is not
--- what that call takes: a sheet that gained a glyph is one small copy of itself, on the frame
--- after the glyph was packed and no frame at all after it. A sheet is small enough that writing
--- it whole is cheaper than tracking which rows of it a glyph landed in.
---
--- The frame has one sheet almost every time, and that sheet is written without a loop: a loop
--- here is entered from the frame's recording and left again on the first sheet, which is the
--- "leaving loop in root trace" that ends the recording of every frame. More than one sheet is
--- rare enough to keep its loop in `flushRest`.
---@param sheets wonderland.font.Sheet[]
---@param pictures TextureManager
local function flushRest(sheets, pictures)
	for index = 2, #sheets do
		local sheet = sheets[index]

		if sheet.dirty then
			pictures:writeLayer(sheet.texture, sheet.image)
			sheet.dirty = false
		end
	end
end

function Atlas:flush()
	local pictures = self.pictures

	if pictures == nil then
		return
	end

	if not self.dirty then
		return
	end

	local sheets = self.sheets
	local first = sheets[1]

	if first == nil then
		self.dirty = false

		return
	end

	if first.dirty then
		pictures:writeLayer(first.texture, first.image)
		first.dirty = false
	end

	if #sheets > 1 then
		flushRest(sheets, pictures)
	end

	self.dirty = false
end

--- Gives the pictures back, and everything packed into them. What is kept is the face and the
--- size, so a line drawn again packs into a new sheet of the same side rather than reading a font
--- file again: the caller rebuilds the atlas with `Atlas.new` from the same face.
function Atlas:release()
	local pictures = self.pictures

	if pictures ~= nil then
		for index = 1, #self.sheets do
			local sheet = self.sheets[index]

			if sheet.texture ~= 0 then
				pictures:release({ slot = sheet.texture })
				sheet.texture = 0
			end
		end
	end

	self.sheets = {}
	self.dirty = false
	self.glyphs = {}
	self.glyphIds = {}
	self.usedPixels = 0
	self.size = self.baseSize
end

return Atlas
