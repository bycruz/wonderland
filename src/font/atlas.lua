-- Glyphs, drawn into the pictures a screen samples: one atlas per face and pixel height, packed
-- when a character is first drawn rather than when the atlas is made, so any string an app hands
-- over is drawable. The pictures are the screen's rather than the atlas's -- see
-- `wonderland.font.sheets` -- and which one a glyph is in is written into the glyph.
local ffi = require("ffi")
local reader = require("wonderland.font.reader")
local Sheets = require("wonderland.font.sheets")
local utf8 = require("utf8")

-- How much room the glyphs of one face and one size may take, in pixels: sixteen 512 squares, which is
-- every glyph of a language the size of Japanese drawn at one size on one screen. Past the room a
-- character is drawn as the advance it takes and no ink.
local MAX_PIXELS = 16 * 512 * 512

-- How many fractions of a pixel a glyph is kept at. A pen is fractional -- a shaper's advances are,
-- and so is a line set against the right of its box -- and a glyph whose bitmap sits on the pixel it
-- is drawn at is spread over two of them by the sampler. At four, a copy is never more than an eighth
-- of a pixel from where the pen is, which is a fraction of a pixel of softness at any size.
local PHASES = 4

-- One glyph, as `wonderland.font.Glyph` says below. A struct because a session draws thousands of them: a
-- table of this many fields is four times the size.
local newGlyph = ffi.typeof([[
	struct {
		double u0, v0, u1, v1;
		double advance, left, top;
		uint32_t texture;
		int32_t x, y, width, height;
		bool colour;
	}
]])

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
---@field colour boolean # Whether the picture is its own colours rather than a shape to draw in one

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
---@field sheets wonderland.font.Sheets # Where its glyphs are packed, with every other font's
---@field usedPixels number # How much room its glyphs have taken, which is what the budget counts
local Atlas = {}
Atlas.__index = Atlas

-- Every character a screen is likely to draw, for an app that has not said which ones it draws.
-- Nothing outside it is refused: a character that is not baked here is baked when it is drawn.
Atlas.ASCII = " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"


---@param face wonderland.font.Face
---@param pixelHeight number
---@param opts { sheets: wonderland.font.Sheets?, characters: string? }?
---@return wonderland.font.Atlas
function Atlas.new(face, pixelHeight, opts)
	local ascent, descent = face:metrics(pixelHeight)
	assert(ascent and descent)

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
		sheets = opts and opts.sheets or Sheets.new(),
		usedPixels = 0,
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
---@param config { pixelHeight: number?, characters: string?, sheets: wonderland.font.Sheets? }?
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
		sheets = opts.sheets,
		characters = opts.characters,
	})
end

--- A face and a size, from the bytes of a font rather than a file: what an app that carries a face
--- in a Lua module draws with when it has no screen.
---@param config { pixelHeight: number?, characters: string?, sheets: wonderland.font.Sheets? }?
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
		sheets = opts.sheets,
		characters = opts.characters,
	})
end

---@param content string
---@return boolean
function Atlas.isValid(content)
	return reader.isValid(content)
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
	local width, height = ink.width, ink.height
	local area = Sheets.area(width, height)
	local fits = width > 0 and height > 0 and self.usedPixels + area <= MAX_PIXELS

	---@type wonderland.font.Glyph
	local glyph = newGlyph() --[[@as wonderland.font.Glyph]]

	glyph.advance, glyph.left, glyph.top = advance, ink.left, ink.top
	glyph.colour = ink.colour == true

	if fits then
		pixels = assert(pixels)
		self.usedPixels = self.usedPixels + area

		local sheet, x, y = self.sheets:room(width, height, ink.colour == true)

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
		elseif sheet.channels == 1 then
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

--- Forgets everything packed: what is kept is the face and the size, so a line drawn again packs its
--- glyphs afresh rather than reading a font file again.
function Atlas:release()
	self.sheets:forget(self.usedPixels)
	self.glyphs = {}
	self.glyphIds = {}
	self.usedPixels = 0
end

return Atlas
