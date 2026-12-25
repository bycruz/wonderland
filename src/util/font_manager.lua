-- The fonts a screen draws with: what a style asks for, and what a machine has.
--
--   local fonts = self.assets.textureManager ... -- see `wonderland.plugin.Render.SharedResources`
--   sty():font("Inter"):text("lg")
--
-- What a style names is a family and a size, and what a screen needs is a face at that size with
-- a picture of its glyphs: this is where the two are put together. A face is read once however
-- many sizes ask for it, an atlas is made per face and size the first time something is drawn in
-- it, and a name that is not on this machine is answered with the machine's own sans rather than
-- with nothing -- see `wonderland.font.Registry`, which is what knows the names.
--
-- The fonts themselves are kept and handed out by number, because a number is what a style can
-- hold: a style is interned as bytes and compared as bytes, so a family name in it is a handle
-- into a table of names rather than a string -- see `wonderland.style`.
local Font = require("wonderland.font.font")
local reader = require("wonderland.font.reader")
local Atlas = require("wonderland.font.atlas")
local Sheets = require("wonderland.font.sheets")
local Registry = require("wonderland.font.registry")
local embedded = require("wonderland.font.embedded")

--- What an app or a style asks for. Everything but the family is what the element above it said
--- where the style says nothing, so an app names a family once and a size where it differs.
---@class wonderland.FontSpec
---@field family string? # A family name, an embedded face's name, or a font file to read instead of one
---@field pixelHeight number? # How tall the font is baked, in pixels
---@field weight number? # As CSS counts it: 100 to 900, 400 for a regular
---@field italic boolean?
---@field characters string? # What is baked when the atlas is made, where an app knows what it draws

--- A font, as a number: 1 based, and 0 is no font at all, which is what an element holds of one
--- it was not given.
---@alias Font number

local DEFAULT_PIXEL_HEIGHT = 16
local DEFAULT_WEIGHT = 400

-- What stands for the fonts a browser draws with in place of a path: see `wonderland.font.browser`.
local BROWSER = "\1browser"

-- How many frames that measured text a font may go without a line measured in it before its
-- pictures are given back. Six hundred builds: long enough that a page a screen returns to keeps its
-- sheets, short enough that a session which asks for a size once does not hold it for the rest of
-- the day. A frame that only repaints is not counted: see `FontManager:flush`. A font
-- asked for again packs what it draws and keeps its place among the fonts, so nothing that holds it
-- by number has to be resolved again.
local UNUSED_FRAMES = 600


-- What fonts a machine has is a question about the machine, not about an app: what one scan finds
-- is kept here and shared by every manager in the process, so that two windows -- or a test that
-- makes a screen an assertion -- do not read the same thousand font files over again.
---@type Registry?
local shared = nil

---@return FontManager.Registry
local function registryOf()
	if shared == nil then
		shared = Registry.new()
	end

	return assert(shared)
end

-- What a name has to look like to be a file rather than a family: a font file's own extension, or
-- a path with a separator in it. A family name never has either, because a family is a name and
-- not a place.
local FILE_EXTENSIONS = { "%.ttf$", "%.otf$", "%.ttc$", "%.otc$", "%.dfont$", "%.TTF$", "%.OTF$" }

---@param name string
---@return boolean
local function isFilePath(name)
	if name:find("[/\\]") ~= nil then
		return true
	end

	for _, extension in ipairs(FILE_EXTENSIONS) do
		if name:find(extension) ~= nil then
			return true
		end
	end

	return false
end

--- What a font manager asks a machine's fonts: the registry it was made with, where it is not
--- the one this process shares.
---@class FontManager.Registry
---@field path fun(self: FontManager.Registry, family: string, opts: { weight: number?, italic: boolean? }): string?, number?
---@field fallbacks fun(self: FontManager.Registry, family: string, weight: number?): string[]?, table<string, number>?
---@field default fun(self: FontManager.Registry): string?, number?

---@class FontManager
---@field sheets wonderland.font.Sheets # What every font packs its glyphs into
---@field registry FontManager.Registry
---@field fonts wonderland.font.Font[] # By the number an element holds, from one
---@field defaultFont wonderland.font.Font?
---@field defaultSpec wonderland.FontSpec? # What it was resolved from, for a style to change one part of
---@field byKey table<string, wonderland.font.Font> # A spec, resolved once
---@field faces table<string, wonderland.font.Face> # Files read, by where they are
---@field missing table<string, boolean> # Files that could not be read, by the same keys
---@field frame number? # How many frames have been flushed, which is how long a font has been idle
---@field loaders table<number, fun(path: string, index: number?): wonderland.font.Face?>? # One per weight: see `makeLoader`
local FontManager = {}
FontManager.__index = FontManager

--- Makes something else the reader of font files, for every font a screen draws from then on.
---
---   FontManager.setProvider(myReader)
---
--- What a provider has to be is in `wonderland.font.Provider`: what this is asked is whether a face
--- is what a package calls a face. What it is by default is the machine's own text, through
--- `texter` -- see `wonderland.font.reader`, which is where what reads fonts actually lives.
---@param replacement wonderland.font.Provider
function FontManager.setProvider(replacement)
	reader.set(replacement)
