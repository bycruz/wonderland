-- Screens are built by calling: an element is made, given a style and children, and
-- handed back for the next call.
--
--   div():style(card):children(text("Hello"), text("World"))
--
-- An element is a struct in one array that is handed out again every repaint, so a
-- screen is built out of memory that is already there: what the layout reads is a number
-- at a known offset rather than a table lookup by name. The values that cannot live in a
-- struct -- the strings, the handlers, whatever the app carries -- are handed out as
-- numbers as well, into the arrays of this frame's values, so a repaint allocates
-- whatever the app itself allocates and nothing on top of it.
--
-- That is also what makes an element a thing of the frame it was made in: a tree is built
-- by the view function every repaint and used in that repaint, and one kept across
-- repaints would be reading what the next repaint put there. The calls say so rather than
-- reading memory that is no longer theirs.
local bit = require("bit")
local ffi = require("ffi")
local style = require("wonderland.style")

local element = {}

ffi.cdef[[
	typedef struct {
		uint32_t baseStyle, hoverStyle, activeStyle, focusStyle;  // what it looks like
		uint32_t text, name, inputValue;  // strings of this frame, by handle
		uint32_t run;                // the line it measured into, by handle
		uint32_t valueRun;           // and the line what is typed into it measures into, for a
		                             // field that is sized by it: see `element.GROWS`
		uint32_t childFirst, childLast, childCount, nextSibling;  // the children, as a chain
		uint32_t onclick, onmousemove, onmousedown, onmouseup, ondblclick, oninput, onsubmit, onchange;
		uint32_t onpress, onpressend;      // what draws a press hears of it, before the click
		uint32_t onscroll, oncontextmenu;  // the wheel and the bar of a box that scrolls, and the
		                                   // button that is not the left one
		uint32_t ondrop;                   // the files a window was given, over this box
		uint32_t oncanvas;                 // and the shapes this box draws itself, where it has any
		uint32_t userdata;           // whatever the app carries, by handle
		double scrollOffset;         // how far its content is scrolled up, 0 for not
		double maxLines;             // the most lines a field that takes a paragraph holds, 0 for no end to it
		double sliderValue;          // where a slider of an element is, and the values its
		double min, max;             // two ends are, which its dragging is reported between
		uint32_t resizeEdge;         // which edge of an element is dragged to resize it, and how
		uint32_t resizeGrab;         // near that edge a press counts as being on it: see `element.RESIZE`
		uint32_t fontId;             // the font its text is measured in, from the top down
		uint32_t flags;              // hovered, pressed, focused, takes typing
		uint32_t index;              // which element this is, from one
		uint32_t frame;              // the frame it belongs to
	} wl_element;

	// A measured line, written when a run is pushed and read by the C build: what
	// sizeToRun and a growing field need from a run without touching Lua memory.
	typedef struct {
		double width, height;
		uint32_t id, lineCount;
	} wl_run_info;
]]

-- What state an element is in. A hover or press style is used in place of the base one,
-- so this is what the layout reads to pick which style it is.
---@type integer
element.HOVERED = 1
---@type integer
element.PRESSED = 2
---@type integer
element.FOCUSED = 4
---@type integer
element.TEXT_INPUT = 8
element.SCROLLS = 16

--- A field that takes more than one line: what it is typed into is one string with breaks in
--- it, and a break is what return types rather than what submits it.
element.MULTILINE = 32

--- A box that is dragged along: pressing in it, and moving while pressed, says where in it the
--- pointer is. What that means -- a value, a position, a level -- is the app's.
element.SLIDE = 64

--- The nub of a slider: a child of one, which is put where the slider's value is rather than
--- wherever the layout would have stacked it. The box it travels across is the slider's own --
--- less the nub, so the ends of the box are the ends of the slider -- and how wide that box came
--- out is the one thing an app cannot work out for itself, which is why the layout does this.
element.THUMB = 128

--- A field that is as tall as what has been typed into it: its height is the value's, up to
--- `maxLines` of it, so a box does not have to be sized for what a field might hold. A field
--- without this keeps the height its style gave it.
element.GROWS = 256

--- A box a press on one of its edges resizes: the edge is the one its `resizeEdge` names, and a
--- press within `resizeGrab` pixels of it inside the box is a press on that edge rather than a
--- press on the box. What is reported is how big the box has been asked to be, in pixels -- the
--- size it was when it was grabbed, and how far the pointer has moved since -- so the app is what
--- keeps the size, as it is what keeps the value of a slider.
element.RESIZE = 512
-- A box that shows only what is inside it, without being a pane that can be scrolled.
element.CLIPS = 1024

--- A box that takes the pointer for itself: while the pointer is inside it, nothing painted below
--- it is hovered, pressed, wheeled, dragged, dropped on or asked for a context menu. It is how an
--- overlay covers what is under it -- a dimmed page that still answers the pointer through the
--- dim is the bug this exists to stop -- and it says nothing about what the box looks like, so a
--- transparent layer with this on it still covers everything beneath it.
element.BLOCKS = 2048

--- A box that is dragged in both ways at once: a press in it and every move until the button is let
--- go of say where in it the pointer is, as a slider does along one.
element.DRAGS = 4096

--- The edges a box can be resized by, which is the name an app uses said as the number the
--- element keeps: which way the pointer moves is which way the box grows, so dragging the left
--- edge to the left and the right edge to the right both make it wider.
---@type integer
element.EDGE_RIGHT = 0
---@type integer
element.EDGE_LEFT = 1
---@type integer
element.EDGE_TOP = 2
---@type integer
element.EDGE_BOTTOM = 3

--- One element, as the arena holds it. The language server cannot see an ffi.cdef, so the
--- fields are spelled out here: it is the only way to get them checked. The ones that
--- hold a number are a handle -- `text`, `name`, `run`, the handlers -- and are read
--- through the arrays the frame keeps, not as strings or functions.
---@class wonderland.Element<T = unknown>: wl_element
---@field baseStyle number # The slot of the style it is laid out and drawn with
---@field hoverStyle number # And the one used while the pointer is over it, 0 for none
---@field activeStyle number # And the one used while it is held down
---@field focusStyle number
---@field text number # The line it draws, by handle, 0 for none
---@field name number # Its own name, for input focus and for finding it
---@field inputValue number # What has been typed into it, by handle
---@field run number # The line it measured into, by handle
---@field valueRun number # And the line what is typed into it measured into, where it is sized by it
---@field childFirst number
---@field childLast number
---@field childCount number
---@field nextSibling number
---@field onclick number
---@field onmousemove number
---@field onmousedown number
---@field onmouseup number
---@field onpress number # What a left press tells the box, before the click: see `:onPress`
---@field onpressend number # And what the end of that press tells it: see `:onPressEnd`
---@field ondblclick number
---@field oninput number
---@field onchange number
---@field sliderValue number # Where a slider is: the value, as the app last said
---@field min number # And the values its two ends are
---@field max number
---@field resizeEdge number # Which edge of it is dragged to resize it: see `element.RESIZE`
---@field resizeGrab number # And how near that edge a press counts as being on it
---@field onsubmit number
---@field onscroll number
---@field oncontextmenu number
---@field oncanvas number # The draw of this element's canvas, by handle, which an app sets with `:canvas`
---@field ondrop number
---@field userdata number # Whatever the app carries, by handle
---@field fontId number
---@field scrollOffset number # How far its content is scrolled up, and what clips it to its box
---@field maxLines number # The most lines what is typed into it may hold, 0 for as many as it takes
---@field flags number
---@field index number
---@field frame number
---@field style fun(self: wonderland.Element<T>, value: wonderland.StyleBuilder | wonderland.Style): wonderland.Element<T>
---@field hover fun(self: wonderland.Element<T>, value: wonderland.StyleBuilder | wonderland.Style): wonderland.Element<T>
---@field active fun(self: wonderland.Element<T>, value: wonderland.StyleBuilder | wonderland.Style): wonderland.Element<T>
---@field focus fun(self: wonderland.Element<T>, value: wonderland.StyleBuilder | wonderland.Style): wonderland.Element<T>
---@field children fun(self: wonderland.Element<T>, ...: wonderland.IntoElement | wonderland.IntoElement[]): wonderland.Element<T>
---@field canvas fun(self: wonderland.Element<T>, draw: fun(canvas: wonderland.Canvas)): wonderland.Element<T>
---@field clip fun(self: wonderland.Element<T>): wonderland.Element<T>
---@field named fun(self: wonderland.Element<T>, name: string): wonderland.Element<T>
---@field data fun(self: wonderland.Element<T>, data: unknown): wonderland.Element<T>
---@field input fun(self: wonderland.Element<T>, opts: wonderland.InputOpts<T>): wonderland.Element<T>
---@field slider fun(self: wonderland.Element<T>, opts: wonderland.SliderOpts<T>): wonderland.Element<T>
---@field resize fun(self: wonderland.Element<T>, opts: wonderland.ResizeOpts<T>): wonderland.Element<T>
---@field thumb fun(self: wonderland.Element<T>): wonderland.Element<T>
---@field scroll fun(self: wonderland.Element<T>, offset: number): wonderland.Element<T>
---@field blockPointer fun(self: wonderland.Element<T>): wonderland.Element<T>
---@field onMouseMove fun(self: wonderland.Element<T>, message: T): wonderland.Element<T>
---@field onClick fun(self: wonderland.Element<T>, message: T): wonderland.Element<T>
---@field onPress fun(self: wonderland.Element<T>, cons: wonderland.PressHandler): wonderland.Element<T>
---@field onPressEnd fun(self: wonderland.Element<T>, cons: fun()): wonderland.Element<T>
---@field onDrag fun(self: wonderland.Element<T>, cons: fun(x: number, y: number, elementWidth: number, elementHeight: number): T?): wonderland.Element<T>
---@field onMouseDown fun(self: wonderland.Element<T>, cons: fun(x: number, y: number, elementWidth: number, elementHeight: number, modifiers: winit.KeyModifiers?): T?): wonderland.Element<T>
---@field onMouseUp fun(self: wonderland.Element<T>, message: T): wonderland.Element<T>
---@field onDoubleClick fun(self: wonderland.Element<T>, message: T): wonderland.Element<T>
---@field onScroll fun(self: wonderland.Element<T>, cons: wonderland.ScrollHandler<T>): wonderland.Element<T>
---@field onContextMenu fun(self: wonderland.Element<T>, cons: wonderland.ContextMenuHandler<T> | table<string, T>): wonderland.Element<T>
---@field onDrop fun(self: wonderland.Element<T>, cons: wonderland.DropHandler<T>): wonderland.Element<T>
local Element = {}
element.Element = Element

