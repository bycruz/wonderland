--- Text stays one element. It is measured here so the layout has something to place,
--- and the run that measured it is handed to the quad pass, which draws its glyphs: one
--- element per character would be simpler to draw and much more expensive to lay out.
---
--- What a line is drawn in is resolved here as well, because a style names a family and a size
--- and a screen draws in a font: the two are put together by the font manager, once per style and
--- per font it inherits -- which is a table lookup per element per repaint, and no work at all for
--- a screen that named nothing.
local bit = require("bit")
local ffi = require("ffi")
local style = require("wonderland.style")
local wonderlandElement = require("wonderland.element")

local pointers, strings = wonderlandElement.pointers, wonderlandElement.strings

-- A field that is as tall as what is typed into it.
local SIZED = bit.bor(wonderlandElement.TEXT_INPUT, wonderlandElement.GROWS)

-- The C walk of the tree is optional, the same way the layout's build and solve are.
local library = require("wonderland.layout").library
local nativeTexts = library ~= nil and os.getenv("WL_NATIVE") ~= "0" and library.texts or nil

-- The styles a slot is read from, as references: a slot read out of the array is a reference made
-- for the reading, and a measure reads one per element. See `refs` in `wonderland.style`.
---@type table<number, wonderland.StyleSlot>
local styleRefs = style.refs

-- The bits of a style that are about the font its contents are drawn in: a style that names any
-- of them is a font its elements are drawn in, made from the font they already inherit.
local TYPOGRAPHY = style.PRESENT.fontFamily | style.PRESENT.fontSize | style.PRESENT.fontWeight
	| style.PRESENT.fontItalic

---@class wonderland.plugin.Text<Message = unknown>: wonderland.Plugin<Message>
---@field renderPlugin wonderland.plugin.Render
---@field fonts table<number, table<number, wonderland.font.Font>> # A style's font, by what it inherits
local Text = {}
Text.__index = Text

---@param renderPlugin wonderland.plugin.Render
function Text.new(renderPlugin) ---@return wonderland.plugin.Text
	return setmetatable({ renderPlugin = renderPlugin, fonts = {} }, Text)
end

--- The font an element is drawn in: what its style says about the font it inherits, or -- where
--- it says nothing -- the font itself.
---
--- A style names a family and a size, and a font is a face at a size: what the same style comes to
--- is kept, so a screen of rows that name one family resolves it once and every row after that
--- reads it. The number of fonts a screen can ask for is the number of things it named.
---@param slot number # The style the element was built with
---@param base wonderland.StyleSlot
---@param inherited wonderland.font.Font?
---@return wonderland.font.Font
function Text:fontFor(slot, base, inherited)
	local byInherited = self.fonts[slot]

	if byInherited == nil then
		byInherited = {}
		self.fonts[slot] = byInherited
	end

	local key = inherited ~= nil and inherited.id or 0
	local known = byInherited[key]

	if known ~= nil then
		return known
	end

	local fontManager = assert(self.renderPlugin.sharedResources, "No font manager yet").fontManager
	local flags = base.flags
	local italic = nil

	if bit.band(flags, style.PRESENT.fontItalic) ~= 0 then
		italic = base.fontItalic ~= 0
	end

	local font, err = fontManager:derive(inherited, {
		family = base.fontFamily ~= 0 and style.familyAt(base.fontFamily) or nil,
		pixelHeight = base.fontSize ~= 0 and base.fontSize or nil,
		weight = base.fontWeight ~= 0 and base.fontWeight or nil,
		italic = italic,
	})

	assert(font, err or "No font to draw text with: load one and make it the default, or name one in a style")

	byInherited[key] = font

	return font
end

-- The elements a measure has something to do for, in the order the tree is walked, and which of them
-- each one's font is inherited from: see `collectTextLua`. They and the stack the walk is worked on
-- hold a slot an element, and are kept between frames.
local capacity = 256
local stackElement, stackFrom = ffi.new("uint32_t[?]", capacity), ffi.new("uint32_t[?]", capacity)
local entryElement, entryFrom = ffi.new("uint32_t[?]", capacity), ffi.new("uint32_t[?]", capacity)
---@type (wonderland.font.Font|false)[]
local entryFont = {}

---@param elements number
local function reserve(elements)
	if elements <= capacity then
		return
	end

	while capacity < elements do
		capacity = capacity * 2
	end

	stackElement, stackFrom = ffi.new("uint32_t[?]", capacity), ffi.new("uint32_t[?]", capacity)
	entryElement, entryFrom = ffi.new("uint32_t[?]", capacity), ffi.new("uint32_t[?]", capacity)
end

