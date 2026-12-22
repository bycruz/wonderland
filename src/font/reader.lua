-- What reads a font file and shapes a line of text: the machine's own text stack, through `texter`.
-- FreeType and HarfBuzz on linux and android, Uniscribe and GDI on windows, CoreText on macOS.
--
-- A provider is whatever table is set here -- see `wonderland.font.Provider` -- so a test can set one
-- of its own rather than needing a font file.
local texter = require("texter")

--- Whether some bytes look like a font, by their signature: a ttf, an otf, a collection or a dfont.
---@param content string
local function looksLikeAFont(content)
	local magic = content:sub(1, 4)

	return magic == "\0\1\0\0" or magic == "OTTO" or magic == "true" or magic == "ttcf"
end

--- What reads fonts, in the shape this library asks for one.
---
--- A face is asked five questions by the atlas that packs it: whether it draws a character, how tall
--- its lines are, how far the pen moves for one, what its ink is, and whether it can give that ink
--- back. `shape` and `ink` are for drawing a line as glyphs rather than characters, and a provider
--- may have neither: what cannot shape is measured a character at a time.
--- What reads fonts, in texter's provider shape: its own provider is what is installed by default,
--- and a test can install one of its own.
---@alias wonderland.font.Provider texter.Provider

--- A face: a font file read, as the atlas asks for one. texter's face is what the providers
--- return; a scanned face carries the naming the registry found beside it.
---@interface wonderland.font.Face: texter.Face
---@field path string
---@field index number
---@field family string?
---@field style string?
---@field weight number?
---@field italic boolean?
---@field subfamily string?
---@field em (fun(self: wonderland.font.Face, pixelHeight: number): number)? # How large the letters of a line this tall are
---@field shape (fun(self: wonderland.font.Face, text: string, pixelHeight: number): wonderland.font.Shaped?)?

--- The ink of one glyph, as texter hands it over.
---@alias wonderland.font.Ink texter.Ink

--- A line of text, shaped: texter's line, in the order it is drawn.
---@alias wonderland.font.Shaped texter.Line

--- One glyph of a shaped line.
---@alias wonderland.font.ShapedGlyph texter.Glyph

--- What a reader answers, which is `texter`'s where nothing else has been set.
---@type wonderland.font.Provider?
local provider = texter.provider

-- Which reader handed each face out, held weakly. A face from a reader that is not in place now --
-- a test's own, or one of a reader since replaced -- is one nothing here shapes.
---@type table<wonderland.font.Face, wonderland.font.Provider>
local opened = setmetatable({}, { __mode = "k" })

local reader = {}

--- What reads font files now.
---@return wonderland.font.Provider?
function reader.get()
	return provider
end

--- Makes something else the reader of font files, for every font read from then on.
---@param replacement wonderland.font.Provider?
function reader.set(replacement)
	provider = replacement
end

--- Whether this machine has what text is read with, and what a machine without it says instead.
---@return boolean
function reader.available()
	return texter.available()
end

--- Whether a line of text can be shaped through this face. It is a face this reader handed out and
--- the provider still in place that opened it; anything else is measured a character at a time.
---@param face wonderland.font.Face
---@return boolean
function reader.shapes(face)
	local current = provider

	return current ~= nil and current.shape ~= nil and opened[face] == current
end

--- A line of text, shaped. The text is the whole of what one face draws of it: `wonderland.font.Font`
--- cuts a line into those pieces and shapes each with the face that draws it.
---@param face wonderland.font.Face
---@param text string
---@param pixelHeight number
---@return wonderland.font.Shaped?
function reader.shape(face, text, pixelHeight)
	local current = assert(provider, texter.why())

	assert(current.shape ~= nil, "This reader does not shape text: measure it a character at a time")

	return current.shape(face, text, pixelHeight)
end

--- The ink of one glyph of a font, at a size, asked for at a fractional position: `offset` is how
--- far past the pen's pixel the glyph's origin sits, from nought to one. A reader that cannot draw
--- one there answers with the ink at the pixel itself, which is what `reader.subpixel` says.
---@param face wonderland.font.Face
---@param glyph number
---@param pixelHeight number
---@param offset number?
---@return wonderland.font.Ink?
function reader.ink(face, glyph, pixelHeight, offset)
	local current = assert(provider, texter.why())

	return current.ink(face, glyph, pixelHeight, offset ~= nil and { offset = offset } or nil)
end

--- Whether the ink of a glyph is drawn at the fraction of a pixel it is asked for. A reader that
--- draws a glyph at the pixel it sits on leaves it to the sampler, which spreads it over two of
--- them: one letter crisp and the next soft. Where a reader can, the atlas keeps a copy of a glyph
--- for each of a few fractions of a pixel and a line picks the one its pen is nearest.
---@return boolean
function reader.subpixel()
	local current = provider

	return current ~= nil and current.subpixel == true
end

--- What is missing, where something is.
---@return string?
function reader.why()
	return texter.why()
end

--- A face, from a font file. `opts.weight` sets a variable font's weight axis, where the provider
--- can: one file that holds every weight is how a phone ships its system font.
---@param path string
---@param index number?
---@return wonderland.font.Face? face
---@return string? err
function reader.open(path, index)
	local current = assert(provider, texter.why())

	local face, err = current.open(path, index)

	if face ~= nil then
		opened[face] = current
	end

	return face, err
end

--- A face, from the bytes of a font rather than from a path. The bytes are handed to the provider
--- as they are, so no file is made: a bundled face stays bundled in a compiled executable.
---@param content string
---@param index number?
---@return wonderland.font.Face? face
---@return string? err
function reader.openBytes(content, index)
	local current = assert(provider, texter.why())

	local openBytes = current.openBytes

	if openBytes == nil then
		return nil, "This reader cannot read a font from bytes"
	end

	local face, err = openBytes(content, index)

	if face ~= nil then
		opened[face] = provider
	end

	return face, err
end

--- Whether some bytes look like a font this can be opened from.
---@param content string
---@return boolean
function reader.isValid(content)
	return looksLikeAFont(content)
end

return reader