---@alias wonderland.IntoElement wonderland.Element | string

--- What a box that scrolls is asked about being scrolled: how far a wheel moved it, or where a bar
--- dragged to, and one of the two is always nothing. It answers with the message the app is told.
---@alias wonderland.ScrollHandler<Message = unknown> fun(by: number?, to: number?): Message?

--- What a box is asked when it is pressed with a button that is not the left one, and what it
--- answers with: the message the app is told. The modifiers are the ones held when it was pressed,
--- which is the last the keyboard said.
---@alias wonderland.ContextMenuHandler<Message = unknown> fun(x: number, y: number, width: number, height: number, modifiers: winit.KeyModifiers?, windowX: number, windowY: number): Message?

--- What a box is asked when files are dropped on it: the paths, and where in the box they landed.
--- It answers with the message the app is told.
---@alias wonderland.DropHandler<Message = unknown> fun(paths: string[], x: number, y: number): Message?

--- What a box that draws its own press is told when the left button goes down on it: where in the
--- box the press landed, how big the box is, and whether a finger made it -- a touch screen reads
--- a finger as the left button, so the flag is what tells one from a mouse. It is told before the
--- click, so feedback starts even for the press that answers by changing what is on the screen, and
--- what it answers is not a message: see `:onPress`.
---@alias wonderland.PressHandler fun(x: number, y: number, width: number, height: number, touch: boolean): unknown?

--- A function stored in the frame's handler array: a callback an element answers with.
---@alias wonderland.Element.Handler fun(...): unknown

--- What a memo is keyed by: any value a Lua table takes as a key.
---@alias wonderland.MemoKey string|number|boolean|table<unknown, unknown>|function

-- One subtree kept between frames by `memo`: its elements as they were right after the
-- builder returned, and the slices of this frame's values its handles point into.
---@class wonderland.Element.MemoEntry
---@field version unknown
---@field usedFrame number
---@field elements unknown
---@field elementBase number
---@field elementCount number
---@field rootRel number
---@field strings string[]
---@field stringBase number
---@field stringCount number
---@field callbacks unknown[]
---@field callbackBase number
---@field callbackCount number
---@field data unknown[]
---@field dataBase number
---@field dataCount number
---@field isChecking boolean?

-- The calls live in their own table rather than on the element: a table is what an ffi
-- metatype is given for `__index`, and a field of a struct is read before it is asked
-- for, which is what keeps `element.index` a number and not a call that answers for it.
local methods = {}
methods.__index = methods

-- ────────────────────────────────────────────────────────────────
-- the arena
-- ────────────────────────────────────────────────────────────────

-- Elements are handed out of blocks that are never moved: growing the arena adds a block
-- rather than copying the one before it, because an element is a pointer the moment it is
-- returned and a pointer into memory that has moved is a bug that reads as garbage
-- later. A block is a few tens of kilobytes, one is enough for a screen of a few hundred
-- elements, and a screen that needs more is one more.
local BLOCK = 512 -- a power of two: the index picks its block with shifts
local SHIFT, MASK = 9, BLOCK - 1

-- Asserted because `ffi.sizeof` is a number the language server calls possibly-nothing.
local ELEMENT = ffi.typeof("wl_element") --[[@as unknown]]
local SIZE = assert(ffi.sizeof("wl_element"))

local blocks = {}
-- The blocks as pointers, in one array the C build can index: C cannot read the blocks out
-- of a Lua table, and the blocks themselves never move.
local blockPtrs = ffi.new("void *[?]", 8)
local blockCapacity = 8
element.blockPtrs = blockPtrs
---@type wonderland.Element[]
local pointers = {} -- the elements of this frame, by index, which is what a node holds
local count = 0
local frame = 1
-- The highest slot the arena has ever handed out a reference for: below this every slot in
-- `pointers` and every block is there, which is what lets a memo restore skip checking them.
local pointerCount = 0

-- What memoized subtrees were built last frame, by key. Every frame starts by letting go of
-- the ones the frame before did not use, so what is kept is what is on screen.
---@type table<wonderland.MemoKey, wonderland.Element.MemoEntry>
local entries = {}
local entryCount = 0

-- The run info beside the frame's runs, by the same handle: the build reads a line's size
-- and id here rather than through the Lua table.
local runInfo = ffi.new("wl_run_info[?]", 256)
local runInfoCapacity = 256
local RUN_INFO_SIZE = assert(ffi.sizeof("wl_run_info"))
element.runInfo = runInfo

-- The values of this frame that are not numbers: a string a line draws, a handler a click
-- sends, whatever an element carries. They are held by index and the index spaces are
-- shared, so an element's `text` and its `name` are two handles into the same array.
---@type string[]
local strings = {}
local stringCount = 0
---@type wonderland.Element.Handler[]
local handlers = {}
---@type unknown[]
local messages = {}
local callbackCount = 0
---@type wonderland.font.Run[]
local runs = {}
local runCount = 0
---@type unknown[]
local data = {}
local dataCount = 0

---@param index number
---@return wonderland.Element
function element.at(index)
	local elementValue = pointers[index]
	if elementValue == nil then error("no element is in that slot") end
	return elementValue
end

---@param value string
---@return number
local function pushString(value)
	stringCount = stringCount + 1
	strings[stringCount] = value

	return stringCount
end

---@param value unknown
---@return number # 0 for nothing, which is what a handler that was never set is
local function pushCallback(value)
	if value == nil then
		return 0
	end

	callbackCount = callbackCount + 1

	if type(value) == "function" then
		handlers[callbackCount] = value
	else
		messages[callbackCount] = value
	end

	return callbackCount
end

---@param block number
---@return ffi.array<wonderland.Element>
local function ensureBlock(block)
	local blockArray = blocks[block]

	if blockArray == nil then
		blockArray = ffi.new("wl_element[?]", BLOCK)
		blocks[block] = blockArray

		if block > blockCapacity then
			local capacity = blockCapacity

			while capacity < block do
				capacity = capacity * 2
			end

			local wider = ffi.new("void *[?]", capacity)
			ffi.copy(wider, blockPtrs, blockCapacity * ffi.sizeof("void *"))
			blockPtrs, blockCapacity = wider, capacity
			element.blockPtrs = blockPtrs
		end

		blockPtrs[block - 1] = ffi.cast("void *", blockArray)
	end

	return blockArray
