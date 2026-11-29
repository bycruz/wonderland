-- What an element looks like and how it lays out, written as calls.
--
--   local card = sty():bg("#262b38"):pad(12):row()
--
-- A style is a value: fill one in once and hand the same one to every element that
-- should look the same.
--
--   div():style(card)
--
-- The calls live on a builder that fills in a plain table, and it is that table the
-- element is handed to the style arena. So a style is read by field (`style.bg`) and
-- nothing read from it can ever come back as a function, which is what a call reachable
-- as a field would do. The calls themselves are one lowercase word each.
--
-- What an element actually holds is a number: the slot the style occupies in one array.
-- A style is interned, so two styles that say the same thing are one slot -- a screen
-- that rebuilds an identical style every repaint adds nothing, and "is this the same
-- style" is a comparison of two numbers.
local bit = require("bit")
local ffi = require("ffi")

ffi.cdef [[
	// Under ffi.C because LuaJIT only knows the symbols it has been told about: this is
	// how two styles are compared, and how a whole frame is.
	int memcmp(const void *a, const void *b, size_t n);

	// A style, as the arena holds it. It is the same fields the layout reads, in the
	// arithmetic it works in: a colour and the part of a texture are what the gpu is given, so they
	// are kept the way it is given them -- a byte a channel, a 65535th a corner -- and a size or a
	// share of one is a double, because a fraction in a float32 is not the fraction: 0.7 becomes
	// 0.69999999, which is 1.4e-5 of a 1200 pixel screen and enough to round a position wrong.
	typedef struct {
		double wantWidth, wantHeight;
		uint8_t bgR, bgG, bgB, bgA;      // what it is painted with, a byte a channel
		uint8_t borderR, borderG, borderB, borderA;
		uint16_t u0, v0, u1, v1;         // and the part of its texture to use, of 65535
		int32_t gap, zIndex;
		int32_t paddingTop, paddingRight, paddingBottom, paddingLeft;
		int32_t marginTop, marginRight, marginBottom, marginLeft;
		int32_t top, left, right, bottom;
		int32_t borderTop, borderRight, borderBottom, borderLeft;
		uint8_t fgR, fgG, fgB, fgA;   // the colour text inside it is drawn in, a byte a channel
		uint32_t texture, font;
		float bright;     // a multiplier on the colours, 1.0 for not one
		float radius;     // how round the corners are, in pixels, 0 for square ones
		float blur;       // how far what it draws is spread, in pixels, 0 for not at all
		int32_t shadowX, shadowY;  // where its shadow sits, and how far it fades out
		int32_t shadowBlur;
		uint8_t shadowR, shadowG, shadowB, shadowA;  // and what colour it is, 0 alpha for none
		uint32_t flags;   // which of the fields that have no neutral value were set
		uint8_t widthUnit, heightUnit, direction, align, justify, position, visible, paint;

		// How text in the element is drawn, which is not a thing painted on the box but a thing
		// its contents inherit: the family is a handle into the table of family names, and a size,
		// a weight or a slant of nought is one the element above it says rather than none.
		uint32_t fontFamily;
		float fontSize;
		uint32_t fontWeight;
		uint8_t fontItalic, ellipsis;

		// Everything above is what a node is made of, in the order a node holds it, so a node
		// copies a style into itself in one go. Everything below is only ever looked at when a
		// box scrolls, which is why it is kept out of that copy -- and out of the nodes.
		int32_t barWidth, barLeast;
		uint8_t barR, barG, barB, barA;
	} wl_style;
]]

local style = {}

-- How a size is read: pixels, a share of what the parent has, or whatever is left over.
-- A style that names no size is a share of one, which is what makes a box fill what it
-- was given without saying so.
---@type integer
style.ABS = 1
---@type integer
style.REL = 2
---@type integer
style.AUTO = 3

-- What a style named, one bit each. A style that is used *instead of* another -- an element's
-- hover or active style -- only changes the fields it names; everything else is what the style
-- it stood in for says. Without this a hover style would have to say everything again, size and
-- padding included, and one that only named a background would take the whole screen.
---@type table<string, integer>
local P = {
	width = 1 << 0,
	height = 1 << 1,
	gap = 1 << 2,
	z = 1 << 3,
	padding = 1 << 4,
	margin = 1 << 5,
	offset = 1 << 6,
	border = 1 << 7,
	bg = 1 << 8,
	fg = 1 << 9,
	texture = 1 << 10,
	font = 1 << 11,
	direction = 1 << 12,
	align = 1 << 13,
	justify = 1 << 14,
	position = 1 << 15,
	visible = 1 << 16,
	bright = 1 << 17,
	bar = 1 << 18,
	radius = 1 << 19,
	shadow = 1 << 20,
	fontFamily = 1 << 22,
	fontSize = 1 << 23,
	fontWeight = 1 << 24,
	fontItalic = 1 << 25,
	ellipsis = 1 << 26,
	blur = 1 << 27,
}

style.PRESENT = P

-- What a style that named no width or height says, and what it is painted with. It shares the
-- word the bits above are in, so it is the one after them.
local PAINT = 1 << 21

--- One style, as the arena holds it: the fields the layout reads. The language server
--- cannot see an ffi.cdef, so they are spelled out here, which is the only way to get
--- them checked.
---@class wonderland.StyleSlot: ffi.cdata*
---@field wantWidth number
---@field wantHeight number
---@field bgR number
---@field bgG number
---@field bgB number
---@field bgA number
---@field borderR number
---@field borderG number
---@field borderB number
---@field borderA number
---@field u0 number
---@field v0 number
---@field u1 number
---@field v1 number
---@field gap number
---@field zIndex number
---@field paddingTop number
---@field paddingRight number
---@field paddingBottom number
---@field paddingLeft number
---@field marginTop number
---@field marginRight number
---@field marginBottom number
---@field marginLeft number
---@field top number
---@field left number
---@field right number
---@field bottom number
---@field borderTop number
---@field borderRight number
---@field borderBottom number
---@field borderLeft number
---@field fgR number
---@field fgG number
---@field fgB number
---@field fgA number
---@field texture number
---@field font number
---@field barWidth number
---@field barLeast number
---@field barR number
---@field barG number
---@field barB number
---@field barA number
---@field bright number
---@field radius number
---@field blur number
---@field shadowX number
---@field shadowY number
---@field shadowBlur number
---@field fontFamily number
---@field fontSize number
---@field fontWeight number
---@field fontItalic number
---@field ellipsis number
---@field shadowR number
---@field shadowG number
---@field shadowB number
---@field shadowA number
---@field flags number
---@field widthUnit number
---@field heightUnit number
---@field direction number
---@field align number
---@field justify number
---@field position number
---@field visible number
---@field paint number