end

--- What reads font files now, which is what a test puts back the way it found it.
---@return wonderland.font.Provider?
function FontManager.getProvider()
	return reader.get()
end

---@param textureManager TextureManager?
---@param registry FontManager.Registry?
---@return FontManager
function FontManager.new(textureManager, registry)
	return setmetatable({
		sheets = Sheets.new(textureManager),
		registry = registry or registryOf(),
		fonts = {},
		byKey = {},
		faces = {},
		missing = {},
	}, FontManager)
end

--- The loader a font reads its fallbacks with: the manager, the weight they are read at, and the
--- path a face is asked for. It is made here rather than inside `resolve`, because a closure made in
--- that function is an FNEW in the trace that resolves a font -- and the return that closes over it
--- is the "UCLO is NYI" the recorder gives up on. One loader is kept per weight: a family's fonts are
--- made at a handful of weights, and a loader reused is a closure not made.
---@param manager FontManager
---@param weight number
local function makeLoader(manager, weight)
	---@param path string
	---@param index number?
	local function load(path, index)
		return manager:face(assert(path), index, weight)
	end

	return load
end

---@param spec wonderland.FontSpec
local function keyOf(spec)
	return string.format("%s\0%g\0%d\0%d\0%s", spec.family or "", spec.pixelHeight or DEFAULT_PIXEL_HEIGHT,
		spec.weight or DEFAULT_WEIGHT, spec.italic and 1 or 0, spec.characters or "")
end

--- A font file that is read once however many fonts are made from it: a face holds the whole of a
--- font's bytes, so two sizes of one font are two atlases and one file. The weight is part of what a
--- face is, because a variable font is one file for every weight: its bold and its regular are two
--- faces of the same path.
---@param path string
---@param index number?
---@param weight number?
---@return wonderland.font.Face?
function FontManager:face(path, index, weight)
	weight = weight or DEFAULT_WEIGHT
	local key = string.format("%s\1%d\1%d", path, index or 0, weight)
	local known = self.faces[key]

	if known ~= nil then
		return known
	end
	if self.missing[key] then
		return nil
	end

	local face
	if path == BROWSER then
		face = require("wonderland.font.browser").face(weight)
	else
		face = reader.open(path, index)
	end

	if face == nil then
		self.missing[key] = true
	else
		self.faces[key] = face
	end

	return face
end

--- Where the font of a spec is: the file it names, the family it names, or -- where it names
--- nothing -- whatever this machine draws with when nothing is named.
---@param spec wonderland.FontSpec
---@return string? path
---@return number? index
function FontManager:where(spec)
	local family = spec.family

	if family == nil then
		return self.registry:default()
	end

	if isFilePath(family) then
		return family, 0
	end

	return self.registry:path(family, { weight = spec.weight or DEFAULT_WEIGHT, italic = spec.italic or false })
end

--- A face from the bytes an app registered with `wonderland.embedFont`, read once however many
--- sizes ask for it. The key is the name rather than where the face came from, because a face from
--- bytes names no file.
---@param name string
---@param content string
---@return wonderland.font.Face? face
---@return string? err
function FontManager:embeddedFace(name, content)
	local key = "\1" .. name
	local known = self.faces[key]

	if known ~= nil then
		return known
	end
	if self.missing[key] then
		return nil, "the embedded font " .. name .. " could not be read"
	end

	local face, err = reader.openBytes(content, 0)

	if face == nil then
		self.missing[key] = true
		return nil, err or ("the embedded font " .. name .. " could not be read")
	end

	self.faces[key] = face
	return face
end