end

--- One element, zeroed, which is what makes a slot handed out again look new: the array
--- is reused, so nothing here is zero because it is new.
---
--- The reference handed back is the one the table already holds rather than one made by indexing
--- the array: an array indexing is a reference made for the reading, and a view that builds a screen
--- makes one for every element it keeps -- which is what a repaint used to cost before this. A slot
--- is the same address for the same index every frame, so the reference is kept and handed out
--- again: see `pointers`.
---@return wonderland.Element
local function make()
	count = count + 1

	local made = pointers[count]

	if made == nil then
		local block = bit.rshift(count - 1, SHIFT) + 1

		made = ensureBlock(block)[bit.band(count - 1, MASK)]
		pointers[count] = made
		pointerCount = count
	end

	ffi.fill(made, SIZE)
	made.index = count
	made.frame = frame

	return made
end

--- An element lives for the frame it was made in. This is the check that says so: what it
--- would otherwise read is the element the next frame has already put in its slot.
---@param self wonderland.Element
local function check(self)
	-- A test and an error rather than an assert: an assert is a call into C for every element of
	-- every frame -- this is the one check every element passes through -- and the message is only
	-- wanted on the frame that gets it wrong.
	if self.frame == frame then
		return
	end

	error(
		"This element was made in an earlier frame: an element is built by the view function and used in the repaint it was built for"
	)
end

--- Every repaint builds its tree again, so the frame starts empty: the elements are
--- handed out from the first block again and the values of the last frame are let go.
function element.beginFrame()
	local previousFrame = frame
	frame = frame + 1
	count = 0

	for index = 1, stringCount do
		strings[index] = nil
	end

	for index = 1, callbackCount do
		handlers[index] = nil
		messages[index] = nil
	end

	for index = 1, runCount do
		runs[index] = nil
	end

	for index = 1, dataCount do
		data[index] = nil
	end

	stringCount, callbackCount, runCount, dataCount = 0, 0, 0, 0

	-- A memo subtree that was not used in the frame that just ended is not on screen any
	-- more: letting it go here keeps what is kept to what the screen has.
	if entryCount > 0 then
		for key, entry in pairs(entries) do
			if entry.usedFrame < previousFrame then
				entries[key] = nil
				entryCount = entryCount - 1
			end
		end
	end
end

--- Which frame's elements the arena holds: a number of its own for every `beginFrame`, which is how
--- something kept from a frame knows the elements it names are still that frame's.
---@return number
function element.frame()
	return frame
end

--- How many elements the frame has made, for a test that wants to know what a screen
--- costs.
---@return number
function element.count()
	return count
end

-- ────────────────────────────────────────────────────────────────
-- making one
-- ────────────────────────────────────────────────────────────────

--- There is one kind of element. A line of text is an element with a string on it and no
--- children, so nothing in the engine has to know what sort of element it is looking at.
---@return wonderland.Element
function Element.new()
	return make()
end

--- A box. It draws nothing until a style gives it something to draw, or a string gives
--- it a line to draw.
---
--- The constructor itself rather than a call of it: this is the call every element of every frame
--- makes, and a frame of a box's own between the view and the arena is a call the interpreter makes
--- per element for nothing.
---@type fun(): wonderland.Element
element.div = make

--- A line of text, sized by the font it is drawn in. It is an element like any other, so
--- a string handed to `children` becomes one of these.
---@param value string
---@return wonderland.Element
function element.text(value)
	local line = make()
	line.text = pushString(value)

	return line
end

---@param value wonderland.IntoElement
---@return wonderland.Element
local function intoElement(value)
	local kind = type(value)

	if kind == "string" then
		return element.text(value)
	end

	-- A type test rather than a message built for every child: this runs for every child
	-- of every element of every repaint, and a message that is only needed when the call
	-- fails is a message that is not built when it does not. What it is is checked by
	-- reading it: `wl_element` has the fields and nothing else does.
	if kind ~= "cdata" or not ffi.istype(ELEMENT, value) then
		error("Cannot convert value to Element: " .. tostring(value), 2)
	end

	---@cast value wonderland.Element

	-- Checked here rather than where it is read, because this is where an element of an
	-- older frame arrives: it would otherwise be linked into the tree and read as whatever
	-- the frame that owns the slot has put there.
	check(value)

	return value
end

---@param value wonderland.IntoElement
---@return wonderland.Element
function element.from(value)
	return intoElement(value)
end

--- Adds one child after another, both as the indices they are: the index nought is the first child
--- rather than a child that is nothing, which is what keeps the value the loop walks along a number
--- the whole way round.
---
--- The last child is kept on the element as it is added rather than found by walking the chain when
--- the next one arrives: a box given its children a call at a time -- the row that adds a name and
--- then a number -- would otherwise walk the chain a call, and a walk of a chain is a loop the
--- recorder gives up on where it is called from the loop a view builds its tree in.
---@param parent wonderland.Element
---@param after number # The index of the child it follows, nought for the first
---@param child wonderland.Element
local function link(parent, after, child)
	if after == 0 then
		parent.childFirst = child.index
	else
		local previous = pointers[after]
		if previous == nil then error("the preceding child is missing") end
		previous.nextSibling = child.index
	end

	parent.childLast = child.index
	parent.childCount = parent.childCount + 1

	return child.index
end

--- Adds one value after another as children: a table is a list and is taken apart, anything else is
--- one child of its own.
---
--- A function rather than a loop written into `children`, because the walk of a list is a loop, and
--- a loop written into `children` is one inside whatever loop the view is building its tree in --
--- which is a trace the recorder gives up on. A call of its own is a loop it can record.
---@param parent wonderland.Element
---@param after number # The index of the child it follows, nought for the first
---@param value wonderland.IntoElement | wonderland.IntoElement[]
---@return number # The last child it added, which is what the next value follows
local function addValue(parent, after, value)
	if type(value) == "table" then
		---@type wonderland.IntoElement[]
		local list = value

		for at = 1, #list do
			after = link(parent, after, intoElement(list[at]))
		end

		return after
	end

	return link(parent, after, intoElement(value))
end

-- ────────────────────────────────────────────────────────────────
-- the calls
-- ────────────────────────────────────────────────────────────────

--- What it looks like and how it lays out. One style can be shared by every element
--- that should look the same, and the same style written twice is interned once.
---@param value wonderland.StyleBuilder | wonderland.Style
---@return wonderland.Element
---@param self wonderland.Element
function methods:style(value)
	if self.frame ~= frame then
		error(
			"This element was made in an earlier frame: an element is built by the view function and used in the repaint it was built for"
		)
	end
	self.baseStyle = style.intern(value)

	return self
end

--- Used instead of the base style while the pointer is over the element. Changing how
--- the element looks costs a repaint but no upload, since the frame is compared before
--- the gpu is given it. Text is measured before this is known, so a hover style that
--- names a font does not re-measure the line.
---@param value wonderland.StyleBuilder | wonderland.Style
---@return wonderland.Element
---@param self wonderland.Element
function methods:hover(value)
	check(self)
	self.hoverStyle = style.intern(value)

	return self
end

--- Used instead of the base style while the pointer is held down on the element.
---@param value wonderland.StyleBuilder | wonderland.Style
---@return wonderland.Element
---@param self wonderland.Element
function methods:active(value)
	check(self)
	self.activeStyle = style.intern(value)

	return self
end

---@param value wonderland.StyleBuilder | wonderland.Style
---@return wonderland.Element
---@param self wonderland.Element
function methods:focus(value)
	check(self)
	self.focusStyle = style.intern(value)

	return self
end

