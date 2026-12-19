--- Text stays one element. It is measured here so the layout has something to place,
--- and the run that measured it is handed to the quad pass, which draws its glyphs: one
--- element per character would be simpler to draw and much more expensive to lay out.
---
--- What a line is drawn in is resolved here as well, because a style names a family and a size
--- and a screen draws in a font: the two are put together by the font manager, once per style and
--- per font it inherits -- which is a table lookup per element per repaint, and no work at all for
--- a screen that named nothing.
local bit = require("bit")
local style = require("wonderland.style")
local wonderlandElement = require("wonderland.element")

local pointers, strings = wonderlandElement.pointers, wonderlandElement.strings
local TEXT_INPUT, GROWS = wonderlandElement.TEXT_INPUT, wonderlandElement.GROWS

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

-- The walk's stack, kept between frames: the element to measure, the font the elements above it
-- are drawn with, and how deep it is. A tree is walked with a stack of its own rather than by a
-- call a child, because a recursion is a walk the recorder gives up on, and a walk it gives up on
-- runs in the interpreter, where every field of an element is a C call. The entries are written
-- over rather than cleared: an index past the top is not read again.
---@type wonderland.Element[]
local stackElement = {}
---@type table<number, wonderland.font.Font?>
local stackFont = {}
---@type number[]
local stackDepth = {}

--- Measured from the top down, because a line is drawn in the font of whatever it sits
--- in unless it names one itself.
---
--- A tree is walked once per element, so it is no deeper than the elements the frame made: a walk
--- that goes deeper than that is a tree that holds itself, which is what an element kept from an
--- earlier frame and linked in again comes to -- it points at whatever the slot it is in holds now,
--- and that element is one of this frame's. What the count costs is a comparison an element, and
--- what it saves is a stack overflow somewhere in the middle of shaping a line, which reads as the
--- app hanging rather than as the mistake it is.
---@param self wonderland.plugin.Text
---@param element wonderland.Element
---@param inherited wonderland.font.Font?
---@param limit number # The most elements the frame made, which is the most a tree can hold
local function measureInto(self, element, inherited, limit)
	local sharedResources = self.renderPlugin.sharedResources
	local top = 1

	stackElement[1] = element
	stackFont[1] = inherited
	stackDepth[1] = 1

	while top > 0 do
		local measure = stackElement[top]
		if measure == nil then error("the element stack lost an element") end
		local inheritedHere = stackFont[top]
		local depth = stackDepth[top]
		if depth == nil then error("the element stack lost its depth") end
		local font = inheritedHere

		top = top - 1

		if depth > limit then
			error("The element tree holds itself: an element was measured in a frame later than the one "
				.. "it was made in. An element is built by the view and used in the repaint it was built "
				.. "for -- one kept from an earlier frame points at whatever the slot it is in holds now",
				0)
		end

		-- The slot as a reference rather than as an indexing: the references are kept beside the
		-- array, and refreshed when it is copied to a bigger one -- which is a build, and a measure
		-- comes after it. See `refs` in `wonderland.style`.
		local base = styleRefs[measure.baseStyle]
		if base == nil then error("the element's style is not in the arena") end

		-- A font an element was handed by number is one an app wired up itself, and one it named by
		-- family or size is a change to the font its contents inherit.
		if bit.band(base.flags, TYPOGRAPHY) ~= 0 then
			font = self:fontFor(measure.baseStyle, base, inheritedHere)
		elseif base.font ~= 0 then
			local wired = assert(sharedResources).fontManager:get(base.font)

			if wired ~= nil then
				font = wired
			end
		end

		local line = strings[measure.text]

		-- A field that is as tall as what is typed into it is one whose value has to be measured: how
		-- many lines it is, and how tall a line of it is, is what the layout sizes the box from. The
		-- value is text like any other, and it is measured in the font the field is drawn in. A field
		-- that says nothing about its size is not measured: what is in it is drawn by the app, which
		-- measures it itself, and a screen of fields pays nothing for this.
		local sized = bit.band(measure.flags, TEXT_INPUT) ~= 0 and bit.band(measure.flags, GROWS) ~= 0

		if line ~= nil or sized then
			local fontManager = assert(sharedResources).fontManager
			local drawing = font or fontManager:getDefault()

			assert(drawing,
				"No font to draw text with: load one and make it the default, or name one in a style")
			---@cast drawing wonderland.font.Font

			-- Only the run and the font it was drawn with are attached. How big a line is
			-- belongs to the layout, because a style is shared by every element that looks the
			-- same: writing the measured size here would give every one of them the size of
			-- the first.
			if line ~= nil then
				measure.run = wonderlandElement.pushRun(drawing:getRun(line))
			end

			if sized then
				measure.valueRun = wonderlandElement.pushRun(drawing:getRun(wonderlandElement.inputOf(measure)))
			end

			measure.fontId = assert(drawing.id)
			font = drawing
		end

		-- The sibling is pushed first and the first child last, so the child is the one taken off
		-- the stack next: the tree is visited from the top down, in the order a repaint made it.
		-- The sibling is drawn in the font of the element above it, which is what `inheritedHere`
		-- is: what this element gives its own children is `font`.
		local sibling = measure.nextSibling

		if sibling ~= 0 then
			top = top + 1
			stackElement[top] = pointers[sibling]
			stackFont[top] = inheritedHere
			stackDepth[top] = depth
		end

		local child = measure.childFirst

		if child ~= 0 then
			top = top + 1
			stackElement[top] = pointers[child]
			stackFont[top] = font
			stackDepth[top] = depth + 1
		end
	end

	return element
end

--- Measured from the top down, because a line is drawn in the font of whatever it sits
--- in unless it names one itself.
---@param element wonderland.Element
---@param inherited wonderland.font.Font? # What the elements above this one are drawn with
---@return wonderland.Element
function Text:measure(element, inherited)
	return measureInto(self, element, inherited, wonderlandElement.count())
end

return Text