---@alias wonderland.Color { r: number, g: number, b: number, a: number }

--- A size as an element writes it: a plain number of pixels is taken as absolute.
---@alias ScaleUnitInput number | { abs: number } | { rel: number } | "auto"
---@alias Direction "row" | "column"
---@alias Alignment "start" | "center" | "end"
---@alias Justify "start" | "center" | "end" | "space-between" | "space-around"
---@alias Visibility "visible" | "none"
--- The part of a texture a box is drawn with, from its top left corner to its bottom right one:
--- the whole of it unless something -- a glyph in an atlas, a frame of a gif -- is less than that.
---@alias wonderland.UV { u0: number, v0: number, u1: number, v1: number }
--- A shadow drawn behind a box: offset from it, blurred by how far its edge fades, in pixels.
---@class wonderland.Shadow
---@field x number
---@field y number
---@field blur number
---@field color wonderland.Color

---@alias Padding { top: number?, bottom: number?, left: number?, right: number? }
---@alias Margin { top: number?, bottom: number?, left: number?, right: number? }
---@alias BorderStyle "solid" | "dashed" | "dotted" | "none"
---@alias Border { width: number?, style: BorderStyle?, color: wonderland.Color? }
---@alias Borders { top: Border?, bottom: Border?, left: Border?, right: Border? }

--- How an element is laid out, as the layout reads it. Every field is optional: the
--- element says what it wants and the solver fills in the rest.
---@class wonderland.LayoutStyle
---@field width ScaleUnitInput?
---@field height ScaleUnitInput?
---@field gap number?
---@field direction Direction?
---@field align Alignment?
---@field justify Justify?
---@field padding Padding?
---@field margin Margin?
---@field border Borders?
---@field zIndex number?
---@field visibility Visibility?
---@field top number?
---@field left number?
---@field right number?
---@field bottom number?
---@field position "relative" | "static"?

--- The style of an element: what it looks like and how it lays out, as plain fields.
---@class wonderland.VisualStyle
---@field bg wonderland.Color?
---@field bright number? # A multiplier on the colours: 1.0 as they are, 0 black
---@field radius number? # How round the corners of the box are, in pixels
---@field blur number? # How far what the element draws is spread, in pixels, as `:blur` names it
---@field shadow wonderland.Shadow? # A shadow behind the box
---@field bar { width: number, least: number, color: wonderland.Color }? # A scroll bar
---@field bgImage Texture?
---@field bgImageUV wonderland.UV?
---@field fg wonderland.Color?
---@field font Font? # An uploaded font, for an app that wired one up itself
---@field fontFamily string? # The family text is drawn in: a name this machine resolves, or a file
---@field fontSize number? # How tall text is drawn, in pixels: what `:text` names
---@field fontWeight number? # 100 to 900, as a stylesheet counts it
---@field fontItalic boolean?
---@field ellipsis boolean? # Whether text too wide for its box is cut, with an ellipsis where it was

--- One table carries both, and that is what an element holds.
---@class wonderland.Style: wonderland.VisualStyle, wonderland.LayoutStyle

--- What the calls are made on, and what it fills in. The calls are declared here as
--- fields because that is the only way a language server sees them: they are not on the
--- style itself, which is what keeps a style readable by field.
---@class wonderland.StyleBuilder
---@field values wonderland.Style
---@field version number # Bumped by every call that fills a field in
---@field slot number # What this style interned to, and
---@field slotVersion number # the version it was interned at
---@field w fun(self: wonderland.StyleBuilder, value: ScaleUnitInput): wonderland.StyleBuilder
---@field h fun(self: wonderland.StyleBuilder, value: ScaleUnitInput): wonderland.StyleBuilder
---@field wrel fun(self: wonderland.StyleBuilder, fraction: number): wonderland.StyleBuilder
---@field hrel fun(self: wonderland.StyleBuilder, fraction: number): wonderland.StyleBuilder
---@field size fun(self: wonderland.StyleBuilder, width: ScaleUnitInput, height: ScaleUnitInput): wonderland.StyleBuilder
---@field fill fun(self: wonderland.StyleBuilder): wonderland.StyleBuilder
---@field flex fun(self: wonderland.StyleBuilder, value: Direction): wonderland.StyleBuilder
---@field row fun(self: wonderland.StyleBuilder): wonderland.StyleBuilder
---@field column fun(self: wonderland.StyleBuilder): wonderland.StyleBuilder
---@field gap fun(self: wonderland.StyleBuilder, value: number): wonderland.StyleBuilder
---@field align fun(self: wonderland.StyleBuilder, value: Alignment): wonderland.StyleBuilder
---@field justify fun(self: wonderland.StyleBuilder, value: Justify): wonderland.StyleBuilder
---@field pad fun(self: wonderland.StyleBuilder, all: number, second: number?, third: number?, fourth: number?): wonderland.StyleBuilder
---@field margin fun(self: wonderland.StyleBuilder, all: number, second: number?, third: number?, fourth: number?): wonderland.StyleBuilder
---@field border fun(self: wonderland.StyleBuilder, width: number, color: string | wonderland.Color): wonderland.StyleBuilder
---@field z fun(self: wonderland.StyleBuilder, value: number): wonderland.StyleBuilder
---@field hidden fun(self: wonderland.StyleBuilder): wonderland.StyleBuilder
---@field offset fun(self: wonderland.StyleBuilder, x: number, y: number): wonderland.StyleBuilder
---@field bg fun(self: wonderland.StyleBuilder, color: string | wonderland.Color): wonderland.StyleBuilder
---@field fg fun(self: wonderland.StyleBuilder, color: string | wonderland.Color): wonderland.StyleBuilder
---@field font fun(self: wonderland.StyleBuilder, name: string | Font, opts: { weight: number | string?, italic: boolean? }?): wonderland.StyleBuilder
---@field weight fun(self: wonderland.StyleBuilder, value: number | string?): wonderland.StyleBuilder
---@field italic fun(self: wonderland.StyleBuilder, value: boolean?): wonderland.StyleBuilder
---@field text fun(self: wonderland.StyleBuilder, value: string | number): wonderland.StyleBuilder
---@field ellipsis fun(self: wonderland.StyleBuilder): wonderland.StyleBuilder
---@field image fun(self: wonderland.StyleBuilder, texture: Texture, uv: wonderland.UV?): wonderland.StyleBuilder
---@field bright fun(self: wonderland.StyleBuilder, value: number): wonderland.StyleBuilder
---@field radius fun(self: wonderland.StyleBuilder, value: number): wonderland.StyleBuilder
---@field blur fun(self: wonderland.StyleBuilder, value: number | string?): wonderland.StyleBuilder
---@field shadow fun(self: wonderland.StyleBuilder, x: number, y: number, blur: number, color: string | wonderland.Color?): wonderland.StyleBuilder
---@field bar fun(self: wonderland.StyleBuilder, width: number, least: number, color: string | wonderland.Color): wonderland.StyleBuilder
local methods = {}
methods.__index = methods