--- Adds children, in the order they are given. A string becomes a text element, and a
--- table of elements is taken apart, so a list built in a loop can be passed as one.
---@param self wonderland.Element
---@param ... wonderland.IntoElement | wonderland.IntoElement[]
---@return wonderland.Element
function methods:children(...)
	-- The frame check is written out rather than called: every element of every frame goes through
	-- this and `style`, and a call for a comparison is a call the interpreter makes per element.
	if self.frame ~= frame then
		error(
			"This element was made in an earlier frame: an element is built by the view function and used in the repaint it was built for"
		)
	end

	-- The child the next one follows: kept on the element as children are added, so a box given
	-- its children a call at a time costs no walk of the chain it already has.
	local after = self.childLast

	-- How many values were given is read once and each is added by a call of its own. Written out
	-- rather than walked by `select(index, ...)`, because a vararg loop is a function the recorder
	-- blacklists -- and this one builds the tree of every frame, so blacklisting it is every view
	-- running in the interpreter. Eight is more children than a call is written out for; a screen
	-- that passes more walks them, which is the same walk the calls above make without a loop.
	local given = select("#", ...)

	if given == 1 then
		local first = ...
		addValue(self, after, first)
	elseif given == 2 then
		local first, second = ...
		after = addValue(self, after, first)
		addValue(self, after, second)
	elseif given == 3 then
		local first, second, third = ...
		after = addValue(self, after, first)
		after = addValue(self, after, second)
		addValue(self, after, third)
	elseif given == 4 then
		local first, second, third, fourth = ...
		after = addValue(self, after, first)
		after = addValue(self, after, second)
		after = addValue(self, after, third)
		addValue(self, after, fourth)
	elseif given == 5 then
		local first, second, third, fourth, fifth = ...
		after = addValue(self, after, first)
		after = addValue(self, after, second)
		after = addValue(self, after, third)
		after = addValue(self, after, fourth)
		addValue(self, after, fifth)
	elseif given == 6 then
		local first, second, third, fourth, fifth, sixth = ...
		after = addValue(self, after, first)
		after = addValue(self, after, second)
		after = addValue(self, after, third)
		after = addValue(self, after, fourth)
		after = addValue(self, after, fifth)
		addValue(self, after, sixth)
	elseif given == 7 then
		local first, second, third, fourth, fifth, sixth, seventh = ...
		after = addValue(self, after, first)
		after = addValue(self, after, second)
		after = addValue(self, after, third)
		after = addValue(self, after, fourth)
		after = addValue(self, after, fifth)
		after = addValue(self, after, sixth)
		addValue(self, after, seventh)
	elseif given == 8 then
		local first, second, third, fourth, fifth, sixth, seventh, eighth = ...
		after = addValue(self, after, first)
		after = addValue(self, after, second)
		after = addValue(self, after, third)
		after = addValue(self, after, fourth)
		after = addValue(self, after, fifth)
		after = addValue(self, after, sixth)
		after = addValue(self, after, seventh)
		addValue(self, after, eighth)
	else
		local values = { ... }

		for index = 1, given do
			local value = values[index]
			if value == nil then error("a child of the element is missing") end
			after = addValue(self, after, value)
		end
	end

	return self
end

---@param name string
---@return wonderland.Element
---@param self wonderland.Element
function methods:named(name)
	check(self)
	self.name = pushString(name)

	return self
end

--- Anything the element wants to carry: the message a click sends, a row's own data.
---@param value unknown
---@return wonderland.Element
---@param self wonderland.Element
function methods:data(value)
	check(self)
	dataCount = dataCount + 1
	data[dataCount] = value
	self.userdata = dataCount

	return self
end

---@generic T
---@param message T
---@return wonderland.Element
---@param self wonderland.Element
function methods:onMouseMove(message)
	check(self)
	self.onmousemove = pushCallback(message)

	return self
end

---@generic T
---@param message T
---@return wonderland.Element
---@param self wonderland.Element
function methods:onClick(message)
	check(self)
	self.onclick = pushCallback(message)

	return self
end

--- What the box draws in answer to a press -- a ripple, a flash, the start of a drag of its own.
--- It is told where the press landed, how big the box is, and whether a finger made it, and it is
--- told before the click message is sent: a press that opens a page still shows its feedback on
--- the frame that follows.
---
--- The handler answers nothing. A click answers with the message the app is told, and this is the
--- feedback that comes before it rather than a second click: a box with a click of its own takes
--- both, and one with only this still answers the pointer where a style says it does.
---
---   div():onPress(function(x, y, width, height, touch)
---       ripple.press(x, y, width, height, touch)
---   end)
---@param cons wonderland.PressHandler
---@return wonderland.Element
---@param self wonderland.Element
function methods:onPress(cons)
	check(self)
	self.onpress = pushCallback(cons)

	return self
end

--- What the box is told when that press ends: it is over, and whatever it drew may stop. It is
--- asked where the button was let go of, so a press dragged off the box ends where the box is no
--- longer under it.
---@param cons fun()
---@return wonderland.Element
---@param self wonderland.Element
function methods:onPressEnd(cons)
	check(self)
	self.onpressend = pushCallback(cons)

	return self
end

---@generic T
---@param cons fun(x: number, y: number, elementWidth: number, elementHeight: number, modifiers: winit.KeyModifiers?): T?
---@return wonderland.Element<T>
---@param self wonderland.Element<T>
function methods:onMouseDown(cons)
	check(self)
	self.onmousedown = pushCallback(cons)

	return self
end

---@generic T
---@param message T
---@return wonderland.Element
---@param self wonderland.Element
function methods:onMouseUp(message)
	check(self)
	self.onmouseup = pushCallback(message)

	return self
end

---@generic T
---@param message T
---@return wonderland.Element
---@param self wonderland.Element
function methods:onDoubleClick(message)
	check(self)
	self.ondblclick = pushCallback(message)

	return self
end

--- What a box that scrolls does about being scrolled: the wheel over it, and its own bar being
--- dragged.
---
--- The handler is asked with one of two things and answers with one message, which is what the app
--- is told: `by` is how far a wheel asks the content to move, and `to` is where a bar dragged puts
--- it, an absolute distance into the content. Which one is not nothing is what says which it was,
--- and the app is what holds the offset, so it is the app that clamps it -- see `:scroll`.
---
---   div():scroll(self.offset)
---       :onScroll(function(by, to)
---           return { type = "scroll", by = to or (by or 0) * ROW_STEP }
---       end)
---
--- A message given instead of a handler is the answer as it is, which is what a box with nothing to
--- work out about it wants.
---@generic T
---@param cons wonderland.ScrollHandler<T>
---@return wonderland.Element<T>
---@param self wonderland.Element<T>
function methods:onScroll(cons)
	check(self)
	self.onscroll = pushCallback(cons)

	return self
end

--- The button that is not the left one, which is what a menu is opened with: a context menu. The
--- handler is asked with where in the box it was pressed, how large the box is, and which
--- modifiers were held; a message given instead is the answer as it is.
---
--- A press with this button is not a click: what answers a click is not told about it, and it does
--- not move the keyboard either -- a menu is opened where the pointer is, and the field that had
--- the caret keeps it.
---@generic T
---@param cons wonderland.ContextMenuHandler<T> | table<string, T>
---@return wonderland.Element<T>
---@param self wonderland.Element<T>
function methods:onContextMenu(cons)
	check(self)
	self.oncontextmenu = pushCallback(cons)

	return self
end

--- Files dropped on the window, where they landed in this box: what a window that takes a track
--- from a file manager is. The paths are the whole of what a platform hands over -- a window is
--- given a list of files, not the bytes of them -- and what it does with them is the app's.
---
---   div():style(PANE):onDrop(function(paths)
---       return { type = "add", paths = paths }
---   end)
---
--- A drop goes to the innermost box under the pointer that asked for one, and a window with no box
--- for it is one the app hears about itself: see `App:event`, which is handed the event with its
--- paths when no element claimed it.
---@generic T
---@param cons wonderland.DropHandler<T>
---@return wonderland.Element<T>
---@param self wonderland.Element<T>
function methods:onDrop(cons)
	check(self)
	self.ondrop = pushCallback(cons)

	return self
end

--- What this box draws itself, which is what a shape that is not a box is drawn with.
---
---   div():style(METER):canvas(function(canvas)
---       canvas:rect(0, canvas.height - level, canvas.width, level, "#3b82f6")
---   end)
---
--- The draw is handed a `wonderland.Canvas` -- a box as wide and as tall as the room this element's
--- padding and border leave, in whole pixels from its top left corner -- and what it draws goes
--- into the frame in this element's place: over what is under the element, under its own text and
--- its children, and cut by the pane the element is in. It is called for every frame the screen is
--- drawn in, so what it draws is whatever the app's state is at that moment. See
--- `wonderland.Canvas` for the shapes there are, and `wonderland.plugin.Render:target` for a
--- picture an app's shader drew, which is what a texture of its own is shown by.
---@param draw fun(canvas: wonderland.Canvas)
---@return wonderland.Element
---@param self wonderland.Element
function methods:canvas(draw)
	check(self)
	self.oncanvas = pushCallback(draw)

	return self
end

