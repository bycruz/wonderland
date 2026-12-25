-- The fonts of the machine in a web app: a page cannot read them, but its browser draws with them.
--
-- This is the last face of every chain there. It draws the characters that no font the app brought
-- has, one at a time: a script whose letters change with the ones beside them needs a font.
local ffi = require("ffi")
local utf8 = require("wonderland.font.utf8")
-- Declares the functions of the host, which brings this module: it is no package.
local HOST = "web"
require(HOST)

local C = ffi.C
pcall(ffi.cdef, "void free(void *);")

-- How large the letters of a line are, as a part of its height. Every face is grown until its letters
-- are the size of the first one's, so any does that is not above theirs.
local EM = 0.7

--- What an atlas asks of a face, without what belongs to a file.
---@class wonderland.font.BrowserFace
---@field browserWeight number
local Face = {}
Face.__index = Face

local glyph = ffi.new("WebGlyph")

---@param codepoint number
function Face:hasGlyph(codepoint)
	return codepoint > 0x7f
end

---@param pixelHeight number
function Face:em(pixelHeight)
	return pixelHeight * EM
end

---@param pixelHeight number
---@return number ascent
---@return number descent # Below the baseline, so not above nought
function Face:metrics(pixelHeight)
	local ascent = math.floor(pixelHeight * 0.8)
	return ascent, ascent - pixelHeight
end

---@param codepoint number
---@param pixelHeight number
---@param offset number
function Face:draw(codepoint, pixelHeight, offset)
	C.web_glyph(utf8.char(codepoint), pixelHeight * EM, self.browserWeight, offset, glyph)
end

---@param codepoint number
---@param pixelHeight number
---@return number
function Face:advance(codepoint, pixelHeight)
	self:draw(codepoint, pixelHeight, 0)
	C.free(glyph.pixels)
	return glyph.advance
end

---@param codepoint number
---@param pixelHeight number
---@param offset number?
---@return wonderland.font.Ink
function Face:ink(codepoint, pixelHeight, offset)
	self:draw(codepoint, pixelHeight, offset or 0)
	return {
		pixels = ffi.cast("uint8_t*", glyph.pixels),
		width = glyph.width,
		height = glyph.height,
		left = glyph.left,
		top = glyph.top,
		colour = glyph.isColour ~= 0
	}
end

---@param ink wonderland.font.Ink
function Face:freeInk(ink)
	C.free(ink.pixels)
end

local browser = {}

--- The face of a weight, where the host the app was built with has it.
---@param weight number
---@return wonderland.font.Face?
function browser.face(weight)
	if not pcall(function() return C.web_glyph end) then return nil end
	return setmetatable({ browserWeight = weight }, Face) --[[@as wonderland.font.Face]]
end

return browser