-- Asked for a colour by name, these are handed out as they are, so naming one costs
-- nothing and two styles that name the same one share it.
---@type table<string, wonderland.Color>
local NAMED = {
	white = { r = 1.0, g = 1.0, b = 1.0, a = 1.0 },
	black = { r = 0.0, g = 0.0, b = 0.0, a = 1.0 },
	red = { r = 1.0, g = 0.0, b = 0.0, a = 1.0 },
	green = { r = 0.0, g = 1.0, b = 0.0, a = 1.0 },
	blue = { r = 0.0, g = 0.0, b = 1.0, a = 1.0 },
	yellow = { r = 1.0, g = 1.0, b = 0.0, a = 1.0 },
	grey = { r = 0.5, g = 0.5, b = 0.5, a = 1.0 },
	gray = { r = 0.5, g = 0.5, b = 0.5, a = 1.0 },
	clear = { r = 0.0, g = 0.0, b = 0.0, a = 0.0 },
}

-- A colour parsed from a string, by the string: a style is interned once, but a colour string an
-- app writes per frame -- a tint from a theme, a colour that follows a state -- is a parse per
-- frame without this. The tables are the ones `toColor` hands out, so two styles that name the same
-- string name the same table, which is what the named colours above already are.
---@type table<string, wonderland.Color>
local PARSED = {}

--- One channel of `#rrggbb`, as a fraction of one.
---@param hex string
---@param at number
---@return number
local function channel(hex, at)
	return tonumber(hex:sub(at, at + 1), 16) / 255
end