--- How far a box's content is scrolled up. It is what an app keeps, because it is state: the
--- library clips the box to itself, moves the content by this much, and answers a click by what
--- it lands on, and how far is up to the app -- which is what the wheel does, and where a scroll
--- bar is drawn from. A box that scrolls and does not clip would draw its content over whatever
--- is under it, so the two are one call.
---@param offset number
---@return wonderland.Element
---@param self wonderland.Element
function methods:scroll(offset)
	check(self)
	self.flags = bit.bor(self.flags, element.SCROLLS)
	self.scrollOffset = offset or 0

	return self
end

--- Shows only what is inside the box, following its rounded corners, without making it a pane
--- that a wheel or a scroll bar can move. The clip is for decoration -- a picture mosaic whose
--- tiles should not spill past its radius.
---@return wonderland.Element
---@param self wonderland.Element
function methods:clip()
	check(self)
	self.flags = bit.bor(self.flags, element.CLIPS)

	return self
end

--- Takes the pointer for itself: while it is under the pointer, nothing painted below it is hovered,
--- pressed, wheeled, dragged, dropped on or asked for a context menu. Everything it holds is still
--- above it in the paint order, so a layer that covers the window and a panel inside it behave the
--- way a modal screen does: the panel works, and the page under the layer does not.
---
--- What counts as below is the same order the painter uses -- the highest z first, and among boxes
--- at one z the one painted later -- so a box above the layer stays as live as it was.
---@return wonderland.Element
---@param self wonderland.Element
function methods:blockPointer()
	check(self)
	self.flags = bit.bor(self.flags, element.BLOCKS)

	return self
end

---@class wonderland.InputOpts<T>
---@field name string
---@field value string
---@field multiline boolean? # Whether return should break the line instead of submitting it
---@field maxLines number? # The most lines it holds: return does nothing at the end of them
---@field grow boolean? # Whether the box is as tall as what is typed into it, up to `maxLines`
---@field oninput fun(value: string): T
---@field onsubmit? fun(value: string): T

--- Takes the keyboard, and sends what is typed. It is called `input` rather than `textInput`
--- because a field of an element is read before a call is asked for, and it is the call an app
--- makes. With `multiline` the field is a paragraph: return breaks the line rather than sending
--- it, and control with return is what sends it.
---
--- A paragraph grows downwards as it fills up, which is a box that would have to be sized for
--- everything it might hold: `maxLines` is how many lines it takes before it stops, and `grow`
--- is the box following what is in it. A field of one line is unaffected by both.
---@generic T
---@param opts wonderland.InputOpts<T>
---@return wonderland.Element
---@param self wonderland.Element
function methods:input(opts)
	check(self)
	self.flags = bit.bor(self.flags, element.TEXT_INPUT)

	if opts.multiline then
		self.flags = bit.bor(self.flags, element.MULTILINE)
	end

	if opts.grow then
		self.flags = bit.bor(self.flags, element.GROWS)
	end

	self.maxLines = opts.maxLines or 0
	self.name = pushString(opts.name)
	self.inputValue = pushString(opts.value or "")
	self.oninput = pushCallback(opts.oninput)
	self.onsubmit = pushCallback(opts.onsubmit)

	return self
end

---@class wonderland.SliderOpts<T>
---@field value number # Where the slider is, as a number between the two ends of it
---@field min number? # The value at the left end, nought by default
---@field max number? # And the one at the right end, one by default
---@field onchange fun(value: number): T

--- A slider: the box reports where in it the pointer was pressed and dragged, in pixels, as the
--- value between `min` and `max` that sits there. What is drawn -- a track, a filled part, a
--- nub -- is the app's, as the look of a field is: an element here is a box and how it behaves.
---
---   local value = 0.4
---
---   div():style(track):slider({ value = value, onchange = function(now) return { type = "volume", value = now } end })
---     :children({
---       div():style(fill):wrel(value),
---       div():style(nub):thumb(),
---     })
---
--- The nub is the app's too, and is a child of the slider marked with `:thumb()`: the layout puts
--- it where the value is, which is the only part of a slider an app cannot lay out itself, since
--- it cannot know how wide the box the slider was given came out.
---@generic T
---@param opts wonderland.SliderOpts<T>
---@return wonderland.Element
---@param self wonderland.Element
function methods:slider(opts)
	check(self)
	self.flags = bit.bor(self.flags, element.SLIDE)
	self.sliderValue = opts.value
	self.min, self.max = opts.min or 0, opts.max or 1
	self.onchange = pushCallback(opts.onchange)

	return self
end

--- A box dragged in both ways at once: a colour's square, a map, a pad. It is told where the pointer
--- is from the press until the button is let go of, wherever the pointer goes meanwhile: outside the
--- box it is told the nearest point of it. A finger dragging in it is not scrolling what it is in.
---
---   div():style(pad):onDrag(function(x, y, width, height)
---     return { type = "aim", x = x / width, y = y / height }
---   end)
---@generic T
---@param cons fun(x: number, y: number, elementWidth: number, elementHeight: number): T?
---@return wonderland.Element<T>
---@param self wonderland.Element<T>
function methods:onDrag(cons)
	check(self)
	self.flags = bit.bor(self.flags, element.DRAGS)
	self.onchange = pushCallback(cons)

	return self
end

---@class wonderland.ResizeOpts<T>
---@field edge "right" | "left" | "top" | "bottom" # Which edge of the box is dragged, and which way it grows
---@field grab number? # How near that edge a press counts as being on it, four pixels by default
---@field min number? # The least the box can be sized to, nought by default
---@field max number? # And the most, without end by default
---@field onchange fun(size: number): T

--- What edges are called, as the numbers an element keeps them as.
---@type table<string, integer>
local EDGES = {
	right = element.EDGE_RIGHT,
	left = element.EDGE_LEFT,
	top = element.EDGE_TOP,
	bottom = element.EDGE_BOTTOM
}

--- A box a press near one of its edges resizes: what is reported is how big the box has been asked
--- to be, in pixels, which is the size it was when it was grabbed and how far the pointer has moved
--- since -- the way a slider reports the value the pointer sits at rather than a difference. What
--- the box is drawn as is the app's: it says the size in the style of whatever it is resizing, and
--- the frame after the message is the one that is that size.
---
---   local wide = 240
---
---   div():style(sidebar:width(wide)):resize({
---     edge = "right",
---     min = 120,
---     max = 480,
---     onchange = function(size) return { type = "sidebar", size = size } end,
---   })
---
--- The edge is grabbed inside the box rather than outside it, so a handle is a box of its own that
--- is as wide as it should be grabbed by, and one element per edge where a box is resized by two
--- of them. A box with no edge of its own -- a pane that fills what it is given -- has no size to
--- change: what is resized is the size the style of the box says.
---@generic T
---@param opts wonderland.ResizeOpts<T>
---@return wonderland.Element
---@param self wonderland.Element
function methods:resize(opts)
	check(self)
	local edge = EDGES[opts.edge]

	if edge == nil then
		error("resize: edge is one of right, left, top or bottom, not " .. tostring(opts.edge), 2)
	end

	self.flags = bit.bor(self.flags, element.RESIZE)
	self.resizeEdge = edge
	self.resizeGrab = opts.grab or 4
	self.min, self.max = opts.min or 0, opts.max or math.huge
	self.onchange = pushCallback(opts.onchange)

	return self
end

--- Marks an element as a slider's nub, which is where the slider puts it: across the box less the
--- nub itself, so the nub's ends are the ends of the slider. Anywhere but inside a slider it is a
--- flag nothing reads, and the element stays where the layout stacked it.
---@return wonderland.Element
---@param self wonderland.Element
function methods:thumb()
	check(self)
	self.flags = bit.bor(self.flags, element.THUMB)

	return self
end

-- A style is built the same way, so sty() is reached through here rather than making
-- every caller require two modules.
element.sty = style.new

-- ────────────────────────────────────────────────────────────────
-- what the frame's values are, by handle
-- ────────────────────────────────────────────────────────────────

-- The arrays themselves, so a pass over a screen reads a handle where it wants the value
-- and pays no call for it. They are the same tables every frame: what changes is how far
-- into them the frame has written.
---@type string[]
element.strings = strings
---@type wonderland.Element.Handler[]
element.handlers = handlers
---@type unknown[]
element.messages = messages
---@type wonderland.font.Run[]
element.runs = runs
---@type unknown[]
element.data = data
---@type wonderland.Element[]
element.pointers = pointers

