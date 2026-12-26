-- The fonts of the machine in a web app: a page cannot read them, but its browser draws with them.
--
-- This is the last face of every chain there. It draws the characters that no font the app brought
-- has, one at a time: a script whose letters change with the ones beside them needs a font.
local ffi = require("ffi")
local utf8 = require("wonderland.font.utf8")
-- The host brings this module: it is no package.
local HOST = "web"
local web = require(HOST) --[[@as web.lib*]]

ffi.cdef [[
	typedef struct {
		double advance;
		int left, top, width, height; /* From the pen on the baseline to the corner. */
		int isColour;                 /* Pixels are BGRA with alpha multiplied in, or one byte of coverage. */
		uint32_t pixels;
	} wonderland_browser_glyph;
]]
pcall(ffi.cdef, "void free(void *);")

-- Text as the browser draws it. The pixels are the caller's to free.
local drawGlyph = web.define([==[(() => {
	let context;
	return (text, size, weight, offset, out) => {
		const c = context ??= new OffscreenCanvas(64, 64).getContext("2d", { willReadFrequently: true });
		const set = () => { c.font = `${weight} ${size}px system-ui, sans-serif`; c.fillStyle = "#fff"; };
		set();
		const m = c.measureText(text), left = Math.floor(offset - m.actualBoundingBoxLeft) - 1, top = -Math.ceil(m.actualBoundingBoxAscent) - 1;
		const width = Math.ceil(offset + m.actualBoundingBoxRight) + 1 - left, height = Math.ceil(m.actualBoundingBoxDescent) + 1 - top;
		memory.f64[out >> 3] = m.width;
		memory.i32.set([left, top, 0, 0, 0, 0], (out + 8) >> 2);
		if (m.actualBoundingBoxRight + m.actualBoundingBoxLeft <= 0 || width > 2048 || height > 2048) return;
		const canvas = c.canvas;
		if (canvas.width < width || canvas.height < height) {
			canvas.width = Math.max(canvas.width, width);
			canvas.height = Math.max(canvas.height, height);
			set();
		}
		c.clearRect(0, 0, width, height);
		c.fillText(text, offset - left, -top);
		const from = c.getImageData(0, 0, width, height).data, n = width * height;
		// It is drawn in white, so any other colour is its own. A few letters have none left to speak of.
		let isColour = false;
		for (let i = 0; i < n && !isColour; i++) isColour = from[i * 4 + 3] > 64 && Math.min(from[i * 4], from[i * 4 + 1], from[i * 4 + 2]) < 192;
		const pixels = memory.alloc(isColour ? n * 4 : n), u8 = memory.u8;
		for (let i = 0; i < n; i++) {
			const alpha = from[i * 4 + 3];
			if (!isColour) u8[pixels + i] = alpha;
			else for (let k = 0; k < 4; k++) u8[pixels + i * 4 + k] = k == 3 ? alpha : from[i * 4 + 2 - k] * alpha / 255;
		}
		memory.i32.set([width, height, isColour, pixels], (out + 16) >> 2);
	};
})()]==], { "string", "double", "int", "double", "pointer" }, "void")

local C = ffi.C

-- How large the letters of a line are, as a part of its height. Every face is grown until its letters
-- are the size of the first one's, so any does that is not above theirs.
local EM = 0.7

--- What an atlas asks of a face, without what belongs to a file.
---@class wonderland.font.BrowserFace
---@field browserWeight number
local Face = {}
Face.__index = Face

local glyph = ffi.new("wonderland_browser_glyph")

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
	drawGlyph(utf8.char(codepoint), pixelHeight * EM, self.browserWeight, offset, glyph)
end

---@param codepoint number
---@param pixelHeight number
---@return number
function Face:advance(codepoint, pixelHeight)
	self:draw(codepoint, pixelHeight, 0)
	C.free(ffi.cast("void*", glyph.pixels))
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

--- The face of a weight.
---@param weight number
---@return wonderland.font.Face
function browser.face(weight)
	return setmetatable({ browserWeight = weight }, Face) --[[@as wonderland.font.Face]]
end

return browser