--- The font a spec asks for, made now if this is the first thing to ask for it. Every size of a
--- family is a font of its own and every kind of anything else is shared: the fonts an app has
--- asked for are kept, so a repaint asks by number and resolves nothing.
---@param spec wonderland.FontSpec
---@return wonderland.font.Font? font
---@return string? err
function FontManager:resolve(spec)
	local key = keyOf(spec)
	local known = self.byKey[key]

	if known ~= nil then
		return known
	end

	local data = spec.family ~= nil and embedded.get(spec.family, spec.weight or DEFAULT_WEIGHT) or nil
	---@type string?
	local path
	---@type number?
	local index
	---@type wonderland.font.Face?
	local face
	---@type string?
	local err

	if data ~= nil then
		path = "\1embedded:" .. assert(spec.family)
		face, err = self:embeddedFace(data.name, data.content)
	else
		path, index = self:where(spec)

		if path == nil then
			return nil, "No font on this machine to draw text with"
		end

		face = self:face(path, index, spec.weight)
	end

	if face == nil then
		return nil, err or string.format("%s could not be read as a font", assert(path))
	end

	-- The fonts to ask about a character this one does not draw, in the order worth asking: what a
	-- title in another language is drawn with. They are read as they are needed, so a screen of
	-- latin text pays for the one face. An embedded face names no family the machine knows, so the
	-- machine's own sans follows it rather than nothing at all.
	local fallbacks = {}
	local seen = { [assert(path)] = true }

	---@type string[]
	local fallbackPaths, fallbackIndexes = self.registry:fallbacks(
		data ~= nil and "sans-serif" or spec.family or "sans-serif", spec.weight or DEFAULT_WEIGHT)
	fallbackPaths = fallbackPaths or {}

	for _, fallback in ipairs(fallbackPaths) do
		if not seen[fallback] then
			seen[fallback] = true
			fallbacks[#fallbacks + 1] = { fallback, fallbackIndexes ~= nil and fallbackIndexes[fallback] or 0 }
		end
	end

	if jit.arch == "wasm32" then fallbacks[#fallbacks + 1] = { BROWSER, 0 } end

	local pixelHeight = spec.pixelHeight or DEFAULT_PIXEL_HEIGHT
	local primary = Atlas.new(face, pixelHeight, {
		sheets = self.sheets,
		characters = spec.characters,
	})

	local manager = self
	local weight = spec.weight or DEFAULT_WEIGHT
	local loaders = manager.loaders

	if loaders == nil then
		loaders = {}
		manager.loaders = loaders
	end

	local load = loaders[weight]

	if load == nil then
		load = makeLoader(manager, weight)
		loaders[weight] = load
	end

	---@type { spec: wonderland.FontSpec, load: fun(path: string, index: number?): wonderland.font.Face?, fallbacks: (string|number)[][]? }
	local fontOpts = {
		spec = spec,
		fallbacks = fallbacks,
		load = load,
	}
	local font = Font.new(primary, fontOpts)

	font.id = #self.fonts + 1
	self.fonts[font.id] = font
	self.byKey[key] = font

	return font
end

--- The font a style asks for, where the elements above it have named the rest: what a style says
--- about a family or a size is a change to the font it inherits, not a font of its own.
---@param from wonderland.font.Font?
---@param changes { family: string?, pixelHeight: number?, weight: number?, italic: boolean? }
---@return wonderland.font.Font? font
---@return string? err
function FontManager:derive(from, changes)
	local base = (from and from.spec) or self.defaultSpec or {}

	return self:resolve({
		family = changes.family or base.family,
		pixelHeight = changes.pixelHeight or base.pixelHeight,
		weight = changes.weight or base.weight,
		italic = changes.italic ~= nil and changes.italic or base.italic,
		characters = changes.family == nil and changes.pixelHeight == nil and base.characters or nil,
	})
end

---@param id Font
---@return wonderland.font.Font?
function FontManager:get(id)
	return self.fonts[id]
end

--- The font text is drawn in when it names none: what the app set, or the machine's own sans at
--- the default size where the app set nothing.
---
--- What an app set is a spec rather than a font until something is drawn, so that a screen with no
--- text in it costs nothing at all -- not a face read, not an atlas, not a texture. The first line
--- that is drawn resolves it, and every line after that reads what it came to.
---@return wonderland.font.Font?
function FontManager:getDefault()
	if self.defaultFont == nil and self.defaultSpec ~= nil then
		self.defaultFont = self:resolve(self.defaultSpec)
	end

	return self.defaultFont
end

--- What text is drawn in when it names no font: a spec, or a font that was resolved by hand. What a
--- spec comes to is not worked out here -- see `getDefault` -- so an app that names a family its
--- machine does not have still starts, and still draws: it draws in the machine's own sans.
---@param spec wonderland.FontSpec | wonderland.font.Font
function FontManager:setDefault(spec)
	if spec.id ~= nil and spec.atlases ~= nil then
		local font = spec --[[@as wonderland.font.Font]]
		self.defaultFont, self.defaultSpec = font, font.spec

		return
	end

	---@cast spec wonderland.FontSpec
	self.defaultFont, self.defaultSpec = nil, spec
end

--- What has been packed since the last frame, put into the pictures the screen samples: a glyph
--- an app's text needed is in the frame that follows the one it was measured in.
---
--- A font that no screen has drawn in for a while gives back its glyphs and its lines here: a session
--- that visits many pages of many sizes does not keep all it ever measured, and the fonts themselves
--- stay so that a style that names one still resolves to the number it held.
---
--- A font is marked used where a line is measured in it, and lines are measured only when a screen
--- is built. A frame that only repaints -- a meter, a playhead -- draws the glyphs the last build
--- placed without measuring anything, so it is not a frame any font went without. Only frames that
--- measured something age.
function FontManager:flush()
	local fonts = self.fonts
	local measured = false

	self.sheets:flush()

	for index = 1, #fonts do
		if fonts[index].used then
			measured = true
			break
		end
	end

	if not measured then
		return
	end

	local frame = (self.frame or 0) + 1
	self.frame = frame

	for index = 1, #fonts do
		fonts[index]:age(frame, UNUSED_FRAMES)
	end
end

--- Packs what is still drawn into new sheets once most of the ones there are is glyphs that were
--- given back. Every font forgets what it packed and measured, so this is asked before a screen is
--- measured and at no other time: what the frame before it drew is not drawn again.
function FontManager:compact()
	if not self.sheets:wasteful() then
		return
	end

	for index = 1, #self.fonts do
		self.fonts[index]:releaseAtlases()
	end

	self.sheets:release()
end

return FontManager