--- A measured line, kept for this frame, and the handle an element holds of it. A run is
--- interned by the font that measured it, so measuring the same line again is a lookup.
---@param run wonderland.font.Run
---@return number
function element.pushRun(run)
	runCount = runCount + 1

	if runCount > runInfoCapacity then
		local capacity = runInfoCapacity

		while capacity < runCount do
			capacity = capacity * 2
		end

		local wider = ffi.new("wl_run_info[?]", capacity)
		ffi.copy(wider, runInfo, (runCount - 1) * RUN_INFO_SIZE)
		runInfo, runInfoCapacity = wider, capacity
		element.runInfo = runInfo
	end

	runs[runCount] = run

	local info = runInfo[runCount - 1]
	info.width = run.width
	info.height = run.height
	info.id = run.id
	info.lineCount = run.lineCount

	return runCount
end

--- How many measured lines this frame has pushed: the handles the C build reads its run
--- info from are one to this.
---@return number
function element.runCount()
	return runCount
end

--- Says what an element draws, for a tree measured by hand rather than by the text
--- plugin: a test laying a line out without a font.
---@param self wonderland.Element
---@param run wonderland.font.Run
function element.setRun(self, run)
	check(self)
	self.run = element.pushRun(run)
end

--- The measured line an element draws, if it draws one.
---@param self wonderland.Element
---@return wonderland.font.Run?
function element.runOf(self)
	return self.run ~= 0 and runs[self.run] or nil
end

--- What the pointer is doing to an element, which is what the layout picks a style by.
---@param self wonderland.Element
---@param on boolean
function element.hovering(self, on)
	self.flags = on and bit.bor(self.flags, element.HOVERED) or bit.band(self.flags, bit.bnot(element.HOVERED))
end

---@param self wonderland.Element
---@param on boolean
function element.pressing(self, on)
	self.flags = on and bit.bor(self.flags, element.PRESSED) or bit.band(self.flags, bit.bnot(element.PRESSED))
end

--- The line an element draws, if it draws one.
---@param self wonderland.Element
---@return string?
function element.textOf(self)
	return self.text ~= 0 and strings[self.text] or nil
end

--- The element's own name, if it has one.
---@param self wonderland.Element
---@return string?
function element.nameOf(self)
	return self.name ~= 0 and strings[self.name] or nil
end

--- What has been typed into an element that takes typing.
---@param self wonderland.Element
---@return string
function element.inputOf(self)
	return self.inputValue ~= 0 and strings[self.inputValue] or ""
end

--- Whatever the app carries on an element.
---@param self wonderland.Element
---@return unknown
function element.dataOf(self)
	return self.userdata ~= 0 and data[self.userdata] or nil
end

-- ────────────────────────────────────────────────────────────────
-- memo
-- ────────────────────────────────────────────────────────────────

-- The C library's restore of a kept subtree, put here by layout.lua, which loads the library.
---@type wonderland.Native.Restore?
element.restore = nil

-- What a frame may leave out of a cached subtree: the pointer state is put on the slots
-- after the view has built them, and cached bytes are the view's own.
local TRANSIENT_FLAGS = element.HOVERED + element.PRESSED + element.FOCUSED
local MEMO_CHECK = os.getenv("WL_MEMO_CHECK") == "1"

-- `memo` builds a subtree once and restores a copy of it in later frames whose key and
-- version have not changed. The elements of a subtree are contiguous in the arena and its
-- values are contiguous slices of the frame's arrays, so a restore copies the bytes, rebases
-- the handles and links, and leaves what runs measure alone to measure.
--
-- The builder must only make the subtree it returns: an element made outside the call and
-- linked in would have an index outside the range the restore copies, and the entry is not
-- cached. Runs are not memoized -- the text measure still walks the restored tree -- and a
-- subtree with a text input is never cached, since typing and focus are state of the frame.

local checkStack = {}
local compareLeft, compareRight = {}, {}
local childLeft, childRight = {}, {}

---@param last number
local function reserveSlots(last)
	if last > pointerCount then
		for slot = pointerCount + 1, last do
			local block = bit.rshift(slot - 1, SHIFT) + 1
			pointers[slot] = ensureBlock(block)[bit.band(slot - 1, MASK)]
		end

		pointerCount = last
	end
end

-- A copy of whole elements, addressed in elements rather than bytes: the arena is a set of
-- blocks that are not one memory range, so a snapshot or restore copies it a block at a time.
---@param destination unknown
---@param destinationOffset number
---@param source unknown
---@param sourceOffset number
---@param count number
local function copyElements(destination, destinationOffset, source, sourceOffset, count)
	local destinationBytes = ffi.cast("uint8_t *", destination)
	local sourceBytes = ffi.cast("uint8_t *", source)
	ffi.copy(destinationBytes + destinationOffset * SIZE, sourceBytes + sourceOffset * SIZE, count * SIZE)
end

---@param handle number
---@param before number
---@param after number
---@return boolean
local function handleInRange(handle, before, after)
	return handle == 0 or (handle > before and handle <= after)
end

---@param item wonderland.Element
---@param stringBefore number
---@param stringAfter number
---@param callbackBefore number
---@param callbackAfter number
---@param dataBefore number
---@param dataAfter number
---@return boolean
local function handlesInRange(item, stringBefore, stringAfter, callbackBefore, callbackAfter, dataBefore,
	dataAfter)
	if not handleInRange(item.text, stringBefore, stringAfter)
		or not handleInRange(item.name, stringBefore, stringAfter)
		or not handleInRange(item.inputValue, stringBefore, stringAfter) then
		return false
	end

	if not (handleInRange(item.onclick, callbackBefore, callbackAfter)
		and handleInRange(item.onmousemove, callbackBefore, callbackAfter)
		and handleInRange(item.onmousedown, callbackBefore, callbackAfter)
		and handleInRange(item.onmouseup, callbackBefore, callbackAfter)
		and handleInRange(item.ondblclick, callbackBefore, callbackAfter)
		and handleInRange(item.oninput, callbackBefore, callbackAfter)
		and handleInRange(item.onsubmit, callbackBefore, callbackAfter)
		and handleInRange(item.onchange, callbackBefore, callbackAfter)
		and handleInRange(item.onpress, callbackBefore, callbackAfter)
		and handleInRange(item.onpressend, callbackBefore, callbackAfter)
		and handleInRange(item.onscroll, callbackBefore, callbackAfter)
		and handleInRange(item.oncontextmenu, callbackBefore, callbackAfter)
		and handleInRange(item.ondrop, callbackBefore, callbackAfter)
		and handleInRange(item.oncanvas, callbackBefore, callbackAfter)) then
		return false
	end

	return handleInRange(item.userdata, dataBefore, dataAfter)
end

---@param result wonderland.Element
---@param elementStart number
---@param elementEnd number
---@param stringBefore number
---@param stringAfter number
---@param callbackBefore number
---@param callbackAfter number
---@param dataBefore number
---@param dataAfter number
---@return boolean
local function subtreeIsCacheable(result, elementStart, elementEnd, stringBefore, stringAfter, callbackBefore,
	callbackAfter, dataBefore, dataAfter)
	local rootIndex = result.index
	if rootIndex < elementStart or rootIndex > elementEnd then
		return false
	end

	local total = elementEnd - elementStart + 1
	local top = 1
	local pushed = 1
	checkStack[1] = result

	while top > 0 do
		local item = checkStack[top]
		top = top - 1

		if bit.band(item.flags, element.TEXT_INPUT) ~= 0 then
			return false
		end

		if not handlesInRange(item, stringBefore, stringAfter, callbackBefore, callbackAfter, dataBefore, dataAfter) then
			return false
		end

		local last = item.childLast
		if last ~= 0 and (last < elementStart or last > elementEnd) then
			return false
		end

		local child = item.childFirst
		if child ~= 0 then
			while child ~= 0 do
				if child < elementStart or child > elementEnd then
					return false
				end

				if pushed == total then
					return false
				end

				pushed = pushed + 1
				local childItem = pointers[child]
				if childItem == nil then
					return false
				end

				top = top + 1
				checkStack[top] = childItem
				child = childItem.nextSibling
			end
		end
	end

	return true
end