--- The elements that draw a line, hold one to be sized by, or name a font, from the top down: each
--- with the entry above it that its font is inherited from, nought for none. What is left out is
--- most of a tree, and the measure below is then a loop over a list rather than a walk.
---
--- A tree holds each of the elements the frame made once, so a walk that passes that many is one of a
--- tree that holds itself, which is what an element kept from an earlier frame and linked in again
--- comes to -- it points at whatever the slot it is in holds now, and that element is one of this
--- frame's. What the count saves is a walk that never ends, which reads as the app hanging rather
--- than as the mistake it is.
---@param root number
---@param elementCount number
---@return number entries # How many, or -1 for a tree that holds itself
local function collectTextLua(root, elementCount)
	local top, entries, seen = 1, 0, 0

	stackElement[0], stackFrom[0] = root, 0

	while top > 0 do
		top = top - 1

		local index, from = stackElement[top], stackFrom[top]
		local element = pointers[index]
		if element == nil then error("the element stack lost an element") end

		seen = seen + 1

		if seen > elementCount then
			return -1
		end

		-- The sibling is pushed first and the first child last, so the child is the one taken off
		-- the stack next. The sibling is drawn in the font of the element above it, and what this
		-- element gives its own children is its own.
		local sibling = element.nextSibling

		if sibling ~= 0 and index ~= root then
			stackElement[top], stackFrom[top] = sibling, from
			top = top + 1
		end

		local base = styleRefs[element.baseStyle]
		if base == nil then error("the element's style is not in the arena") end

		if element.text ~= 0 or base.font ~= 0 or bit.band(base.flags, TYPOGRAPHY) ~= 0
			or bit.band(element.flags, SIZED) == SIZED then
			entryElement[entries], entryFrom[entries] = index, from
			entries = entries + 1
			from = entries
		end

		local child = element.childFirst

		if child ~= 0 then
			stackElement[top], stackFrom[top] = child, from
			top = top + 1
		end
	end

	return entries
end

--- What the walk came to, for the test that compares the two.
---@param element wonderland.Element
---@param native boolean
---@return number entries
---@return ffi.ptr<ffi.uint32_t> elements
---@return ffi.ptr<ffi.uint32_t> from
function Text.collect(element, native)
	local count = wonderlandElement.count()

	reserve(count + 1)

	if native then
		return assert(nativeTexts)(element.index, count, style.arena, wonderlandElement.blockPtrs, stackElement,
			stackFrom, entryElement, entryFrom), entryElement, entryFrom
	end

	return collectTextLua(element.index, count), entryElement, entryFrom
end

--- Measured from the top down, because a line is drawn in the font of whatever it sits
--- in unless it names one itself.
---@param element wonderland.Element
---@param inherited wonderland.font.Font? # What the elements above this one are drawn with
---@return wonderland.Element
function Text:measure(element, inherited)
	local shared = self.renderPlugin.sharedResources

	if shared ~= nil then
		shared.fontManager:compact()
	end

	local entries = Text.collect(element, nativeTexts ~= nil)

	if entries < 0 then
		error("The element tree holds itself: an element was measured in a frame later than the one "
			.. "it was made in. An element is built by the view and used in the repaint it was built "
			.. "for -- one kept from an earlier frame points at whatever the slot it is in holds now",
			0)
	end

	for at = 1, entries do
		local measured = pointers[entryElement[at - 1]]
		if measured == nil then error("an element being measured is missing") end
		local from = entryFrom[at - 1]
		local font = from ~= 0 and entryFont[from] or (from == 0 and inherited or nil)

		-- The slot as a reference rather than as an indexing: the references are kept beside the
		-- array, and refreshed when it is copied to a bigger one -- which is a build, and a measure
		-- comes after it. See `refs` in `wonderland.style`.
		local base = styleRefs[measured.baseStyle]
		if base == nil then error("the element's style is not in the arena") end

		-- A font an element was handed by number is one an app wired up itself, and one it named by
		-- family or size is a change to the font its contents inherit.
		if bit.band(base.flags, TYPOGRAPHY) ~= 0 then
			font = self:fontFor(measured.baseStyle, base, font)
		elseif base.font ~= 0 then
			local wired = assert(shared).fontManager:get(base.font)

			if wired ~= nil then
				font = wired
			end
		end

		local line = strings[measured.text]

		-- A field that is as tall as what is typed into it is one whose value has to be measured: how
		-- many lines it is, and how tall a line of it is, is what the layout sizes the box from. The
		-- value is text like any other, and it is measured in the font the field is drawn in. A field
		-- that says nothing about its size is not measured: what is in it is drawn by the app, which
		-- measures it itself, and a screen of fields pays nothing for this.
		local sized = bit.band(measured.flags, SIZED) == SIZED

		if line ~= nil or sized then
			local drawing = font or assert(shared).fontManager:getDefault()

			assert(drawing,
				"No font to draw text with: load one and make it the default, or name one in a style")
			---@cast drawing wonderland.font.Font

			-- Only the run and the font it was drawn with are attached. How big a line is
			-- belongs to the layout, because a style is shared by every element that looks the
			-- same: writing the measured size here would give every one of them the size of
			-- the first.
			if line ~= nil then
				measured.run = wonderlandElement.pushRun(drawing:getRun(line))
			end

			if sized then
				measured.valueRun = wonderlandElement.pushRun(drawing:getRun(wonderlandElement.inputOf(measured)))
			end

			measured.fontId = assert(drawing.id)
			font = drawing
		end

		entryFont[at] = font or false
	end

	return element
end

return Text