--- A colour is a name, `#rrggbb`, `#rrggbbaa`, or the four channels themselves.
---@param value string | wonderland.Color
local function toColor(value)
	if type(value) ~= "string" then
		---@cast value wonderland.Color
		return value
	end

	local named = NAMED[value]
	if named then
		return named
	end

	local parsed = PARSED[value]
	if parsed then
		return parsed
	end

	local hex = value:match("^#(%x+)$")
	assert(hex and (#hex == 6 or #hex == 8), "Not a colour: " .. value)

	parsed = { r = channel(hex, 1), g = channel(hex, 3), b = channel(hex, 5),
		a = #hex == 8 and channel(hex, 7) or 1.0 }
	PARSED[value] = parsed

	return parsed
end

---@param all number
---@param second number?
---@param third number?
---@param fourth number?
---@return Padding
local function toSides(all, second, third, fourth)
	if second == nil then
		return { top = all, bottom = all, left = all, right = all }
	end

	if third == nil then
		return { top = all, bottom = all, left = second, right = second }
	end

	return { top = all, right = second, bottom = third, left = fourth }
end

-- A colour, and a corner of a picture, as the narrow numbers the gpu is given them as: a byte a
-- channel and a 65535th of a picture. They are narrowed here rather than per node, so that what a
-- node carries, what a style slot carries and what a frame writes are the same numbers -- and a
-- screen of a thousand boxes of one colour is a thousand copies of four bytes rather than of
-- thirty two.
--
-- The clamp is what keeps a colour that is not a fraction of one -- nought to one is what a caller
-- hands over -- from wrapping round to the far end of the byte it is in.
---@param value number
local function toByte(value)
	return math.min(255, math.max(0, math.floor(value * 255 + 0.5)))
end

---@param value number
local function toUnit(value)
	return math.min(65535, math.max(0, math.floor(value * 65535 + 0.5)))
end

-- How far a blur spreads, by the names a stylesheet gives them: the pixels a stylesheet's own
-- `blur-*` classes come to, so a screen written in these is the screen it is written as.
local BLUR_SCALES = {
	none = 0,
	["2xs"] = 2,
	xs = 4,
	sm = 8,
	md = 12,
	lg = 16,
	xl = 24,
	["2xl"] = 40,
	["3xl"] = 64,
}

--- What a blur is said as: one of the names above, or a number of pixels. Naming none is the blur a
--- stylesheet calls no name at all -- eight pixels, which reads as a blur without being a smudge.
---@param value number | string | nil
---@return number
local function toBlur(value)
	if value == nil then
		return BLUR_SCALES.sm
	end

	if type(value) == "string" then
		return BLUR_SCALES[value:lower()] or assert(tonumber(value), "Not a blur: " .. value)
	end

	assert(type(value) == "number", "Not a blur: " .. tostring(value))

	return value
end

---@return wonderland.StyleBuilder
function style.new()
	return setmetatable({ values = {}, version = 0, slot = 0, slotVersion = -1 }, methods)
end

---@param value ScaleUnitInput
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:w(value)
	self.values.width = value
	self.version = self.version + 1
	return self
end

---@param value ScaleUnitInput
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:h(value)
	self.values.height = value
	self.version = self.version + 1
	return self
end

--- A share of the space the parent has, rather than pixels.
---@param fraction number
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:wrel(fraction)
	self.values.width = { rel = fraction }
	self.version = self.version + 1
	return self
end

---@param fraction number
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:hrel(fraction)
	self.values.height = { rel = fraction }
	self.version = self.version + 1
	return self
end

---@param width ScaleUnitInput
---@param height ScaleUnitInput
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:size(width, height)
	self.values.width = width
	self.values.height = height
	self.version = self.version + 1
	return self
end

--- Take all of the space there is, which is the usual thing for a screen.
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:fill()
	self.values.width = { rel = 1.0 }
	self.values.height = { rel = 1.0 }
	self.version = self.version + 1
	return self
end

---@param value Direction
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:flex(value)
	self.values.direction = value
	self.version = self.version + 1
	return self
end

---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:row()
	self.values.direction = "row"
	self.version = self.version + 1
	return self
end

---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:column()
	self.values.direction = "column"
	self.version = self.version + 1
	return self
end

---@param value number
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:gap(value)
	self.values.gap = value
	self.version = self.version + 1
	return self
end

--- Across the axis the children are laid out on.
---@param value Alignment
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:align(value)
	self.values.align = value
	self.version = self.version + 1
	return self
end

--- Along the axis the children are laid out on.
---@param value Justify
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:justify(value)
	self.values.justify = value
	self.version = self.version + 1
	return self
end

--- One number for every side, two for vertical and horizontal, or all four.
---@param all number
---@param second number?
---@param third number?
---@param fourth number?
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:pad(all, second, third, fourth)
	self.values.padding = toSides(all, second, third, fourth)
	self.version = self.version + 1
	return self
end

---@param all number
---@param second number?
---@param third number?
---@param fourth number?
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:margin(all, second, third, fourth)
	self.values.margin = toSides(all, second, third, fourth)
	self.version = self.version + 1
	return self
end

--- A line on every side. The engine takes a table per side, which is still there for a
--- screen that wants one side of one box to differ.
---@param width number
---@param color string | wonderland.Color
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:border(width, color)
	local line = { width = width, style = "solid", color = toColor(color) }

	self.values.border = { top = line, bottom = line, left = line, right = line }
	self.version = self.version + 1
	return self
end

---@param value number
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:z(value)
	self.values.zIndex = value
	self.version = self.version + 1
	return self
end

--- Laid out, but not drawn.
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:hidden()
	self.values.visibility = "none"
	self.version = self.version + 1
	return self
end

--- Placed by hand, offset from where the layout would have put it, without taking up
--- room in it.
---@param x number
---@param y number
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:offset(x, y)
	self.values.position = "relative"
	self.values.left = x
	self.values.top = y
	self.version = self.version + 1
	return self
end

---@param color string | wonderland.Color
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:bg(color)
	self.values.bg = toColor(color)
	self.version = self.version + 1
	return self
end

---@param color string | wonderland.Color
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:fg(color)
	self.values.fg = toColor(color)
	self.version = self.version + 1
	return self
end

--- The colours an element is drawn with, lit differently: 1.0 is as they are, above is
--- brighter, below is darker, and 0 is black. It is what a hover or active style usually wants --
--- the colours it already has, glowing or pressed -- rather than a second set of them that has to
--- be kept in step with the first.
---@param value number
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:bright(value)
	self.values.bright = value
	self.version = self.version + 1
	return self
end

--- How round the corners of the box are, in pixels: 0 or nothing at all is square corners, and
--- a radius taller than the box it is asked for is drawn as a box that is round all the way
--- down its short side. The corners are cut in the shader rather than drawn as their own
--- geometry, so a round box is one quad and its edge is as smooth as the rest of the screen.
---@param value number
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:radius(value)
	self.values.radius = value
	self.version = self.version + 1
	return self
end

--- How far what the element draws is spread, in pixels: a box whose edge fades out into what is
--- behind it, a picture whose pixels are mixed with the ones beside them, and text gone soft.
---
---   sty():blur("xl")     -- twenty four pixels
---   sty():blur(3)
---   sty():blur("none")   -- and none at all, for an element inside a blurred one
---
--- The names are the ones a stylesheet's `blur-*` classes use -- `2xs`, `xs`, `sm`, `md`, `lg`,
--- `xl`, `2xl`, `3xl`, for two pixels up to sixty four -- and a call that names none is `sm`, which
--- is eight. A blur this wide is what a stylesheet calls its own blur with no name after it.
---
--- It costs what it is asked for and nothing else: an element that names no blur is drawn exactly as
--- it was, and one that does has its edge faded over the blur and, where there is a picture or a
--- line of text in it, a dozen samples of that picture taken per pixel rather than one. It is a
--- thing the element *does* rather than a thing it has, so everything inside it is spread by it too
--- -- what a filter does to what it is put on in a stylesheet -- and an element that wants out of
--- one says `:blur("none")`.
---
--- A letter is a picture of its own rather than part of one picture of the line, so a blurred line
--- is every letter of it spread on its own: the text of one goes soft and faint, which is what a
--- large blur leaves of text in a stylesheet too, but it does not run into the letters beside it.
---@param value number | string?
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:blur(value)
	self.values.blur = toBlur(value)
	self.version = self.version + 1
	return self
end

--- A shadow behind the box: where it sits, how far it fades out, and what colour it is. The
--- offset is in pixels, and positive goes down and right, the way the box's own `offset`
--- does. `blur` is how far the edge of it fades -- nought is a shadow with a hard edge -- and
--- the colour is anything a background takes, black at about half alpha if none is named.
---@param x number
---@param y number
---@param blur number
---@param color string | wonderland.Color?
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:shadow(x, y, blur, color)
	self.values.shadow = { x = x, y = y, blur = blur, color = toColor(color or "#00000066") }
	self.version = self.version + 1
	return self
end

--- A scroll bar for a box that scrolls, written down the right hand side of it and only drawn
--- when there is something to scroll. Its width is the strip it takes -- which the content gives
--- up, so nothing is drawn under it -- and the least height is how small the thumb may get, so a
--- list of a thousand lines still shows something to drag. The bar is drawn in the colour it is
--- given, and the track behind it in the same colour made fainter.
---@param width number
---@param least number # The least height a thumb of it is, in pixels
---@param color string | wonderland.Color
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:bar(width, least, color)
	self.values.bar = { width = width, least = least, color = toColor(color) }
	self.version = self.version + 1
	return self
end

-- The names a size is asked for by, and what they come to in pixels. The numbers are the ones a
-- stylesheet is written in, so a screen whose text is named this way is the same screen whatever
-- the sizes are, and one size is changed in one place.
local TEXT_SCALES = {
	xs = 12,
	sm = 14,
	base = 16,
	lg = 18,
	xl = 20,
	["2xl"] = 24,
	["3xl"] = 30,
	["4xl"] = 36,
	["5xl"] = 48,
	["6xl"] = 60,
}

local FONT_WEIGHTS = {
	thin = 100,
	extralight = 200,
	light = 300,
	regular = 400,
	normal = 400,
	medium = 500,
	semibold = 600,
	bold = 700,
	extrabold = 800,
	black = 900,
}

--- What a weight is said as: one of the names above -- the ones a stylesheet is written in -- or the
--- number itself. Naming none is bold, which is the weight text is usually made heavy at.
---@param value number | string | nil
---@return number
local function toWeight(value)
	if value == nil then
		return FONT_WEIGHTS.bold
	end

	if type(value) == "string" then
		return FONT_WEIGHTS[value:lower()] or assert(tonumber(value), "Not a font weight: " .. value)
	end

	assert(type(value) == "number", "Not a font weight: " .. tostring(value))

	return value
end

--- The family text inside this element is drawn in, and how that family is drawn.
---
---   sty():font("Inter")
---   sty():font("Inter", { weight = "semibold", italic = true })
---   sty():font("assets/Brand.ttf")
---   sty():font(wonderland.embedFont("brand-icons", iconBytes))
---
--- A name this machine does not have is drawn in the machine's own sans rather than in nothing:
--- see `wonderland.font.Registry`, which is what knows the names, and `wonderland.FontSpec`. A name
--- given to `wonderland.embedFont` is read from its bytes before the machine is asked.
--- What it changes is one thing about the text inside the element: the size, the weight and the
--- slant stay what the nearest element above it that named them said. The weight and the slant are
--- also calls of their own -- `:weight` and `:italic` -- for a style that says nothing about a
--- family: a line made bold in the family it was already in is the common case.
---@param name string | Font
---@param opts { weight: number | string?, italic: boolean? }?
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:font(name, opts)
	if type(name) == "number" then
		self.values.font = name
	else
		self.values.fontFamily = name
	end

	if opts ~= nil then
		local weight = opts.weight

		if weight ~= nil then
			self.values.fontWeight = toWeight(weight)
		end

		if opts.italic ~= nil then
			self.values.fontItalic = opts.italic
		end
	end

	self.version = self.version + 1
	return self
end

--- How heavy the text inside this element is drawn: a name off the same list a stylesheet uses --
--- thin, extraLight, light, normal, medium, semiBold, bold, extraBold, black -- or the number itself.
---
---   sty():weight()
---   sty():weight("semibold")
---   sty():weight(600)
---
--- It is a call of its own rather than an option of `:font` because the two are two things: a family
--- is often named after a weight that is not the one it is drawn at, so a family and a weight cannot
--- be told apart in one argument. What it changes is the weight alone, which is inherited like the
--- family and the size: naming it makes a line heavier without saying which family it is in.
---@param value number | string?
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:weight(value)
	self.values.fontWeight = toWeight(value)
	self.version = self.version + 1
	return self
end

--- Text inside this element is set on a slant, which is a face the family it is drawn in is asked
--- for: a family with an italic face is drawn in that one, and a family with none at all is drawn
--- upright, since a slant is a face rather than something done to one. `:italic(false)` is how an
--- element inside a slanted one is set upright again.
---@param value boolean?
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:italic(value)
	self.values.fontItalic = value ?? true
	self.version = self.version + 1
	return self
end

--- How tall text inside this element is drawn: a name from the scale -- xs, sm, base, lg, xl, 2xl
--- and up -- or a number of pixels.
---
---   sty():text("lg")
---   sty():text(22)
---@param value string | number
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:text(value)
	local size = value

	if type(value) == "string" then
		size = TEXT_SCALES[value:lower()]
		assert(size ~= nil, "Not a text scale: " .. value)
	end

	self.values.fontSize = size
	self.version = self.version + 1
	return self
end

--- Text too wide for the box it is in is cut, with an ellipsis where it was cut, rather than
--- drawn past the box or squashed into it: what a title in a list of them is.
---
--- What it is cut to is the width the box came out, so it is the layout's answer rather than the
--- style's -- see `wonderland.plugin.Layout`, which measures the line again for a box it fills.
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:ellipsis()
	self.values.ellipsis = true
	self.version = self.version + 1
	return self
end

--- An uploaded texture across the box, and the part of it to use: what an asset from
--- `wonderland.Assets` hands over, which is the whole of a picture and the part of a layer a
--- frame of a gif is.
---
--- A surface goes here too -- what a shader of the app's own drew, or another renderer built on
--- hood: see `wonderland.plugin.Render:target` and `wonderland.plugin.Render:texture`.
---@param texture Texture|wonderland.Surface
---@param uv wonderland.UV?
---@return wonderland.StyleBuilder
---@param self wonderland.StyleBuilder
function methods:image(texture, uv)
	local imageId = texture --[[@as Texture]]
	if type(texture) == "table" then
		local surface = texture --[[@as wonderland.Surface]]
		imageId = assert(surface.slot, ":image takes a picture by id or a surface: a texture of "
			.. "somebody else's is wrapped before it is shown, with `render:texture`")
	end

	self.values.bgImage = imageId
	self.values.bgImageUV = uv
	self.version = self.version + 1
	return self
end

-- So that a style can say what it is in a debugger.
---@param self wonderland.StyleBuilder
methods.__tostring = function(self)
	local values = self.values

	return string.format("<style %sx%s>", tostring(values.width or "auto"), tostring(values.height or "auto"))
end

-- ────────────────────────────────────────────────────────────────
-- the arena
-- ────────────────────────────────────────────────────────────────

-- Every distinct style lives in one array, and a style *is* the slot it lives in: what
-- an element holds, what the layout reads, and what the frame remembers are all numbers.
--
-- The array is handed out by index rather than by pointer, so it can grow under a screen
-- that is already built: nothing but a slot number is held. The buckets are a plain array
-- of the slots, sized to stay sparse, and a collision is settled by comparing the two
-- styles byte for byte -- which is also the whole of interning, since it is the same
-- comparison that says "this style is already here".
local CAPACITY = 64 -- styles are few, and this grows by being copied
local BUCKETS = 256 -- a power of two, so the hash keeps the bits it needs: see `rehash`

-- How many styles there can be before a screen is told it is making one a frame. What one costs is
-- the struct it is kept in and the room it takes in the table; what a screen of a few hundred
-- elements has is a few dozen of them.
local STYLE_LIMIT = 65536
local arena = ffi.new("wl_style[?]", CAPACITY)
local buckets = ffi.new("uint32_t[?]", BUCKETS)
local slots = 0

-- The styles handed out as references rather than made ones: a slot read out of the array is a
-- reference the collector has to keep, and a repaint reads one per element. Kept, a slot read is
-- a table index, and what is kept is refreshed when the array is copied to a bigger one.
---@type table<number, wonderland.StyleSlot>
local refs = {}

-- What each slot hashed to when it was interned, kept beside it so that growing the table is looking
-- at numbers rather than hashing every style again: see `rehash`.
local hashes = ffi.new("uint32_t[?]", CAPACITY)

-- The struct a style is filled into before it is interned, or found to be there already.
-- Asserted into its type because the language server sees `ffi.new` as plain cdata, and a
-- stack of fields of a struct is what the check is for.
local scratch = ffi.new("wl_style")
---@cast scratch wonderland.StyleSlot

-- The family names styles name. A style is compared as bytes, so what a style holds of a family
-- is a handle into this: two styles that name the same family are the same style, and the name
-- itself is read once, where the text of an element is resolved into a font.
local families, familyNames = {}, {}

---@param name string
---@return number
function style.internFamily(name)
	local known = familyNames[name]

	if known ~= nil then
		return known
	end

	local handle = #families + 1
	families[handle] = name
	familyNames[name] = handle

	return handle
end

---@param handle number
---@return string?
function style.familyAt(handle)
	return families[handle]
end

local SIZE = assert(ffi.sizeof("wl_style"))
local scratchBytes = ffi.cast("const uint8_t *", scratch)

--- A hash of the bytes of one style, so interning costs one pass over it and no allocation: a
--- Lua string key would be one more thing to throw away every repaint. It is written as
--- shifts and adds because a 32 bit multiply is not exact in a double.
---@param bytes ffi.cdata* # const uint8_t *, one style
local function hashBytes(bytes)
	local hash = 2166136261

	for index = 0, SIZE - 1 do
		hash = tonumber(bit.bxor(hash, tonumber(bytes[index]) or 0)) or hash
		hash = tonumber(bit.tobit(bit.lshift(tonumber(hash) or 0, 5) - hash)) or hash
	end

	return tonumber(hash) or 0
end

local function hashScratch()
	return hashBytes(scratchBytes)
end

---@param value ScaleUnitInput
---@return number, number
local function unitOf(value)
	if value == "auto" then
		return assert(style.AUTO), 0
	end

	if type(value) == "number" then
		return assert(style.ABS), value
	end

	if type(value) == "table" then
		---@cast value { abs: number?, rel: number? }
		if value.abs then
			return assert(style.ABS), value.abs
		end

		if value.rel then
			return assert(style.REL), value.rel
		end
	end

	return assert(style.ABS), 0
end

--- Fills the scratch struct from a style's fields. It is written into rather than read
--- where it is used, which is what turns a screen's worth of table lookups and string
--- comparisons into one copy of a struct per element.
---@param fields wonderland.Style
local function fill(fields)
	ffi.fill(scratch, SIZE)

	local flags = 0

	local width = fields.width
	if width ~= nil then
		scratch.widthUnit, scratch.wantWidth = unitOf(width)
		flags = flags + P.width
	else
		scratch.widthUnit, scratch.wantWidth = style.REL, 1.0
	end

	local height = fields.height
	if height ~= nil then
		scratch.heightUnit, scratch.wantHeight = unitOf(height)
		flags = flags + P.height
	else
		scratch.heightUnit, scratch.wantHeight = style.REL, 1.0
	end

	if fields.gap ~= nil then
		scratch.gap = fields.gap
		flags = flags + P.gap
	end

	if fields.zIndex ~= nil then
		scratch.zIndex = fields.zIndex
		flags = flags + P.z
	end

	if fields.direction ~= nil then
		scratch.direction = fields.direction == "column" and 1 or 0
		flags = flags + P.direction
	end

	if fields.align ~= nil then
		scratch.align = fields.align == "center" and 1 or (fields.align == "end" and 2 or 0)
		flags = flags + P.align
	end

	if fields.justify ~= nil then
		scratch.justify = fields.justify == "center" and 1
			or (fields.justify == "end" and 2
				or (fields.justify == "space-between" and 3 or (fields.justify == "space-around" and 4 or 0)))
		flags = flags + P.justify
	end

	if fields.position ~= nil then
		scratch.position = fields.position == "relative" and 1 or 0
		flags = flags + P.position
	end

	-- Always written: a style says nothing about being visible by being visible, which is what
	-- a box with no visibility of its own is. The bit is what says it named it, so a hover
	-- style that says nothing about it leaves the style it stands in for to say.
	scratch.visible = fields.visibility == "none" and 0 or 1

	if fields.visibility ~= nil then
		flags = flags + P.visible
	end

	local padding = fields.padding
	if padding then
		scratch.paddingTop, scratch.paddingRight = padding.top or 0, padding.right or 0
		scratch.paddingBottom, scratch.paddingLeft = padding.bottom or 0, padding.left or 0
		flags = flags + P.padding
	end

	local margin = fields.margin
	if margin then
		scratch.marginTop, scratch.marginRight = margin.top or 0, margin.right or 0
		scratch.marginBottom, scratch.marginLeft = margin.bottom or 0, margin.left or 0
		flags = flags + P.margin
	end

	if fields.top ~= nil or fields.left ~= nil or fields.right ~= nil or fields.bottom ~= nil then
		scratch.top, scratch.left = fields.top or 0, fields.left or 0
		scratch.right, scratch.bottom = fields.right or 0, fields.bottom or 0
		flags = flags + P.offset
	end

	local border = fields.border
	if border then
		flags = flags + P.border
	end

	if border then
		local top = border.top
		if top then
			scratch.borderTop = top.width or 0

			if top.color then
				scratch.borderR, scratch.borderG = toByte(top.color.r), toByte(top.color.g)
				scratch.borderB, scratch.borderA = toByte(top.color.b), toByte(top.color.a)
			end
		end

		scratch.borderRight = border.right and border.right.width or 0
		scratch.borderBottom = border.bottom and border.bottom.width or 0
		scratch.borderLeft = border.left and border.left.width or 0
	end

	local bg = fields.bg
	if bg then
		scratch.bgR, scratch.bgG = toByte(bg.r), toByte(bg.g)
		scratch.bgB, scratch.bgA = toByte(bg.b), toByte(bg.a)
		scratch.paint = 1
		flags = flags + P.bg
	end

	local fg = fields.fg
	if fg then
		flags = flags + P.fg
		scratch.fgR, scratch.fgG = toByte(fg.r), toByte(fg.g)
		scratch.fgB, scratch.fgA = toByte(fg.b), toByte(fg.a)
	end

	local image = fields.bgImage
	if image then
		scratch.texture = image
		scratch.paint = 1
		flags = flags + P.texture

		-- A picture with no colour named over it is drawn as it comes, which is what white
		-- multiplies it by. Written here rather than left for the quad pass to work out from the
		-- numbers, so that a brightness -- a multiplier over the colours a node ends up with --
		-- reaches a picture the way it reaches any other colour, and so that a box that named
		-- black is drawn black rather than taken for a box that named nothing.
		if bg == nil then
			scratch.bgR, scratch.bgG, scratch.bgB, scratch.bgA = 255, 255, 255, 255
		end

		local uv = fields.bgImageUV
		scratch.u0, scratch.v0 = toUnit(uv and uv.u0 or 0), toUnit(uv and uv.v0 or 0)
		scratch.u1, scratch.v1 = toUnit(uv and uv.u1 or 1), toUnit(uv and uv.v1 or 1)
	else
		scratch.u0, scratch.v0, scratch.u1, scratch.v1 = 0, 0, 65535, 65535
	end

	if fields.font ~= nil then
		scratch.font = fields.font
		flags = flags + P.font
	end

	local bar = fields.bar
	if bar then
		local color = assert(bar.color)

		scratch.barWidth, scratch.barLeast = bar.width, bar.least
		scratch.barR, scratch.barG = toByte(color.r), toByte(color.g)
		scratch.barB, scratch.barA = toByte(color.b), toByte(color.a)
		flags = flags + P.bar
	end

	-- A multiplier rather than a colour of its own: a hover style that says this is the element's
	-- own colours, lit differently, and it stays in step with them for nothing.
	scratch.bright = fields.bright or 1.0

	if fields.bright ~= nil then
		flags = flags + P.bright
	end

	-- Named by a style that stands in for another one, a radius is what the box it stands in for
	-- already had, so a hover style that only lights a card up does not square its corners off.
	scratch.radius = fields.radius or 0

	if fields.radius ~= nil then
		flags = flags + P.radius
	end

	-- A style that says nothing about a blur says nothing rather than none: an element inside a
	-- blurred one is spread by the blur it inherits, and one that wants out of it says nought.
	scratch.blur = fields.blur or 0

	if fields.blur ~= nil then
		flags = flags + P.blur
	end

	-- A shadow is behind the box, so it is nothing at all until a style names one: the colour
	-- is rounded to bytes, like a text colour, and its alpha is what says whether there is one.
	local shadow = fields.shadow
	if shadow then
		local color = assert(shadow.color)

		scratch.shadowX, scratch.shadowY, scratch.shadowBlur = shadow.x, shadow.y, shadow.blur
		scratch.shadowR = math.floor(color.r * 255 + 0.5)
		scratch.shadowG = math.floor(color.g * 255 + 0.5)
		scratch.shadowB = math.floor(color.b * 255 + 0.5)
		scratch.shadowA = math.floor(color.a * 255 + 0.5)
		flags = flags + P.shadow
	end

	-- Text is drawn in the family, at the size, at the weight and on the slant the nearest
	-- element above it that named them says: a style that names one of these changes that one
	-- thing about the text inside it, which is what a heading in the middle of a page is.
	if fields.fontFamily ~= nil then
		scratch.fontFamily = style.internFamily(fields.fontFamily)
		flags = flags + P.fontFamily
	end

	if fields.fontSize ~= nil then
		scratch.fontSize = fields.fontSize
		flags = flags + P.fontSize
	end

	if fields.fontWeight ~= nil then
		scratch.fontWeight = fields.fontWeight
		flags = flags + P.fontWeight
	end

	if fields.fontItalic ~= nil then
		scratch.fontItalic = fields.fontItalic and 1 or 0
		flags = flags + P.fontItalic
	end

	if fields.ellipsis ~= nil then
		scratch.ellipsis = fields.ellipsis and 1 or 0
		flags = flags + P.ellipsis
	end

	-- A style with a background is one that paints, whether or not it said anything else: a
	-- box that is drawn transparent is still a box that is drawn.
	if bit.band(flags, P.bg) ~= 0 or bit.band(flags, P.texture) ~= 0 then
		scratch.paint = 1
		flags = flags + PAINT
	end

	scratch.flags = flags
end

---@param count number
local function grow(count)
	local capacity = CAPACITY
	while capacity < count do
		capacity = capacity * 2
	end

	local bigger = ffi.new("wl_style[?]", capacity)
	ffi.copy(bigger, arena, slots * SIZE)
	arena = bigger
	style.arena = arena

	-- The references of the slots already held are the new array's now: a kept one points into the
	-- array it was read from, which nothing reads after this.
	for at = 0, slots - 1 do
		refs[at] = arena[at]
	end

	local moves = ffi.new("uint32_t[?]", capacity)
	ffi.copy(moves, hashes, slots * ffi.sizeof("uint32_t"))
	hashes = moves

	-- Without this the next style past the old capacity copies the whole arena again: every new
	-- style once there are more than the first capacity's worth is a reallocation of all of them.
	CAPACITY = capacity
end

--- More buckets, with every slot put back where it now belongs.
---
--- The table is as wide as it is because a style was meant to be written once and shared: a screen
--- of a few hundred elements has a few dozen of them, and a table of two hundred and fifty six has
--- room for all of them. What fills it is a style built from a value -- a width, a colour, anything
--- that changes -- which is a style that is new every time it is different, and a screen that has
--- drawn a few hundred of those has a table with no room in it at all. A lookup for something the
--- table does not hold then has nowhere to put it, and the probe for a place is one that never ends:
--- the app stops, the cursor stops changing, and nothing is drawn again.
---
--- What each slot hashes to was worked out when it was interned and is kept beside it, so growing
--- the table is looking at the numbers rather than hashing every style over again: a style is a few
--- hundred bytes, and a table that has to hash all of them every time it grows is a table that
--- stutters as it fills.
---@param count number # How many buckets to make room for
local function rehash(count)
	local capacity = BUCKETS

	while capacity < count do
		capacity = capacity * 2
	end

	local wider = ffi.new("uint32_t[?]", capacity)
	local mask = capacity - 1

	for slot = 0, slots - 1 do
		local at = bit.band(hashes[slot], mask)

		while wider[at] ~= 0 do
			at = bit.band(at + 1, mask)
		end

		wider[at] = slot + 1
	end

	buckets, BUCKETS = wider, capacity
end

--- The slot a style is, which is the whole of what an element holds of it. A style that
--- says the same thing as one already interned is that one: the comparison is the two
--- structs, so nothing has to be looked up twice.
---@param fields wonderland.Style
---@return number
local function intern(fields)
	fill(fields)

	-- Room for one more before looking for it: a table three quarters full is a table a slot does not
	-- fit in comfortably, and the probe for a place to put it is the one thing here that can end
	-- nowhere. See `rehash`.
	if slots * 4 >= BUCKETS * 3 then
		rehash(BUCKETS * 2)
	end

	-- And a stop, because the table growing for ever is a screen making a style a frame: a width that
	-- follows a pointer, a colour that follows a clock. Each of them is kept for good, and the number
	-- the message names is the whole of what is wrong with it. What a screen like that wants is the
	-- style written once and drawn with -- see `wonderland.Canvas`, which is what a value that moves
	-- every frame is drawn with.
	if slots >= STYLE_LIMIT then
		error(string.format("Too many styles: %d of them, which is a style a value -- the styles of a "
			.. "screen are written to be shared, and one built from a number that changes is a new one "
			.. "every time it does. Write it once, or draw what changes with a canvas", slots), 2)
	end

	local mask = BUCKETS - 1
	local hash = hashScratch()
	local at = bit.band(hash, mask)

	while true do
		local used = buckets[at]
		if used == 0 then
			local slot = slots
			slots = slots + 1

			if slots > CAPACITY then
				grow(slots)
			end

			ffi.copy(arena[slot], scratch, SIZE)
			hashes[slot] = hash
			buckets[at] = slot + 1
			refs[slot] = arena[slot]

			return slot
		end

		local slot = used - 1
		if ffi.C.memcmp(arena[slot], scratch, SIZE) == 0 then
			return slot
		end

		at = bit.band(at + 1, mask)
	end
end

-- What the layout reads the styles of a screen out of. It is handed over as the array
-- rather than behind a call because a node reads one: a repaint is one array index per
-- element, not one call.
style.arena = arena

-- The same slots, as references: what reads a style per element reads these rather than the array,
-- which makes a reference for a slot each time it is indexed. See `refs`.
style.refs = refs

--- A style, once it is what the arena holds: what an element keeps is the slot, and this
--- is what that slot says. Mostly here for reading a style back in a test.
---@param slot number
---@return wonderland.StyleSlot
function style.at(slot)
	return arena[slot]
end

--- How many styles are held, which is what says whether a screen is writing them to be shared or
--- making one a value: a screen of a few hundred elements has a few dozen, and one that has drawn a
--- few hundred thousand has a style built from a number that changes. See `rehash` and
--- `wonderland.devtools`, which shows this number.
---@return number
function style.count()
	return slots
end

---@param value wonderland.StyleBuilder | wonderland.Style
---@return number # The slot
function style.intern(value)
	if getmetatable(value) == methods then
		-- A style written once and handed to every repaint is interned once: the builder
		-- knows what it last interned, and every call that fills a field in says so.
		local builder = value
		if builder.slotVersion == builder.version then
			return builder.slot
		end

		local slot = intern(builder.values)
		builder.slot, builder.slotVersion = slot, builder.version

		return slot
	end

	--- A table of fields written out by hand is interned as it is, every time: nothing
	--- tracks whether it changed, so nothing may assume it did not.
	---@cast value wonderland.Style
	return intern(value)
end

-- A style that names nothing, which is what an element with no style is read as. It is
-- the first thing interned, so it takes slot zero.
intern({})

return style