---@param first number
---@param last number
---@param rootIndex number
---@return unknown, number
local function snapshotElements(first, last, rootIndex)
	local length = last - first + 1
	local snapshot = ffi.new("wl_element[?]", length)
	local copied = 0

	while copied < length do
		local slot = first + copied
		local block = bit.rshift(slot - 1, SHIFT) + 1
		local offset = bit.band(slot - 1, MASK)
		local chunk = BLOCK - offset
		if chunk > length - copied then
			chunk = length - copied
		end

		copyElements(snapshot, copied, blocks[block], offset, chunk)
		copied = copied + chunk
	end

	local rootRel = rootIndex - first

	for index = 0, length - 1 do
		local item = snapshot[index]
		local flags = item.flags
		local transient = bit.band(flags, TRANSIENT_FLAGS)
		if transient ~= 0 then
			item.flags = flags - transient
		end

		-- What a run was measured into is not part of the subtree: the measure still walks
		-- a restored tree every frame, and a stale handle here would draw another frame's line.
		item.run = 0
		item.valueRun = 0

		-- The parent links the root after the builder has returned, so its sibling is always
		-- the parent's to write; keeping last frame's would link it to a sibling that is gone.
		if index == rootRel then
			item.nextSibling = 0
		end
	end

	return snapshot, rootRel
end

---@param handle number
---@return string?
local function stringValue(handle)
	if handle == 0 then
		return nil
	end

	return strings[handle]
end

---@param handle number
---@return unknown
local function callbackValue(handle)
	if handle == 0 then
		return nil
	end

	local handler = handlers[handle]
	if handler ~= nil then
		return handler
	end

	return messages[handle]
end

---@param handle number
---@return unknown
local function dataValue(handle)
	if handle == 0 then
		return nil
	end

	return data[handle]
end

-- A handler is a closure the view makes again on every build, so two handlers are compared by
-- what they are -- both functions -- rather than by identity; messages and data are compared
-- by value, tables recursively, since the view may make an equal table again.
---@param left unknown
---@param right unknown
---@param seen table<table<unknown, unknown>, table<unknown, unknown>>?
---@return boolean
local function valuesEqual(left, right, seen)
	if left == right then
		return true
	end

	local kind = type(left)
	if kind ~= type(right) then
		return false
	end

	if kind == "function" then
		return true
	end

	if kind ~= "table" then
		return false
	end

	---@cast left table<unknown, unknown>
	---@cast right table<unknown, unknown>
	if seen == nil then
		seen = {}
	end

	local known = seen[left]
	if known ~= nil then
		return known == right
	end

	seen[left] = right

	for key, value in pairs(left) do
		if not valuesEqual(value, right[key], seen) then
			return false
		end
	end

	for key in pairs(right) do
		if left[key] == nil then
			return false
		end
	end

	return true
end

---@param left wonderland.Element
---@param right wonderland.Element
---@return string?
local function findMemoDifference(left, right)
	local top = 1
	compareLeft[1] = left
	compareRight[1] = right

	while top > 0 do
		local leftItem = compareLeft[top]
		local rightItem = compareRight[top]
		top = top - 1

		if leftItem == nil or rightItem == nil then
			error("the memo compare stack lost an element")
		end

		if leftItem.baseStyle ~= rightItem.baseStyle then
			return "baseStyle"
		end

		if leftItem.hoverStyle ~= rightItem.hoverStyle then
			return "hoverStyle"
		end

		if leftItem.activeStyle ~= rightItem.activeStyle then
			return "activeStyle"
		end

		if leftItem.focusStyle ~= rightItem.focusStyle then
			return "focusStyle"
		end

		local leftFlags = leftItem.flags - bit.band(leftItem.flags, TRANSIENT_FLAGS)
		local rightFlags = rightItem.flags - bit.band(rightItem.flags, TRANSIENT_FLAGS)
		if leftFlags ~= rightFlags then
			return "flags"
		end

		if leftItem.scrollOffset ~= rightItem.scrollOffset then
			return "scrollOffset"
		end

		if leftItem.maxLines ~= rightItem.maxLines then
			return "maxLines"
		end

		if leftItem.sliderValue ~= rightItem.sliderValue then
			return "sliderValue"
		end

		if leftItem.min ~= rightItem.min then
			return "min"
		end

		if leftItem.max ~= rightItem.max then
			return "max"
		end

		if leftItem.resizeEdge ~= rightItem.resizeEdge then
			return "resizeEdge"
		end

		if leftItem.resizeGrab ~= rightItem.resizeGrab then
			return "resizeGrab"
		end

		if leftItem.fontId ~= rightItem.fontId then
			return "fontId"
		end

		if leftItem.childCount ~= rightItem.childCount then
			return "childCount"
		end

		if not valuesEqual(stringValue(leftItem.text), stringValue(rightItem.text), nil) then
			return "text"
		end

		if not valuesEqual(stringValue(leftItem.name), stringValue(rightItem.name), nil) then
			return "name"
		end

		if not valuesEqual(stringValue(leftItem.inputValue), stringValue(rightItem.inputValue), nil) then
			return "inputValue"
		end

		if not valuesEqual(callbackValue(leftItem.onclick), callbackValue(rightItem.onclick), nil) then
			return "onclick"
		end

		if not valuesEqual(callbackValue(leftItem.onmousemove), callbackValue(rightItem.onmousemove), nil) then
			return "onmousemove"
		end

		if not valuesEqual(callbackValue(leftItem.onmousedown), callbackValue(rightItem.onmousedown), nil) then
			return "onmousedown"
		end

		if not valuesEqual(callbackValue(leftItem.onmouseup), callbackValue(rightItem.onmouseup), nil) then
			return "onmouseup"
		end

		if not valuesEqual(callbackValue(leftItem.ondblclick), callbackValue(rightItem.ondblclick), nil) then
			return "ondblclick"
		end

		if not valuesEqual(callbackValue(leftItem.oninput), callbackValue(rightItem.oninput), nil) then
			return "oninput"
		end

		if not valuesEqual(callbackValue(leftItem.onsubmit), callbackValue(rightItem.onsubmit), nil) then
			return "onsubmit"
		end

		if not valuesEqual(callbackValue(leftItem.onchange), callbackValue(rightItem.onchange), nil) then
			return "onchange"
		end

		if not valuesEqual(callbackValue(leftItem.onpress), callbackValue(rightItem.onpress), nil) then
			return "onpress"
		end

		if not valuesEqual(callbackValue(leftItem.onpressend), callbackValue(rightItem.onpressend), nil) then
			return "onpressend"
		end

		if not valuesEqual(callbackValue(leftItem.onscroll), callbackValue(rightItem.onscroll), nil) then
			return "onscroll"
		end

		if not valuesEqual(callbackValue(leftItem.oncontextmenu), callbackValue(rightItem.oncontextmenu), nil) then
			return "oncontextmenu"
		end

		if not valuesEqual(callbackValue(leftItem.ondrop), callbackValue(rightItem.ondrop), nil) then
			return "ondrop"
		end

		if not valuesEqual(callbackValue(leftItem.oncanvas), callbackValue(rightItem.oncanvas), nil) then
			return "oncanvas"
		end

		if not valuesEqual(dataValue(leftItem.userdata), dataValue(rightItem.userdata), nil) then
			return "userdata"
		end

		local count = 0
		local leftChild = leftItem.childFirst
		local rightChild = rightItem.childFirst

		while leftChild ~= 0 and rightChild ~= 0 do
			count = count + 1
			childLeft[count] = pointers[leftChild]
			childRight[count] = pointers[rightChild]
			leftChild = pointers[leftChild].nextSibling
			rightChild = pointers[rightChild].nextSibling
		end

		if leftChild ~= 0 or rightChild ~= 0 then
			return "childCount"
		end

		for index = count, 1, -1 do
			local leftChildItem = childLeft[index]
			local rightChildItem = childRight[index]

			if leftChildItem == nil or rightChildItem == nil then
				error("the memo compare stack lost a child")
			end

			top = top + 1
			compareLeft[top] = leftChildItem
			compareRight[top] = rightChildItem
		end
	end

	return nil
end

--- Puts a kept subtree into the arena from slot `base`, each handle and link moved by how far what it
--- points into has moved since it was kept. The C library does the same where it is loaded.
---@param base number
---@param length number
---@param snapshot unknown
---@param linkDelta number
---@param stringDelta number
---@param callbackDelta number
---@param dataDelta number
local function restoreElements(base, length, snapshot, linkDelta, stringDelta, callbackDelta, dataDelta)
	local copied = 0
	while copied < length do
		local slot = base + copied
		local block = bit.rshift(slot - 1, SHIFT) + 1
		local offset = bit.band(slot - 1, MASK)
		local chunk = BLOCK - offset
		if chunk > length - copied then
			chunk = length - copied
		end

		copyElements(blocks[block], offset, snapshot, copied, chunk)
		copied = copied + chunk
	end

	-- In the common frame every handle and link lands where it was, so the deltas are
	-- nought and the loop only stamps the two fields that change every frame. A base or
	-- handle shift rebases the fields that point at something; nought stays nought, which
	-- is what says a field is not there.
	local rebaseLinks = linkDelta ~= 0
	local rebaseStrings = stringDelta ~= 0
	local rebaseCallbacks = callbackDelta ~= 0
	local rebaseData = dataDelta ~= 0

	for index = 0, length - 1 do
		local item = pointers[base + index]
		if item == nil then
			error("a memoized element is missing from the arena")
		end

		item.index = base + index
		item.frame = frame

		if rebaseLinks then
			local value = item.childFirst
			if value ~= 0 then
				item.childFirst = value + linkDelta
			end

			value = item.childLast
			if value ~= 0 then
				item.childLast = value + linkDelta
			end

			value = item.nextSibling
			if value ~= 0 then
				item.nextSibling = value + linkDelta
			end
		end

		if rebaseStrings then
			local value = item.text
			if value ~= 0 then
				item.text = value + stringDelta
			end

			value = item.name
			if value ~= 0 then
				item.name = value + stringDelta
			end

			value = item.inputValue
			if value ~= 0 then
				item.inputValue = value + stringDelta
			end
		end

		if rebaseCallbacks then
			local value = item.onclick
			if value ~= 0 then
				item.onclick = value + callbackDelta
			end

			value = item.onmousemove
			if value ~= 0 then
				item.onmousemove = value + callbackDelta
			end

			value = item.onmousedown
			if value ~= 0 then
				item.onmousedown = value + callbackDelta
			end

			value = item.onmouseup
			if value ~= 0 then
				item.onmouseup = value + callbackDelta
			end

			value = item.ondblclick
			if value ~= 0 then
				item.ondblclick = value + callbackDelta
			end

			value = item.oninput
			if value ~= 0 then
				item.oninput = value + callbackDelta
			end

			value = item.onsubmit
			if value ~= 0 then
				item.onsubmit = value + callbackDelta
			end

			value = item.onchange
			if value ~= 0 then
				item.onchange = value + callbackDelta
			end

			value = item.onpress
			if value ~= 0 then
				item.onpress = value + callbackDelta
			end

			value = item.onpressend
			if value ~= 0 then
				item.onpressend = value + callbackDelta
			end

			value = item.onscroll
			if value ~= 0 then
				item.onscroll = value + callbackDelta
			end

			value = item.oncontextmenu
			if value ~= 0 then
				item.oncontextmenu = value + callbackDelta
			end

			value = item.ondrop
			if value ~= 0 then
				item.ondrop = value + callbackDelta
			end

			value = item.oncanvas
			if value ~= 0 then
				item.oncanvas = value + callbackDelta
			end
		end

		if rebaseData then
			local value = item.userdata
			if value ~= 0 then
				item.userdata = value + dataDelta
			end
		end
	end
end

--- Builds a subtree and hands it back, reusing the one built last frame for the same key and
--- an equal version.
---
--- The whole subtree the builder makes belongs to the frame and is copied out as a range;
--- what the builder touches outside its call makes the entry uncacheable. A subtree with a
--- text field is never cached: focus and what is typed into it are the frame's state.
---@param key wonderland.MemoKey
---@param version unknown
---@param build fun(): wonderland.IntoElement
---@return wonderland.Element
function element.memo(key, version, build)
	if key == nil then
		error("memo: the key is nil", 2)
	end

	if type(build) ~= "function" then
		error("memo: the builder is not a function", 2)
	end

	local entry = entries[key]

	if entry ~= nil and entry.version == version then
		local base = count + 1
		local length = entry.elementCount
		local last = base + length - 1
		reserveSlots(last)
		count = last

		local stringBase = stringCount
		local stringDelta = stringBase - entry.stringBase
		local stringSlice = entry.strings
		local stringLength = entry.stringCount
		for index = 1, stringLength do
			strings[stringBase + index] = stringSlice[index]
		end
		stringCount = stringBase + stringLength

		local callbackBase = callbackCount
		local callbackDelta = callbackBase - entry.callbackBase
		local callbackSlice = entry.callbacks
		local callbackLength = entry.callbackCount
		for index = 1, callbackLength do
			local value = callbackSlice[index]
			if type(value) == "function" then
				handlers[callbackBase + index] = value
			else
				messages[callbackBase + index] = value
			end
		end
		callbackCount = callbackBase + callbackLength

		local dataBase = dataCount
		local dataDelta = dataBase - entry.dataBase
		local dataSlice = entry.data
		local dataLength = entry.dataCount
		for index = 1, dataLength do
			data[dataBase + index] = dataSlice[index]
		end
		dataCount = dataBase + dataLength

		local linkDelta = base - entry.elementBase

		if element.restore ~= nil then
			element.restore(base, length, frame, linkDelta, stringDelta, callbackDelta, dataDelta, blockPtrs,
				entry.elements)
		else
			restoreElements(base, length, entry.elements, linkDelta, stringDelta, callbackDelta, dataDelta)
		end

		local rootIndex = base + entry.rootRel
		local restoredRoot = pointers[rootIndex]
		if restoredRoot == nil then
			error("the memoized root is missing from the arena")
		end

		if MEMO_CHECK and not entry.isChecking then
			entry.isChecking = true

			local keepCount = count
			local keepStringCount, keepCallbackCount, keepDataCount, keepRunCount =
				stringCount, callbackCount, dataCount, runCount
			local fresh = intoElement(build())
			local difference = findMemoDifference(restoredRoot, fresh)

			-- The scratch build is thrown away so a check run leaves the arena and the value
			-- arrays as the frame's own view left them.
			for index = keepStringCount + 1, stringCount do
				strings[index] = nil
			end

			for index = keepCallbackCount + 1, callbackCount do
				handlers[index] = nil
				messages[index] = nil
			end

			for index = keepDataCount + 1, dataCount do
				data[index] = nil
			end

			for index = keepRunCount + 1, runCount do
				runs[index] = nil
			end

			stringCount, callbackCount, dataCount, runCount =
				keepStringCount, keepCallbackCount, keepDataCount, keepRunCount
			count = keepCount
			entry.isChecking = false

			if difference ~= nil then
				error("memo(" .. tostring(key) .. "): the restored subtree differs from a fresh build at "
					.. difference, 0)
			end
		end

		entry.usedFrame = frame
		return restoredRoot
	end

	local elementStart = count + 1
	local stringBefore, callbackBefore, dataBefore = stringCount, callbackCount, dataCount
	local result = intoElement(build())
	local elementEnd = count
	local stringAfter, callbackAfter, dataAfter = stringCount, callbackCount, dataCount

	local rootIndex = result.index
	local cacheable = rootIndex >= elementStart and rootIndex <= elementEnd
		and subtreeIsCacheable(result, elementStart, elementEnd, stringBefore, stringAfter, callbackBefore,
			callbackAfter, dataBefore, dataAfter)

	if not cacheable then
		if entry ~= nil then
			entries[key] = nil
			entryCount = entryCount - 1
		end

		return result
	end

	local snapshot, rootRel = snapshotElements(elementStart, elementEnd, rootIndex)

	local stringsSlice = {}
	for index = stringBefore + 1, stringAfter do
		stringsSlice[index - stringBefore] = strings[index]
	end

	local callbacksSlice = {}
	for index = callbackBefore + 1, callbackAfter do
		local handler = handlers[index]
		if handler ~= nil then
			callbacksSlice[index - callbackBefore] = handler
		else
			callbacksSlice[index - callbackBefore] = messages[index]
		end
	end

	local dataSlice = {}
	for index = dataBefore + 1, dataAfter do
		dataSlice[index - dataBefore] = data[index]
	end

	if entry == nil then
		entryCount = entryCount + 1
	end

	entries[key] = {
		version = version,
		usedFrame = frame,
		elements = snapshot,
		elementBase = elementStart,
		elementCount = elementEnd - elementStart + 1,
		rootRel = rootRel,
		strings = stringsSlice,
		stringBase = stringBefore,
		stringCount = stringAfter - stringBefore,
		callbacks = callbacksSlice,
		callbackBase = callbackBefore,
		callbackCount = callbackAfter - callbackBefore,
		data = dataSlice,
		dataBase = dataBefore,
		dataCount = dataAfter - dataBefore,
	}

	return result
end

-- Which is what makes an element answer its own calls while a field of it is still read
-- as the number it holds.
ffi.metatype("wl_element", methods)

return element
