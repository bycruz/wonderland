local bit = require("bit")
local ffi = require("ffi")
local UILayout = require("wonderland.layout")
local style = require("wonderland.style")
local utf8 = require("utf8")
local wonderlandElement = require("wonderland.element")
local time = require("wonderland.time")

-- The C hover walk and cut cache are optional, the same way the layout's build and solve
-- are: wonderland works without the package or with one whose struct layout does not
-- agree with its cdef, and falls back to the Lua walk. WL_NATIVE forces or refuses it,
-- the same as the layout dispatch.
local library = UILayout.library
local nativeHover = library ~= nil and library.hover or nil
local nativeCuts = library ~= nil and library.cuts or nil

local NATIVE_ENV = os.getenv("WL_NATIVE")
local FORCE_NATIVE = NATIVE_ENV == "1"
local DISABLE_NATIVE = NATIVE_ENV == "0"
local NATIVE_HOVER_UNDER_JIT = true

-- The elements of this frame, by the index a node holds, and the values an element can
-- only name: a handler, the string it draws. Both are the same arrays every repaint.
local pointers = wonderlandElement.pointers
local strings = wonderlandElement.strings
local handlers = wonderlandElement.handlers
local messages = wonderlandElement.messages
local TEXT_INPUT = wonderlandElement.TEXT_INPUT
local MULTILINE = wonderlandElement.MULTILINE
local SLIDE = wonderlandElement.SLIDE
local DRAGS = wonderlandElement.DRAGS
local RESIZE = wonderlandElement.RESIZE
local BLOCKS = wonderlandElement.BLOCKS
local EDGE_RIGHT, EDGE_LEFT, EDGE_TOP, EDGE_BOTTOM = wonderlandElement.EDGE_RIGHT, wonderlandElement.EDGE_LEFT,
wonderlandElement.EDGE_TOP, wonderlandElement.EDGE_BOTTOM

--- Whether a box at a place in the paint order is under the box that takes the pointer: a lower z,
--- or one z and painted earlier. What is painted after is over it and still reached.
---@param z number
---@param order number
---@param blockZ number
---@param blockOrder number
---@return boolean
local function paintedBelow(z, order, blockZ, blockOrder)
	return z < blockZ or (z == blockZ and order < blockOrder)
end

--- A message the layout sends itself rather than one an app asked for: a field whose input has
--- changed and which is drawn again before the next frame.
---@class wonderland.plugin.Layout.Internal
---@field type "_inputRefresh"

--- Where a node ended up, and which element it is.
---@class wonderland.plugin.Layout.Hit
---@field element wonderland.Element
---@field node wonderland.Node
---@field index number # The node, by the place the screen keeps it in
---@field depth number # How deep in the tree it is, which is what says which of two is innermost
---@field absX number
---@field absY number
---@field z number? # Where it is in the paint order, which is what a blocking box compares against
---@field order number?

-- The nodes are an array, so a walk is an index and an offset rather than a tree of
-- tables. Children are reached through the runs of child indices the layout keeps.

--- A hit and where it stands in the paint order: the highest z wins, and at one z the box painted
--- or collected last wins, which is what keeps a popup above the page under it.
---@class wonderland.plugin.Layout.TopHit: wonderland.plugin.Layout.Hit
---@field z number
---@field order number

---@param screen wonderland.Layout.Screen
---@param index number
---@param x number
---@param y number
---@param parentX number
---@param parentY number
---@param acceptFn? fun(element: wonderland.Element, absX: number, absY: number, node: wonderland.Node): boolean
---@param parentZ? number
---@param state { order: number, blockZ: number?, blockOrder: number }
---@return wonderland.plugin.Layout.TopHit?
local function findElementAtPosition(screen, index, x, y, parentX, parentY, acceptFn, parentZ, state)
	---@type wonderland.Node
	local node = screen:node(index)
	local absX, absY = parentX + node.x, parentY + node.y
	local z = math.max(node.zIndex, parentZ or 0)

	-- A box that scrolls shows only what is inside it, so what is scrolled out of it is not there
	-- to be clicked either.
	if node.scrolls ~= 0 and (x < absX or x > absX + node.width or y < absY or y > absY + node.height) then
		return nil
	end

	state.order = state.order + 1
	local order = state.order

	-- The topmost box that takes the pointer: everything painted below it is out of reach, so the
	-- walk records it and the answer is measured against it once the whole tree has been seen.
	local blockedElement = pointers[node.element]
	if node.visible ~= 0 and blockedElement ~= nil and x >= absX and x <= absX + node.width
	and y >= absY and y <= absY + node.height
	and bit.band(blockedElement.flags, BLOCKS) ~= 0
	and (state.blockZ == nil or z > state.blockZ or (z == state.blockZ and order > state.blockOrder)) then
		state.blockZ, state.blockOrder = z, order
	end

	-- The same rank the painter walks: children after their parent, later siblings after earlier
	-- ones. What is on top is the highest z, and among boxes at one z, the one painted last. A
	-- popup added to the screen last would otherwise lose to the page it covers.
	---@type wonderland.plugin.Layout.TopHit?
	local best = nil

	-- Always recurse into children: relative-positioned children may extend outside their
	-- parent's bounds.
	for at = 0, node.childCount - 1 do
			local child = screen.childIndices[node.firstChild + at - 1]
			---@type wonderland.plugin.Layout.TopHit?
			local found = findElementAtPosition(screen, child, x, y, absX, absY, acceptFn, z, state)

			if found ~= nil and (best == nil or found.z > best.z
			or (found.z == best.z and found.order > best.order)) then
				best = found
			end
		end

	if x >= absX and x <= absX + node.width and y >= absY and y <= absY + node.height then
		local element = pointers[node.element]
		if element == nil then error("the element of a node is missing") end

		-- What a box is given is where it is as well as what it is: which edge of it a point is on
		-- is a question about the two together, and only a predicate that needs it is handed the
		-- four numbers -- see `findResizeEdge`.
		if not acceptFn or acceptFn(element, absX, absY, node) then
			local hit = {
			element = element,
			node = node,
			absX = absX,
			absY = absY,
			z = z,
			order = order,
			} --[[@as wonderland.plugin.Layout.TopHit]]
			if best == nil or z > best.z or (z == best.z and order > best.order) then
				best = hit
			end
		end
	end

	return best
end

--- The topmost box at a point, which is what a press, a release or a resize edge is aimed at.
---@param screen wonderland.Layout.Screen
---@param root number
---@param x number
---@param y number
---@param acceptFn? fun(element: wonderland.Element, absX: number, absY: number, node: wonderland.Node): boolean
---@return wonderland.plugin.Layout.TopHit?
local function findTopmostAt(screen, root, x, y, acceptFn)
	---@type { order: number, blockZ: number?, blockOrder: number }
	local state = { order = 0, blockOrder = 0 }
	---@type wonderland.plugin.Layout.TopHit?
	local found = findElementAtPosition(screen, root, x, y, 0, 0, acceptFn, 0, state)

	-- A box that takes the pointer covers what is painted below it, so a box down there is not the
	-- one a press, a context menu or a drop lands on: the layer is the last thing it reaches.
	if found ~= nil and state.blockZ ~= nil and state.blockOrder ~= nil
	and paintedBelow(assert(found.z), assert(found.order), state.blockZ, state.blockOrder) then
		return nil
	end

	return found
end

-- The walk a pointer move makes: one slot a box it is walking, and one a box the pointer is
-- inside. They are kept beside the module because a move is an event of the pointer, and an array
-- made for one is garbage the frame after has to collect -- a row of a list is found by a walk
-- every time the pointer crosses it.
local hoverStackIndex = ffi.new("uint32_t[?]", 256)
local hoverStackX = ffi.new("double[?]", 256)
local hoverStackY = ffi.new("double[?]", 256)
local hoverStackZ = ffi.new("int32_t[?]", 256)
local hoverHitIndex = ffi.new("uint32_t[?]", 256)
local hoverHitX = ffi.new("double[?]", 256)
local hoverHitY = ffi.new("double[?]", 256)
local hoverHitZ = ffi.new("int32_t[?]", 256)
local hoverHitOrder = ffi.new("uint32_t[?]", 256)
local hoverCapacity = 256
local hoverOut = ffi.new("double[?]", 3)

--- Grows the hover walk's arrays to hold `needed` slots: one slot a box the walk is in, and
--- one a box it found, a tree being no more boxes than the screen has.
---@param needed number
local function reserveHover(needed)
	if needed <= hoverCapacity then
		return
	end

	local capacity = hoverCapacity

	while capacity < needed do
		capacity = capacity * 2
	end

	hoverStackIndex = ffi.new("uint32_t[?]", capacity)
	hoverStackX = ffi.new("double[?]", capacity)
	hoverStackY = ffi.new("double[?]", capacity)
	hoverStackZ = ffi.new("int32_t[?]", capacity)
	hoverHitIndex = ffi.new("uint32_t[?]", capacity)
	hoverHitX = ffi.new("double[?]", capacity)
	hoverHitY = ffi.new("double[?]", capacity)
	hoverHitZ = ffi.new("int32_t[?]", capacity)
	hoverHitOrder = ffi.new("uint32_t[?]", capacity)
	hoverCapacity = capacity
end

--- The boxes a point is inside, as numbers rather than a table of hits: the walk leaves them in
--- `hoverHit*`, in the order the painter reaches them, and what paints over what -- and so what a
--- box that takes the pointer covers -- is worked out by the caller from the z and the order.
---
--- A box that scrolls shows only what is inside it, so a point outside one is inside nothing it
--- holds. Children are reached even where their box is not, since a child positioned relative to
--- its parent may sit outside it and still be drawn.
---
--- The walk is a stack of nodes rather than a call a level, for the same reason the solve is: a
--- call a node is a level the recorder unrolls, and a tree of an album is deeper than it will.
---@param screen wonderland.Layout.Screen
---@param root number
---@param x number
---@param y number
---@return number hits
---@return number blockZ # The z of the box that takes the pointer, nought with none
---@return number blockOrder
local function collectHoverLua(screen, root, x, y)
	-- One slot a box the walk is in, and one a box it found: a tree is no more boxes than the
	-- screen has, so a bigger one grows both arrays.
	reserveHover(screen.count + 1)

	local refs, childIndices = screen.refs, screen.childIndices
	local stackIndex, stackX = hoverStackIndex, hoverStackX
	local stackY, stackZ = hoverStackY, hoverStackZ
	local hitIndex, hitX, hitY = hoverHitIndex, hoverHitX, hoverHitY
	local hitZ, hitOrder = hoverHitZ, hoverHitOrder

	local top = 1
	stackIndex[1] = root
	stackX[1], stackY[1], stackZ[1] = 0, 0, 0

	local hits, order = 0, 0
	local blockZ, blockOrder = 0, 0

	while top > 0 do
		local index = stackIndex[top]
		local givenX, givenY, givenZ = stackX[top], stackY[top], stackZ[top]
		top = top - 1

		local node = refs[index]
		if node == nil then error("a node in the hover walk is missing") end
		local absX, absY = givenX + node.x, givenY + node.y
		local z = node.zIndex > givenZ and node.zIndex or givenZ
		order = order + 1

		local inside = x >= absX and x <= absX + node.width and y >= absY and y <= absY + node.height

		if node.scrolls == 0 or inside then
			local count = node.childCount

			if count > 0 then
				local first = node.firstChild

				for at = count - 1, 0, -1 do
					top = top + 1
					stackIndex[top] = childIndices[first + at - 1]
					stackX[top] = absX
					stackY[top] = absY
					stackZ[top] = z
				end
			end

			if inside then
				hits = hits + 1
				hitIndex[hits] = index
				hitX[hits], hitY[hits] = absX, absY
				hitZ[hits], hitOrder[hits] = z, order

				-- The topmost box that takes the pointer, which what it covers is measured against.
				if node.visible ~= 0 and bit.band(pointers[node.element].flags, BLOCKS) ~= 0
				and (blockOrder == 0 or z > blockZ or (z == blockZ and order > blockOrder)) then
					blockZ, blockOrder = z, order
				end
			end
		end
	end

	return hits, blockZ, blockOrder
end

--- The hover walk in C: the same hits, in the same order, over the FFI arrays directly. The
--- element arena's blocks and count are read here, since C has no table to dereference.
---@param screen wonderland.Layout.Screen
---@param root number
---@param x number
---@param y number
---@return number hits
---@return number blockZ
---@return number blockOrder
local function collectHoverNative(screen, root, x, y)
	if nativeHover == nil then error("the native hover walk was not loaded") end
	reserveHover(screen.count + 1)

	local out = hoverOut
	nativeHover(screen.nodes, screen.childIndices, wonderlandElement.blockPtrs,
		wonderlandElement.count(), hoverStackIndex, hoverStackX, hoverStackY, hoverStackZ,
		hoverHitIndex, hoverHitX, hoverHitY, hoverHitZ, hoverHitOrder, out, root, x, y,
		hoverCapacity)

	return out[0], out[1], out[2]
end

--- What the pointer is over, by the walk the layout dispatch picks.
---@param screen wonderland.Layout.Screen
---@param root number
---@param x number
---@param y number
---@return number hits
---@return number blockZ
---@return number blockOrder
local function collectHover(screen, root, x, y)
	if nativeHover ~= nil and not DISABLE_NATIVE
		and (FORCE_NATIVE or NATIVE_HOVER_UNDER_JIT or not jit.status()) then
		return collectHoverNative(screen, root, x, y)
	end

	return collectHoverLua(screen, root, x, y)
end

--- The chain of boxes a point is inside, from the one at the root to the innermost one that
--- holds it: what a wheel is offered, and what a press on a scroll bar is measured against. A box
--- that scrolls shows only what is inside it, so a point outside one is inside nothing it holds --
--- which is the same answer a click gets.
---@param screen wonderland.Layout.Screen
---@param index number
---@param x number
---@param y number
---@param parentX number
---@param parentY number
---@param depth number
---@param parentZ number?
---@param into wonderland.plugin.Layout.TopHit[]
---@param state { order: number, blockZ: number?, blockOrder: number }
local function chainAtPosition(screen, index, x, y, parentX, parentY, depth, parentZ, into, state)
	local node = screen:node(index)
	local absX, absY = parentX + node.x, parentY + node.y
	local z = math.max(node.zIndex, parentZ or 0)
	local inside = x >= absX and x <= absX + node.width and y >= absY and y <= absY + node.height

	if node.scrolls ~= 0 and not inside then
		return
	end

	state.order = state.order + 1
	local order = state.order

		if inside then
			local element = pointers[node.element]
			if element == nil then error("the element of a node is missing") end

			into[#into + 1] = {
		element = element,
		node = node,
		index = index,
		depth = depth,
		absX = absX,
		absY = absY,
		z = z,
		order = order,
		}

		if node.visible ~= 0 and bit.band(element.flags, BLOCKS) ~= 0
		and (state.blockZ == nil or z > state.blockZ or (z == state.blockZ and order > state.blockOrder)) then
			state.blockZ, state.blockOrder = z, order
		end
	end

	for at = 0, node.childCount - 1 do
			chainAtPosition(screen, screen.childIndices[node.firstChild + at - 1], x, y, absX, absY, depth + 1, z, into,
			state)
		end
end

--- The chain of boxes a point is inside, less the ones a box that takes the pointer covers. It is
--- built as one walk and cut afterwards, since the topmost box over the point may be met after the
--- boxes it covers -- a page is painted before the layer that dims it.
---@param screen wonderland.Layout.Screen
---@param root number
---@param x number
---@param y number
---@return wonderland.plugin.Layout.TopHit[]
local function pointerChain(screen, root, x, y)
	---@type wonderland.plugin.Layout.TopHit[]
	local chain = {}
	---@type { order: number, blockZ: number?, blockOrder: number }
	local state = { order = 0, blockOrder = 0 }

	chainAtPosition(screen, root, x, y, 0, 0, 0, 0, chain, state)

	local blockZ, blockOrder = state.blockZ, state.blockOrder
	if blockZ ~= nil and blockOrder ~= nil then
		local kept = 1
		for at = 1, #chain do
			local hit = chain[at]
			if not paintedBelow(assert(hit.z), assert(hit.order), blockZ, blockOrder) then
				chain[kept] = hit
				kept = kept + 1
			end
		end
		for at = #chain, kept, -1 do
			chain[at] = nil
		end
	end

	return chain
end

--- A scroll bar being dragged: the box it belongs to, how far into the thumb it was taken hold
--- of, and what the box has to say about being scrolled.
---@class wonderland.plugin.Layout.BarDrag
---@field hit wonderland.plugin.Layout.Hit
---@field grab number
---@field thumb number
---@field max number
---@field change unknown

--- Where the pointer is and whether its button is held, which is what an element's hover and
--- active styles are picked from.
---@class wonderland.plugin.Layout.Pointer
---@field x number
---@field y number
---@field pressed boolean

--- A point in a window, which is what a click in a field leaves behind for the ui to place the
--- caret from: the layout knows which field was clicked, and the ui knows where the text of it is.
---@class wonderland.plugin.Layout.Point
---@field x number
---@field y number

---@class wonderland.plugin.Layout.Context
---@field lastPressTime number?
---@field lastPressElement wonderland.Element?
---@field mustDraw boolean?
---@field window wonderland.RenderWindow
---@field ui wonderland.Element?
---@field screen wonderland.Layout.Screen? # The laid out screen
---@field root number?
---@field uploaded boolean? # Whether the gpu has been given a frame for this window yet
---@field asked boolean? # Whether the screen is what asked for the next frame
---@field owed boolean? # Whether a frame it asked for was held back, waiting for the display
---@field framedAt number? # When the last frame of this window went out, on the clock frames are paced by
---@field caretOn boolean? # Whether the caret is drawn in this frame, which is what it blinks
---@field caretAt number? # And when it last came or went
---@field hoverKey number? # The hovered set the frame the gpu has was built with: see `Screen:markPointer`
---@field hoverTag number? # And the other half of it, so two sets that agree on one still differ
---@field hoverElements table<number, number> # And the elements themselves, by the slot each was in
---@field hoverCount number? # How many elements it holds, and whether the button was held with them
---@field hoverPressed boolean?
---@field hoverX number? # Where the pointer was when the set was found, which is what says a frame
---@field hoverY number? # has to ask again what is under it at all: see `Layout:refreshView`
---@field hoverChanged boolean? # Whether the last pointer event changed what is hovered, which owes a frame
---@field pointerDraw boolean? # Whether an element under the pointer draws there, which is a frame without a rebuild
---@field frameCaret boolean? # Whether the frame the gpu was last given drew a caret
---@field frameCaretName string? # The field it was for, and where in it: what says a caret moved
---@field frameCaretLine number?
---@field frameCaretColumn number?
---@field frameCaretFrom number?
---@field frameCaretTo number?
---@field caretBase number? # How many quads the frame's screen is, which is what the caret's is added to
---@field caret wonderland.plugin.UI.Caret? # Where the caret was last placed, and what it is drawn as
---@field presented boolean? # And whether the gpu has drawn one for it
---@field focusedName string?
---@field textInput boolean? # Whether the window was last told to show its on-screen keyboard: see `UI:frame`
---@field modifiers winit.KeyModifiers? # What the keyboard last said was held, which mouse events do not carry
---@field barDrag wonderland.plugin.Layout.BarDrag? # The scroll bar being dragged, while one is
---@field touchScroll { index: number, to: number, at: number }? # Where a finger last dragged a box's content to, which the next move of the drag goes on from
---@field dragging wonderland.plugin.Layout.Drag? # The slider being dragged, while one is
---@field pointer wonderland.plugin.Layout.Pointer? # Where the pointer is, and whether it is held
---@field pointing string? # What the pointer cursor was last set to, nothing for the one a window has
---@field cursorPos number
---@field caretAtEnd boolean? # Whether a focus that named a field still has to put the caret after what it holds
---@field anchorPos number? # The other end of the selection, from nought: nothing where there is none
---@field typed string? # What has been typed into the focused field since the frame that built it
---@field caretClick wonderland.plugin.Layout.Point? # Where a field was clicked, until the ui has placed the caret from it
---@field selectFrom wonderland.plugin.Layout.Point? # Where a selection was started, until the ui has placed its other end
---@field selecting boolean? # Whether the pointer is down in a field, which is what a drag selects with
---@field padDrag wonderland.plugin.Layout.PadDrag? # A box being dragged both ways
---@field selectMoved boolean? # Whether the pointer held in a field has gone further than a click drifts
---@field lastPressField string? # The field the last press was in, by name
---@field selectWord boolean? # A double press in a field, waiting for the ui to place the caret at its point
---@field repeatKey string? # The key held down in the focused field, which is what the library repeats
---@field repeatMods winit.KeyModifiers? # And the modifiers it went down with
---@field repeatAt number? # When the next one of them is due, on the ui's clock: nothing of it means the hold has just begun
---@field repeatTyped string? # And what the key it is repeating types, which is not always the key: see `typedBy`
---@field lastPressX number
---@field lastPressY number

-- How a key that is held repeats: the wait before it starts at all, and how long there is between
-- the ones after it. The wait is what tells one key from a hold of it -- a key that lingers as long
-- as this is a key someone is holding -- so it is the wait a keyboard has for its own repeats rather
-- than anything shorter: a tap that ended up typing twice because a hand was slow to come off the
-- key is a worse thing than a hold that takes half a second to start. A display's own setting is half a second and then a rate slow enough to watch
-- -- twenty-five a second, on a keyboard set up as most are -- so a backspace held down takes a
-- character at a time at a rate the eye follows rather than one that reads as "it is deleting".
--
-- The interval is two frames' time, which is a character every other frame at a display's sixty a
-- second: even to look at, because every one of them lands on a frame that was going to be drawn
-- anyway, and slower than the keyboard's own rate rather than faster -- a hold that takes a line
-- before it can be watched going is a worse thing to do to a field than a slow repeat is. Nought
-- for the interval turns the library's repeat off, and a held key is then whatever the keyboard
-- itself does with it.
local KEY_REPEAT_DELAY = 0.5
local KEY_REPEAT_INTERVAL = 1 / 30

-- The keys a held key repeats, by name: what moves the caret and what takes a character away, which
-- is what is done over and over while one is held down.
local REPEATS = {
backspace = true,
delete = true,
left = true,
right = true,
up = true,
down = true,
}

--- Whether a key is one a hold repeats: what it does is done again and again while it is held, as
--- opposed to what happens once. A character is one of them -- holding a letter is typing it, and
--- what a screen should do with that is tell the field at the rate it can show rather than at the
--- rate the keyboard manages -- and so is what moves the caret or takes a character away. What is
--- not: return, which sends what is in the field, and a chord held with control, which is a command
--- rather than a letter.
---@param key string
---@param modifiers winit.KeyModifiers?
---@param typed string? # What the key types, where it types something: see `typedBy`
local function repeats(key, modifiers, typed)
	if modifiers ~= nil and modifiers.ctrl then
		return false
	end

	if REPEATS[key] then
		return true
	end

	-- A key that types a character is one, whatever it is called: what it does is what a hold does
	-- over and over. A key named at length that types nothing is a key of its own -- an arrow, a
	-- function key, return -- and none of those is a character.
	if typed ~= nil then
		return true
	end

	return key == "space" or (#key == 1 and key:byte(1) >= 32)
end

---@class wonderland.plugin.Layout<Message = unknown>: wonderland.Plugin<Message>
---@field clipboard winit.Clipboard? # Where a paste comes from and a copy goes, where the app has one
---@field textPlugin wonderland.plugin.Text
---@field renderPlugin wonderland.plugin.Render?
---@field view fun(window: wonderland.RenderWindow): wonderland.Element<Message>
---@field contexts table<wonderland.RenderWindow, wonderland.plugin.Layout.Context>
---@field refreshView fun(self: wonderland.plugin.Layout, window: wonderland.RenderWindow)
---@field getCaret fun(self: wonderland.plugin.Layout, window: wonderland.RenderWindow): wonderland.Element?, number?, number?, number?, number?
---@field getInput fun(self: wonderland.plugin.Layout, window: wonderland.RenderWindow): string?, number?
---@field edit fun(self: wonderland.plugin.Layout<Message>, window: wonderland.RenderWindow, from: number, to: number, text: string, cursor: number?): Message | wonderland.plugin.Layout.Internal?
---@field getFocusedId fun(self: wonderland.plugin.Layout, window: wonderland.RenderWindow): string?
---@field setFocus fun(self: wonderland.plugin.Layout, window: wonderland.RenderWindow, id: string?)
---@field getCursorPos fun(self: wonderland.plugin.Layout, window: wonderland.RenderWindow): number
---@field size fun(self: wonderland.plugin.Layout, window: wonderland.RenderWindow): number, number
---@field key fun(self: wonderland.plugin.Layout<Message>, window: wonderland.RenderWindow, key: string, modifiers: winit.KeyModifiers?, typed: string): Message | wonderland.plugin.Layout.Internal?
---@field keyRepeatDelay number # The wait before a held key repeats, in seconds
---@field keyRepeatInterval number # And the time between the repeats after it, nought for none of them
---@field cutCache table<wonderland.Layout.Screen, table<number, wonderland.plugin.Layout.Cut>> # The last cut line per node, by screen
local Layout = {}
Layout.__index = Layout

---@param view fun(window: wonderland.RenderWindow): wonderland.Element
---@param textPlugin wonderland.plugin.Text
---@param view fun(window: wonderland.RenderWindow): wonderland.Element
---@param textPlugin wonderland.plugin.Text
---@param renderPlugin wonderland.plugin.Render? # What a screen is drawn into, which is the size it is laid out at
function Layout.new(view, textPlugin, renderPlugin) ---@return wonderland.plugin.Layout
	return setmetatable({
	view = view,
	contexts = {},
	textPlugin = textPlugin,
	renderPlugin = renderPlugin,
	cutCache = {},
	keyRepeatDelay = KEY_REPEAT_DELAY,
	keyRepeatInterval = KEY_REPEAT_INTERVAL,
	}, Layout)
end

---@param window wonderland.RenderWindow
---@param self wonderland.plugin.Layout
function Layout:register(window)
	---@type wonderland.plugin.Layout.Context
	local ctx = { window = window, focusedName = nil, cursorPos = 0, hoverElements = {}, lastPressX = 0, lastPressY = 0, screen = UILayout.new() }
	self.contexts[window] = ctx
	self:refreshView(window)
end

---@param window wonderland.RenderWindow
---@return string?
---@param self wonderland.plugin.Layout
function Layout:getFocusedId(window)
	local ctx = self.contexts[window]
	return ctx and ctx.focusedName
end

---@param window wonderland.RenderWindow
---@return number
---@param self wonderland.plugin.Layout
function Layout:getCursorPos(window)
	local ctx = self.contexts[window]
	return ctx and ctx.cursorPos or 0
end

---@param window wonderland.RenderWindow
---@param id string?
---@param self wonderland.plugin.Layout
function Layout:setFocus(window, id)
	local ctx = self.contexts[window]
	if not ctx then return end
	ctx.focusedName = id
	ctx.cursorPos = 0
	-- A field focused with no point to put the caret at takes it at the end of what it holds: the
	-- caret is where typing goes on from, and the frame that draws a page's field may not exist yet.
	-- A click in a field is a point of its own and is placed from there, which clears this again.
	ctx.caretAtEnd = id ~= nil
	ctx.typed = nil
	ctx.caretClick = nil
	ctx.selectWord = nil
	ctx.repeatKey, ctx.repeatMods, ctx.repeatAt, ctx.repeatTyped = nil, nil, nil, nil
end

--- Keeps the elements a pointer walk found as the set the next frame marks its tree from, growing
--- the array when a screen brings more of them than the last one did.
---
--- A frame builds the same tree again and hands every element the slot it had in the frame before,
--- so the slot a box under the pointer was in is the slot it is in: what the last solve marked is
--- what the next build marks, until a solve says the pointer is over something else.
---@param ctx wonderland.plugin.Layout.Context
---@param elements table<number, number> # The elements a walk marked, in the order the painter reaches them
---@param count number
local function keepHover(ctx, elements, count)
	local kept = ctx.hoverElements

	-- Slots left from a bigger set are cleared rather than left as the numbers of an earlier
	-- screen's boxes: what a frame reads is the first `count`, and a kept slot past it is a
	-- slot this frame does not have.
	for at = 1, count do
		kept[at] = elements[at]
	end

	for at = count + 1, ctx.hoverCount or 0 do
		kept[at] = nil
	end

	ctx.hoverCount = count
end

---@param window wonderland.RenderWindow
---@param self wonderland.plugin.Layout
function Layout:refreshView(window)
	local ctx = self.contexts[window]

	-- A window that was never registered, or one whose last event has already been handled, has
	-- no screen to solve: asking for a repaint of it is not a reason to fall over.
	if not ctx then
		return
	end

	local screen = assert(ctx.screen)
	local pointer = ctx.pointer
	local width, height = self:size(ctx.window)

	-- What the pointer is over is worked out from the boxes a solve produced, and a style kept for
	-- the pointer may lay an element out differently -- so a frame that uses one has to have it in
	-- the tree before it is built. The frame on screen already answers what the pointer is over
	-- where the pointer has not moved since, and the solve of this frame is what confirms it:
	-- a frame where the pointer is still and nothing draws differently is solved once, which is
	-- most frames and every frame of a benchmark.
	--
	-- A pointer that has moved is still over what it was over in the boxes the frame on screen was
	-- solved to, until this frame's solve says otherwise: that set is what the build starts from,
	-- so a pointer moving onto another row is not a reason to solve the tree twice.
	local moved = pointer ~= nil
	and (ctx.hoverCount == nil or pointer.x ~= ctx.hoverX or pointer.y ~= ctx.hoverY
		or pointer.pressed ~= ctx.hoverPressed)

	if moved then
		if screen.root ~= 0 and screen.count > 0 then
			screen:markPointer(pointer.x, pointer.y, pointer.pressed)
			keepHover(ctx, screen.pointerHovered, screen.hoverCount)
		else
			ctx.hoverCount = 0
		end
	end

	-- The tree the last repaint built is let go of before this one is built, which is what
	-- lets a repaint build a screen out of the memory it already has. It is measured, then
	-- laid out into the screen's array, which is reused from one repaint to the next.
	wonderlandElement.beginFrame()

	ctx.ui = self.textPlugin:measure(self.view(window))

	-- The element slots are handed out in the same order every frame, so the slot a box under the
	-- pointer was in last frame holds it this one: the marks go on before the build, and a style
	-- that lays the element out differently is solved for once. A slot this frame's tree did not
	-- reach is not a box in it, whatever it holds.
	local hoverCount = pointer ~= nil and ctx.hoverCount or 0

	-- Whether the guess puts a style on the tree, which is what says a frame built with it is not
	-- a frame built with the base styles: a box the pointer was over that has none is marked, but
	-- the build it makes is the one it would have made without it.
	local guessedMarked = false

	if hoverCount > 0 then
		local elements = ctx.hoverElements
		local available = wonderlandElement.count()

		for at = 1, hoverCount do
			local index = elements[at]

			if index <= available then
				local element = pointers[index]
				if element == nil then error("a hovered element is missing") end

				wonderlandElement.hovering(element, true)

				if pointer.pressed then
					wonderlandElement.pressing(element, true)
				end

				if element.hoverStyle ~= 0 or (pointer.pressed and element.activeStyle ~= 0) then
					guessedMarked = true
				end
			end
		end
	end

	ctx.root = screen:fromElement(ctx.ui)

	-- What the app says the field holds is the truth again: what has been typed since the last frame
	-- is a value the app has not been told about yet, and by this frame it has.
	ctx.typed = nil

	screen:solve(width, height)

	if pointer == nil then
		ctx.hoverKey, ctx.hoverTag = 0, 0
		ctx.hoverCount, ctx.hoverPressed = 0, false
		ctx.hoverX, ctx.hoverY = nil, nil
	elseif not moved and not screen.changed then
		-- The frame is the one the gpu has and the pointer is where it was: what it is over is
		-- still what the build was given, and the marks it put on are the ones that stand.
	else
		-- What the solve says the pointer is over, which is the set the frame is drawn with.
		local marked, hoverKey, hoverTag = screen:markPointer(pointer.x, pointer.y, pointer.pressed)
		local count = screen.hoverCount
		local same = count == (ctx.hoverCount or 0)

		if same then
			-- The sets are compared by the slots themselves rather than by the numbers: two sets
			-- that agree on the count still differ in which box is where, and a slot that changed
			-- hands the hover style to another element. Both are in the painter's order, so a set
			-- the same is one that matches element for element.
			local guessed, found = ctx.hoverElements, screen.pointerHovered

			for at = 1, count do
				if guessed[at] ~= found[at] then
					same = false
					break
				end
			end
		end

		if same then
			ctx.hoverKey, ctx.hoverTag = hoverKey, hoverTag
		else
			-- The frame was built with the boxes the pointer was over before this solve, and the
			-- solve says it is over others: the styles that stood in for them are let go of, and
			-- the frame is built again with what the solve found -- where either set put a style
			-- on a box, since a mark with no style behind it is a frame that was already right.
			local guessed = ctx.hoverElements
			local available = wonderlandElement.count()
			local guessedCount = ctx.hoverCount or 0

			for at = 1, guessedCount do
				local index = guessed[at]

				if index <= available then
					local element = pointers[index]
					if element == nil then error("a hovered element is missing") end

					wonderlandElement.hovering(element, false)
					wonderlandElement.pressing(element, false)
				end
			end

			-- Marked again rather than read off the walk: an element both sets held has just been
			-- let go of with the rest, and this is what puts it back.
			marked, hoverKey, hoverTag = screen:markPointer(pointer.x, pointer.y, pointer.pressed)
			count = screen.hoverCount

			if guessedMarked or marked then
				ctx.root = screen:fromElement(ctx.ui)
				screen:solve(width, height)
			end

			keepHover(ctx, screen.pointerHovered, count)

			ctx.hoverKey, ctx.hoverTag = hoverKey, hoverTag
		end

		ctx.hoverPressed = pointer.pressed
		ctx.hoverX, ctx.hoverY = pointer.x, pointer.y
	end

	-- A line too wide for the room it has is cut to that room, which is a question only the solve
	-- can answer: how much room a box has is what the layout worked out, and the line it holds was
	-- measured before any of it. A cut that only swaps the drawn line inside a box whose size it
	-- already has changes no box, so the screen is solved again only when a cut took the size of
	-- a node from the line, which puts what follows it somewhere else.
	if self:cutLines(screen, assert(ctx.root), width) then
		screen:solve(width, height)
	end

	return ctx.root
end

--- One node of the walk below: a line too wide for the room the node has is cut to that room, and
--- its children are walked with the room they have left.
---
--- What the room is is not the node's own width. A line of text in a box is as wide as the line is,
--- so a row whose title is long is a row the title takes over: what it may have is the room its
--- parent leaves it, and -- in a row -- what is left of that before the child after it, which is
--- what a title beside a duration is. That is a question about where everything came out, so it is
--- asked of the solve: see `Layout:cutLines`.
---
--- The walk is a stack of nodes rather than a call a level: a repaint cuts the lines of every
--- screen it lays out, and a tree of an album is a call deeper than the recorder unrolls. What a
--- node cuts is its own line, so the walk can visit a node before its children and keep their
--- answers added up, rather than needing each answer to come back through a call.

--- The stack a cut walk is worked on, one slot a node, and the lines it found with the room each
--- has. They are kept because every repaint cuts a screen, and an array made for one is garbage the
--- next frame has to collect.
local cutStackIndex = ffi.new("uint32_t[?]", 256)
local cutStackX = ffi.new("double[?]", 256)
local cutStackRight = ffi.new("double[?]", 256)
local cutNode = ffi.new("uint32_t[?]", 256)
local cutWidth = ffi.new("double[?]", 256)
local cutStackCapacity = 256
local CUT_ELLIPSIS = style.PRESENT.ellipsis
local CUT_WIDTH = style.PRESENT.width
local CUT_ABS = style.ABS
local CUT_STYLE_BITS = bit.bor(CUT_ELLIPSIS, CUT_WIDTH)

-- One node's last cut line and what measured it: the whole line's run id, the room the
-- cut was made in, the font it was measured in and the style bits the cut reads. A frame
-- that builds the same line into the same room reads the cut run back rather than asking
-- the font to look it up again.
---@class wonderland.plugin.Layout.Cut
---@field runId number
---@field width number
---@field font wonderland.font.Font
---@field mask number
---@field run wonderland.font.Run

--- The lines of a screen that asked to be cut, each with the room it has, left in `cutNode` and
--- `cutWidth`.
---@param screen wonderland.Layout.Screen
---@param root number
---@param right number # Where the room the screen has ends
---@return number cuts
local function collectCutsLua(screen, root, right)
	local stackIndex, stackX, stackRight = cutStackIndex, cutStackX, cutStackRight
	local refs, childIndices = screen.refs, screen.childIndices
	local top, cuts = 1, 0

	stackIndex[0], stackX[0], stackRight[0] = root, 0, right

	while top > 0 do
		top = top - 1

		local at, room = stackIndex[top], stackRight[top]
		local node = refs[at]
		if node == nil then error("no node was built at that index") end
		local x = stackX[top] + node.x
		local nodeWidth, paddingRight = node.width, node.paddingRight

		if node.run ~= 0 and bit.band(node.styleFlags, CUT_ELLIPSIS) ~= 0 then
			local element = pointers[node.element]
			if element == nil then error("the element of a text node is missing") end
			local width = math.min(nodeWidth, room - x) - node.paddingLeft - paddingRight
				- node.borderLeft - node.borderRight

			if element.fontId ~= 0 and element.text ~= 0 and width > 0 then
				cutNode[cuts], cutWidth[cuts] = at, width
				cuts = cuts + 1
			end
		end

		-- What is left for a child: the node's own content edge, and -- in a row -- the place the
		-- next child was given, which is where this one stops being drawn over.
		local contentRight = x + nodeWidth - paddingRight
		local isRow = node.direction == 0
		local count, first = node.childCount, node.firstChild

		for childAt = count - 1, 0, -1 do
			local limit = contentRight

			if isRow and childAt < count - 1 then
				local nextNode = refs[childIndices[first + childAt]]
				if nextNode == nil then error("no node was built at that index") end
				limit = math.min(contentRight, x + nextNode.x)
			end

			stackIndex[top] = childIndices[first + childAt - 1]
			stackX[top] = x
			stackRight[top] = math.min(room, limit)
			top = top + 1
		end
	end

	return cuts
end

--- The same walk, in C or in Lua, and the arrays it leaves what it found in.
---@param screen wonderland.Layout.Screen
---@param root number
---@param right number
---@param native boolean
---@return number cuts
---@return ffi.ptr<ffi.uint32_t> nodes
---@return ffi.ptr<ffi.double> widths
function Layout.collectCuts(screen, root, right, native)
	-- One slot a node, since a node can push all of its children at once.
	local needed = screen.count + 1

	if needed > cutStackCapacity then
		while cutStackCapacity < needed do
			cutStackCapacity = cutStackCapacity * 2
		end

		cutStackIndex = ffi.new("uint32_t[?]", cutStackCapacity)
		cutStackX = ffi.new("double[?]", cutStackCapacity)
		cutStackRight = ffi.new("double[?]", cutStackCapacity)
		cutNode = ffi.new("uint32_t[?]", cutStackCapacity)
		cutWidth = ffi.new("double[?]", cutStackCapacity)
	end

	if not native then
		return collectCutsLua(screen, root, right), cutNode, cutWidth
	end

	local cuts = assert(nativeCuts)(root, wonderlandElement.count(), screen.count, screen.nodes,
		screen.childIndices, wonderlandElement.blockPtrs, cutStackIndex, cutStackX, cutStackRight, cutNode,
		cutWidth, right)

	if cuts < 0 then error("a node in the cut walk is missing") end

	return cuts, cutNode, cutWidth
end

---@param screen wonderland.Layout.Screen
---@param root number
---@param right number # Where the room the screen has ends
---@param fontManager FontManager
---@param cache table<number, wonderland.plugin.Layout.Cut>? # The screen's last cuts, nil to measure every line
---@return boolean moved
local function cutInto(screen, root, right, fontManager, cache)
	local cuts, nodes, widths = Layout.collectCuts(screen, root, right, nativeCuts ~= nil and not DISABLE_NATIVE)
	local refs, screenRuns = screen.refs, screen.runs
	local moved = false

	for cutAt = 0, cuts - 1 do
		local at, width = nodes[cutAt], widths[cutAt]
		local node = refs[at]
		if node == nil then error("no node was built at that index") end
		local element = pointers[node.element]
		if element == nil then error("the element of a text node is missing") end
		local font = fontManager:get(element.fontId)

		if font ~= nil then
			local run
			local nodeRun, runId = node.run, node.runId
			local mask = bit.band(node.styleFlags, CUT_STYLE_BITS)
			---@type wonderland.plugin.Layout.Cut?
			local cut = cache ~= nil and cache[at] or nil

			if cut ~= nil and cut.runId == runId and cut.width == width
				and cut.font == font and cut.mask == mask then
				font.used = true
				run = cut.run
			else
				run = font:getRun(assert(strings[element.text]), width)

				if cache ~= nil then
					if cut == nil then
						cut = {}
						cache[at] = cut
					end

					cut.runId, cut.width, cut.font, cut.mask, cut.run =
						runId, width, font, mask, run
				end
			end

			if run ~= screenRuns[nodeRun] then
				screenRuns[nodeRun] = run
				screen.runViews[nodeRun - 1] = run.view
				node.runId = run.id

				-- A line that was cut is as wide as it was cut to, so that what comes after it
				-- is placed against what is drawn rather than against what would not fit: the
				-- row is solved again, and the duration beside a title moves to the title's new
				-- end. A box whose width the style fixed is the size it was, so its cut line
				-- changes nothing the solve reads.
				if bit.band(mask, CUT_WIDTH) == 0 then
					if node.widthUnit ~= CUT_ABS or node.wantWidth ~= run.width then
						moved = true
					end

					node.widthUnit, node.wantWidth = CUT_ABS, run.width
				end
			end
		end
	end

	return moved
end

--- Lines too wide for the room they have, cut to it with an ellipsis where they were cut: what a
--- title in a list of them is. Only a node that asked for it is cut -- see `:ellipsis` -- and the
--- line it is cut to is kept by the font, which holds a line by the string and the width it was
--- cut to, so a repaint of the same screen measures nothing.
---@param screen wonderland.Layout.Screen
---@param root number # The node the screen was built from
---@param width number # The window, which is the room the screen itself has
---@param uncached boolean? # Measure every line rather than reusing the screen's last cut, for the equivalence test
---@return boolean moved # Whether a cut changed a size the solve reads, which is what wants it solved again
---@param self wonderland.plugin.Layout
function Layout:cutLines(screen, root, width, uncached)
	local shared = self.renderPlugin and self.renderPlugin.sharedResources
	local fontManager = shared and shared.fontManager

	if fontManager == nil then
		return false
	end

	if uncached then
		return cutInto(screen, root, width, fontManager, nil)
	end

	local caches = self.cutCache
	if caches == nil then
		caches = {}
		self.cutCache = caches
	end

	local cache = caches[screen]
	if cache == nil then
		cache = {}
		caches[screen] = cache
	end

	return cutInto(screen, root, width, fontManager, cache)
end

--- The size a screen of this window is solved at: the surface it is drawn into rather than the
--- size the window says it is, which is what keeps a screen being resized from being drawn into a
--- surface of another size and stretched to fit. See `wonderland.plugin.Render:size`.
---@param window wonderland.RenderWindow
---@return number width
---@return number height
---@param self wonderland.plugin.Layout
function Layout:size(window)
	local render = self.renderPlugin

	if render then
		return render:size(window)
	end

	return window.width, window.height
end

--- Where the pointer is in a window, as the last move left it: a view that needs to know whether
--- something it drew is under it -- a toast that should wait before it fades -- asks this rather
--- than waiting for another move.
---@param window wonderland.RenderWindow
---@param self wonderland.plugin.Layout
function Layout:pointer(window)
	return self.contexts[window]?.pointer
end

---@param e wonderland.Element
local function hasMouseUp(e)
	return e.onmouseup ~= 0
end

--- Whether a box draws its own press and wants to hear where the button was let go of. It is a
--- separate question from `hasMouseUp`: one answers with a message and the other is feedback, and
--- a box may have either without the other.
---@param e wonderland.Element
local function hasPressEnd(e)
	return e.onpressend ~= 0
end

---@param e wonderland.Element
local function hasDrop(e)
	return e.ondrop ~= 0
end

---@param e wonderland.Element
local function hasContextMenu(e)
	return e.oncontextmenu ~= 0
end

---@param e wonderland.Element
local function hasMouseDownOrClick(e)
	return bit.band(e.flags, TEXT_INPUT) ~= 0 or bit.band(e.flags, bit.bor(SLIDE, DRAGS)) ~= 0
	or e.onmousedown ~= 0 or e.onclick ~= 0 or e.ondblclick ~= 0 or e.onpress ~= 0
end

-- How long a finger rests on a box that drags before moving it is the box's gesture rather than
-- the list under it being scrolled: the hold an app's own gesture times itself against, handed to
-- a backend that classifies touches so the two agree on the moment. It is a phone's long press, a
-- little shorter, so a row comes up under the hand before the system would call it a menu.
local TOUCH_HOLD = 0.35

--- Whether a box takes a touch for itself. What answers both the press and the moves after it is a
--- box that is dragged -- a list that swipes its rows away, a row lifted to another place -- and a
--- box with only a click is not: a track row, a button, a menu item keep the platform's touch, so
--- a long press on one is still its menu.
---@param e wonderland.Element
local function hasTouchDrag(e)
	return bit.band(e.flags, DRAGS) ~= 0 or (e.onmousedown ~= 0 and e.onmousemove ~= 0)
end

--- Whether a point is on the edge of a box that resizes: within the grab of that edge, inside the
--- box. Inside rather than outside so that a box is grabbed by a strip of itself, which is what
--- makes a handle a box of its own that is as wide as it should be grabbed by -- and a strip of a
--- pane's own edge, where the pane is what is resized.
---@param element wonderland.Element
---@param x number
---@param y number
---@param absX number
---@param absY number
---@param node wonderland.Node
local function onResizeEdge(element, x, y, absX, absY, node)
	local edge = element.resizeEdge
	local grab = element.resizeGrab

	if edge == EDGE_RIGHT then
		return x >= absX + node.width - grab and x <= absX + node.width
	elseif edge == EDGE_LEFT then
		return x <= absX + grab and x >= absX
	elseif edge == EDGE_BOTTOM then
		return y >= absY + node.height - grab and y <= absY + node.height
	end

	return y <= absY + grab and y >= absY
end

--- What the pointer is over that it could resize with, which is the innermost box under it whose
--- edge it is on: a press there is a press on that edge rather than a press on the box.
---@param screen wonderland.Layout.Screen
---@param root number
---@param x number
---@param y number
local function findResizeEdge(screen, root, x, y)
	return findTopmostAt(screen, root, x, y,
	function(element, absX, absY, node) ---@param element wonderland.Element
		return bit.band(element.flags, RESIZE) ~= 0 and element.onchange ~= 0
		and onResizeEdge(element, x, y, absX, absY, node)
	end)
end

--- Whether a window has a cursor shape: `hand2` is one every platform draws, and anything else is
--- only had where the window says so -- `cursors`, a table of what it has, which a backend that
--- draws resize cursors fills in. A window that says nothing of its cursors is a window with the
--- one rather than one that is asked for a shape it will not know.
---@param window wonderland.RenderWindow
---@param shape string
local function hasCursor(window, shape)
	if shape == "hand2" then
		return true
	end

	local cursors = window.cursors

	return cursors ~= nil and cursors[shape] ~= nil
end

--- What the pointer is drawn with, where it is not what it was drawn with before: a shape is asked
--- of the window it is drawn in, and an edge whose cursor the platform does not have is a hand --
--- a shape asked for by a name a backend does not know is one it falls over on rather than one it
--- draws. A screen with no window has no cursor to point with, so it is asked for rather than
--- assumed, and a window that is asked is a round trip to the server: what is set is what changed.
---@param ctx wonderland.plugin.Layout.Context
---@param shape string?
local function setShape(ctx, shape)
	local window = assert(ctx.window)

	if shape ~= nil and not hasCursor(window, shape) then
		shape = "hand2"
	end

	if window.setCursor == nil or shape == ctx.pointing then
		return
	end

	ctx.pointing = shape

	if shape ~= nil then
		window:setCursor(shape)
	elseif window.resetCursor then
		window:resetCursor()
	end
end

-- The elements still to look at, kept between calls: the walk goes down a tree that is as deep as a
-- screen's own, and a call a child is a recursion the recorder gives up on. The stack is last in
-- first out -- the sibling is pushed before the first child, so the child comes off it first, which
-- is the order a walk from the top down visits them in.
---@type wonderland.Element[]
local searchStack = {}

---@param element wonderland.Element
---@param id string
---@return wonderland.Element?
local function findElementById(element, id)
	local top = 1

	searchStack[1] = element

	while top > 0 do
		local at = searchStack[top]
		if at == nil then error("the element stack lost an element") end

		top = top - 1

		if wonderlandElement.nameOf(at) == id then
			return at
		end

		local sibling = at.nextSibling

		if sibling ~= 0 then
			top = top + 1
			searchStack[top] = pointers[sibling]
		end

		local child = at.childFirst

		if child ~= 0 then
			top = top + 1
			searchStack[top] = pointers[child]
		end
	end

	return nil
end

local DOUBLE_CLICK_THRESHOLD = 0.4 -- seconds
local CLICK_SLOP = 4 -- pixels a hand drifts between two presses, or while it holds one

--- Whether a point is as good as another to the hand that clicked them.
---@param x number
---@param y number
---@param fromX number
---@param fromY number
---@return boolean
local function withinSlop(x, y, fromX, fromY)
	return math.abs(x - fromX) <= CLICK_SLOP and math.abs(y - fromY) <= CLICK_SLOP
end

--- What an input handler answered: its message, or the layout's own refresh signal where it
--- answered nothing.
---@generic Message
---@param handler fun(edited: string): Message?
---@param edited string
---@return Message | wonderland.plugin.Layout.Internal
local function inputAnswer(handler, edited)
	local answer = handler(edited)

	return answer or { type = "_inputRefresh"}
end

--- What a box that scrolls says about being scrolled: a handler that is asked, or a message that is
--- the answer as it is. Which of the two it is is what an element was given -- see `:onScroll`.
---@generic Message
---@param handler wonderland.ScrollHandler<Message> | Message
---@param by number? # How far a wheel asks the content to move
---@param to number? # Or where a bar dragged puts it
---@return Message?
local function scrollMessage(handler, by, to)
	if handler == nil then
		return nil
	end

	if type(handler) == "function" then
		return handler(by, to)
	end

	return handler
end

--- What a box is asked when it is pressed with a button that is not the left one: a context menu.
---@generic Message
---@param handler wonderland.ContextMenuHandler<Message> | Message
---@param x number
---@param y number
---@param width number
---@param height number
---@param modifiers winit.KeyModifiers?
---@param windowX number
---@param windowY number
---@return Message?
local function contextMessage(handler, x, y, width, height, modifiers, windowX, windowY)
	if handler == nil then
		return nil
	end

	if type(handler) == "function" then
		return handler(x, y, width, height, modifiers, windowX, windowY)
	end

	return handler
end

--- What a box is asked when files are dropped on it: the paths, and where in the box they landed.
---@generic Message
---@param handler wonderland.DropHandler<Message> | Message
---@param paths string[]
---@param x number
---@param y number
---@return Message?
local function dropMessage(handler, paths, x, y)
	if handler == nil then
		return nil
	end

	if type(handler) == "function" then
		return handler(paths, x, y)
	end

	return handler
end

--- The box a wheel is for: the innermost box under the pointer that scrolls, or that has said it
--- takes the wheel itself. A box that does not scroll passes it to the box it sits in, which is
--- what makes a list of rows scroll when the pointer is over one of the rows.
---@param ctx wonderland.plugin.Layout.Context
---@param x number
---@param y number
local function wheelTarget(ctx, x, y)
	local chain = pointerChain(assert(ctx.screen), assert(ctx.root), x, y)

	local found = nil

	for _, hit in ipairs(chain) do
			if (hit.node.scrolls == 1 or hit.element.onscroll ~= 0) and (found == nil or hit.depth >= found.depth) then
				found = hit
			end
		end

	return found
end

--- The bar of a box that scrolls, as this reads it: how tall the thumb is, where its top is, and
--- how wide the strip it is drawn in is. It is worked out the way the ui draws it, so that the bar
--- a person takes hold of is the bar they see -- see `wonderland.plugin.UI`.
---@param screen wonderland.Layout.Screen
---@param hit wonderland.plugin.Layout.Hit
---@return number? thumb
---@return number? top
---@return number? width
local function barOf(screen, hit)
	local bar = screen.bars[hit.index - 1]

	if not bar or bar.width <= 0 or bar.max <= 0 then
		return nil, nil, nil
	end

	local node = hit.node
	local thumb = node.height * (node.height / (node.height + bar.max))

	if thumb < bar.least then
		thumb = bar.least
	end

	if thumb > node.height then
		thumb = node.height
	end

	local span = node.height - thumb
	local at = math.min(math.max(node.scroll / bar.max, 0), 1)

	return thumb, hit.absY + (span > 0 and at * span or 0), bar.width
end

--- Every element a keyboard can be put on, in the order a screen is read in: the fields, and the
--- things that answer a click or say what they look like with the keyboard in them. All of them by
--- name, because a name is what the focus is kept as.
---@param element wonderland.Element
---@param into wonderland.Element[]
local function collectFocusable(element, into)
	local takes = bit.band(element.flags, TEXT_INPUT) ~= 0 or element.onclick ~= 0 or element.focusStyle ~= 0

	if takes and element.name ~= 0 then
		into[#into + 1] = element
	end

	local child = element.childFirst

	while child ~= 0 do
		local childElement = pointers[child]
		if childElement == nil then error("a child element is missing") end

		collectFocusable(childElement, into)
		child = childElement.nextSibling
	end
end

--- Where the pointer is. It is one table per window rather than one per event, because a
--- pointer moves: what changes is what it says.
---@param ctx wonderland.plugin.Layout.Context
---@param x number
---@param y number
---@param pressed boolean?
local function setPointer(ctx, x, y, pressed)
	local pointer = ctx.pointer

	if not pointer then
		pointer = { x = x, y = y, pressed = false}
		ctx.pointer = pointer
	end

	pointer.x, pointer.y = x, y

	if pressed ~= nil then
		pointer.pressed = pressed
	end
end

--- What the pointer is dragging: a slider being slid, or a box being resized. The callback is
--- held rather than the element, because an element is built again every frame and its callbacks
--- are the frame's, while a drag goes on across them.
---
--- A slider is measured along the box it was grabbed in, and what the pointer is measured against
--- is where the middle of the nub sits at the low end of it: a nub is what the pointer grabs, so a
--- pointer at a nub's middle is the value that nub is at, and one whose box has no nub is measured
--- from the end of the box. A resize is measured from where the pointer was when it took hold of
--- the edge, since what it reports is the size the box was plus how far the pointer has come.
---@class wonderland.plugin.Layout.Drag
---@field change fun(value: number): unknown
---@field x number # Where the pointer is measured from, absolute
---@field y number
---@field span number # And how far along from there the high end of the slider is
---@field vertical boolean # Whether a slider that stacks down is dragged up and down
---@field min number
---@field max number
---@field value number? # The value it reported last, which is what says a change is a change
---@field edge number? # Which edge of a box it took hold of, where it is a resize and not a slide
---@field size number? # How big that box was when it did
---@field grows number? # Which way it grows along the axis the edge is on: one, or minus one

--- Where a pointer is along a dragged slider, as the value that sits there: the two ends of the
--- box are the two ends of the slider, and a pointer past either of them is as far as it goes.
---@param drag wonderland.plugin.Layout.Drag
---@param x number
---@param y number
local function valueAt(drag, x, y)
	if drag.edge ~= nil then
		-- A box resized by its edge is as big as it was when it was grabbed plus what the pointer
		-- has moved since, which is minus what it has moved for an edge on the far side of it: a
		-- left edge dragged left is a wider box.
		local size = assert(drag.size) + ((drag.vertical and y or x) - (drag.vertical and drag.y or drag.x))
		* assert(drag.grows)

		return math.min(math.max(size, drag.min), drag.max)
	end

	local span = drag.span > 0 and drag.span or 1
	local along = ((drag.vertical and y or x) - (drag.vertical and drag.y or drag.x)) / span
	local fraction = math.min(math.max(along, 0), 1)

	return drag.min + fraction * (drag.max - drag.min)
end

--- What a drag says: the value the pointer is at, and only when it is not the one it was at
--- last. A slider held past one of its ends is a slider whose value is not changing, and a
--- callback told the same value a hundred times is the app building a screen a hundred times for
--- a frame that says what the one before it said -- which, with a pointer held down and moved
--- away, is a window that stops answering.
---@param drag wonderland.plugin.Layout.Drag
---@param x number
---@param y number
local function report(drag, x, y)
	local value = valueAt(drag, x, y)

	if value == drag.value then
		return nil
	end

	drag.value = value
	return drag.change(value)
end

---@class wonderland.plugin.Layout.PadDrag
---@field change fun(x: number, y: number, width: number, height: number): unknown
---@field x number # Where the box it was pressed in is, absolute, and how big it is
---@field y number
---@field width number
---@field height number
---@field atX number? # The place in it that was reported last
---@field atY number?

--- What a drag both ways says: the nearest point of the box to the pointer, when it is another one.
---@param pad wonderland.plugin.Layout.PadDrag
---@param x number
---@param y number
local function reportPad(pad, x, y)
	local atX = math.min(math.max(x - pad.x, 0), pad.width)
	local atY = math.min(math.max(y - pad.y, 0), pad.height)
	if atX == pad.atX and atY == pad.atY then return nil end

	pad.atX, pad.atY = atX, atY
	return pad.change(atX, atY, pad.width, pad.height)
end

--- The edge a press took hold of, as the drag that goes with it: how big the box is, where the
--- pointer was, and which way the edge grows. Nothing is reported until the pointer moves, since a
--- press on an edge is not a resize by itself -- and what it reports then is the size the box would
--- be, which is what the app says in the style of the frame after.
---@param hit wonderland.plugin.Layout.Hit
---@param element wonderland.Element
---@param x number
---@param y number
---@return wonderland.plugin.Layout.Drag
local function resizeFor(hit, element, x, y)
	local edge = element.resizeEdge
	local vertical = edge == EDGE_BOTTOM or edge == EDGE_TOP
	local grows = edge == EDGE_RIGHT or edge == EDGE_BOTTOM

	return {
	change = handlers[element.onchange],
	x = x,
	y = y,
	span = 0,
	vertical = vertical,
	min = element.min,
	max = element.max,
	value = vertical and hit.node.height or hit.node.width,
	edge = edge,
	size = vertical and hit.node.height or hit.node.width,
	grows = grows and 1 or -1,
	}
end

--- The box a press on a slider is measured in, as the drag that goes with it: the box less its
--- padding and its borders, which is the space a slider stacks its own children in, and less the
--- nub as well when there is one, since the nub's own ends are the ends of the slider. The nub is
--- the child the layout put where the value is, so the two agree on where a value is by both
--- being worked out the same way: see the nub in `solveTree`.
---@param screen wonderland.Layout.Screen
---@param hit wonderland.plugin.Layout.Hit
---@param element wonderland.Element
---@return wonderland.plugin.Layout.Drag
local function dragFor(screen, hit, element)
	local node = hit.node
	local across = node.direction == 0
	local lead = across and node.paddingLeft + node.borderLeft or node.paddingTop + node.borderTop
	local trail = across and node.paddingRight or node.paddingBottom
	local borders = across and (node.borderLeft + node.borderRight) or (node.borderTop + node.borderBottom)
	local nub = 0

	for at = 0, node.childCount - 1 do
			local child = screen.refs[screen.childIndices[node.firstChild + at - 1]]
			if child == nil then error("a child node is missing") end

			if child.thumb ~= 0 then
				nub = across and child.width or child.height
				break
			end
		end

	return {
	change = handlers[element.onchange],
	x = hit.absX + lead + (across and nub / 2 or 0),
	y = hit.absY + lead + (across and 0 or nub / 2),
	span = (across and node.width or node.height) - lead - trail - borders - nub,
	vertical = not across,
	min = element.min,
	max = element.max,
	}
end

--- What a value typed into a field is made of: one line until a break is typed into it.
---
--- The break is looked for backwards from the caret rather than by finding it in a copy of the part
--- of the value before it: the copy is a string made every time a caret is read, and a caret is
--- read several times a frame.
---@param value string
---@param at number # Where the caret is: from nought, before the first byte, to its length
local function lineStart(value, at)
	for index = at, 1, -1 do
		if value:byte(index) == 10 then
			return index + 1
		end
	end

	return 1
end

---@param value string
---@param at number
local function lineEnd(value, at)
	local break_ = value:find("\n", at + 1, true)

	return break_ and break_ - 1 or #value
end

--- Whether a byte is part of a word: the ASCII letters, digits and underscore, and every byte of a
--- character that is not ASCII, since a word in another language is a word.
---@param byte number?
local function isWordByte(byte)
	return byte ~= nil and (byte >= 0x80 or byte == 0x5F
	or (byte >= 0x30 and byte <= 0x39)
	or (byte >= 0x41 and byte <= 0x5A)
	or (byte >= 0x61 and byte <= 0x7A))
end

---@param byte number?
local function isSpace(byte)
	return byte ~= nil and (byte == 0x20 or (byte >= 0x09 and byte <= 0x0D))
end

--- Where a key that walks or takes away by words goes from a caret: back over the space between two
--- words and then over the word itself, which is a run of word bytes or a run of punctuation.
---@param value string
---@param at number # How many bytes come before the caret, from nought
local function wordBack(value, at)
	local back = utf8.back(value, at)

	while back > 0 and isSpace(value:byte(back + 1)) do
		back = utf8.back(value, back)
	end

	local word = isWordByte(value:byte(back + 1))

	-- What stops the walk is the character before the word, which is not part of it.
	while back > 0 do
		local before = utf8.back(value, back)
		local byte = value:byte(before + 1)

		if isSpace(byte) or isWordByte(byte) ~= word then
			break
		end

		back = before
	end

	return back
end

--- Where a key that walks by words goes forwards from a caret: to the end of the word it is in, and
--- to the end of the next one where it is not in a word.
---@param value string
---@param at number
local function wordForward(value, at)
	local ahead, length = at, #value

	while ahead < length and not isWordByte(value:byte(ahead + 1)) do
		ahead = utf8.forward(value, ahead)
	end

	while ahead < length and isWordByte(value:byte(ahead + 1)) do
		ahead = utf8.forward(value, ahead)
	end

	return ahead
end

--- The word around a byte of a value, for a double click in a field. The byte before the caret
--- wins where it is part of a word, which is a double click inside one; otherwise a byte after it
--- that starts a word is the word being asked for.
---@param value string
---@param at number
---@return number first
---@return number last
local function wordRange(value, at)
	local before = at > 0 and value:byte(at) or nil
	local after = at < #value and value:byte(at + 1) or nil
	local first

	if before ~= nil and isWordByte(before) then
		first = wordBack(value, at)
	elseif after ~= nil and isWordByte(after) then
		first = at
	else
		return at, at
	end

	return first, wordForward(value, first)
end

--- What a key types where it types something a field takes -- shift and 1 is the key 1 pressed and
--- "!" typed -- or nothing, for a key that types nothing of its own.
---
--- A character is one to four bytes, so what is refused is a key that types nothing printable rather
--- than a key that types more than one byte.
---@param event wonderland.KeyPressEvent
local function typedBy(event)
	local text = event.text

	if text == nil or #text == 0 then
		return nil
	end

	for at = 1, #text do
			local byte = text:byte(at)

			if byte < 32 or byte == 127 then
				return nil
			end
		end

	return text
end

--- How many lines a value is: one, and one more for every break in it. What a field is held to is
--- counted in lines, and a value of no breaks is one line however long it is.
---@param value string
---@return number
local function lineCount(value)
	local count = 1

	for _ in value:gmatch("\n") do
			count = count + 1
		end

	return count
end

--- The caret moved a line up or down, keeping how far into its line it was. It stays where it is
--- at either end of the value, which is what having no line above or below it means. A caret is
--- the gap before a byte, so how far into a line it is counts from the gap before the line.
---@param value string
---@param at number
---@param by number
local function lineAcross(value, at, by)
	local start = lineStart(value, at)
	local column = at - (start - 1)

	if by < 0 then
		if start == 1 then return at end

		-- Up: the line above ends at the byte before the break that ended it.
		local above = start - 2
		local aboveStart = lineStart(value, above)

		return math.min(aboveStart - 1 + column, above)
	end

	local stop = lineEnd(value, at)

	if stop >= #value then return at end

	local belowStart = stop + 2
	local belowStop = lineEnd(value, belowStart)

	return math.min(belowStart - 1 + column, belowStop)
end

--- The caret of a field, with a focus that named it but left no caret in it put after what it holds.
--- A page that opens with a field, or a dialog that asks for its first one, means typing to go on
--- from what is already there; and the frame that draws the field may not have been built when the
--- focus was asked for, so the end is taken from the value the field has when it is first read.
---@param ctx wonderland.plugin.Layout.Context
---@param element wonderland.Element
---@return number
local function caretOf(ctx, element)
	if ctx.caretAtEnd then
		ctx.caretAtEnd = nil
		ctx.cursorPos = #wonderlandElement.inputOf(element)
	end

	return ctx.cursorPos
end

--- The caret of the field that has the keyboard: which element it is for, the line of it the caret is
--- on and how many bytes of that line come before it, and the bytes the selection covers where there
--- is one. Nothing is returned where no field has the keyboard.
---@param window wonderland.RenderWindow
---@return wonderland.Element? element
---@return number? line # From nought, so a field of one line is always on line nought
---@return number? column # How many bytes of that line come before the caret
---@return number? from # The first byte of the value a selection covers, where there is one
---@return number? to
---@param self wonderland.plugin.Layout
function Layout:getCaret(window)
	local ctx = self.contexts[window]

	if not ctx or not ctx.focusedName or ctx.ui == nil then
		return nil, nil, nil
	end

	local element = findElementById(assert(ctx.ui), ctx.focusedName)

	if element == nil or bit.band(element.flags, TEXT_INPUT) == 0 then
		return nil, nil, nil
	end

	local value = wonderlandElement.inputOf(element)
	local cursor = caretOf(ctx, element)
	local start = lineStart(value, cursor)
	local line = 0
	local break_ = value:find("\n", 1, true)

	while break_ ~= nil and break_ < start do
		line = line + 1
		break_ = value:find("\n", break_ + 1, true)
	end

	local limit = #value
	local anchor = math.min(math.max(ctx.anchorPos or cursor, 0), limit)
	local at = math.min(math.max(cursor, 0), limit)

	if anchor == at then
		return element, line, cursor - (start - 1)
	end

	return element, line, cursor - (start - 1), math.min(anchor, at), math.max(anchor, at)
end

--- The value of the field that has the keyboard and where its caret is, as a byte of that value.
--- It is what another editor has to know to type into a field it does not draw itself: an
--- on-screen keyboard with an edit box of its own sends what it typed through `edit`, and reads
--- this to know what it is typing into. Nothing is returned where no field has the keyboard.
---@param window wonderland.RenderWindow
---@return string? value
---@return number? cursor # The byte the caret comes before, from nought
---@param self wonderland.plugin.Layout
function Layout:getInput(window)
	local ctx = self.contexts[window]

	if not ctx or not ctx.focusedName or ctx.ui == nil then
		return nil, nil
	end

	local element = findElementById(assert(ctx.ui), ctx.focusedName)

	if element == nil or bit.band(element.flags, TEXT_INPUT) == 0 then
		return nil, nil
	end

	-- The value as the keys before this frame have left it, as everywhere else a key is handled.
	local value = ctx.typed or wonderlandElement.inputOf(element)
	local cursor = math.min(math.max(caretOf(ctx, element), 0), #value)

	return value, cursor
end

--- Apply an edit another input source made to the field that has the keyboard: `from` and `to`
--- are byte offsets into the value `getInput` reports, `text` is what replaces them, and `cursor`
--- is the byte the caret is left before. An on-screen keyboard with an edit box of its own sends
--- what it typed through here, and hears the field the way a key hears it: the field's `oninput`
--- is called with the value the edit left, and what it answers is returned as a message.
---@generic Message
---@param window wonderland.RenderWindow
---@param from number
---@param to number
---@param text string
---@param cursor number? # Where the caret goes afterwards; the end of the inserted text by default
---@return Message | wonderland.plugin.Layout.Internal? message
---@param self wonderland.plugin.Layout<Message>
function Layout:edit(window, from, to, text, cursor)
	local ctx = self.contexts[window]

	if not ctx or not ctx.focusedName or ctx.ui == nil then
		return nil
	end

	local element = findElementById(assert(ctx.ui), ctx.focusedName)

	if element == nil or bit.band(element.flags, TEXT_INPUT) == 0 then
		return nil
	end

	local value = ctx.typed or wonderlandElement.inputOf(element)
	local limit = #value

	from = math.min(math.max(from, 0), limit)
	to = math.min(math.max(to, from), limit)

	local edited = value:sub(1, from) .. text .. value:sub(to + 1)

	ctx.typed = edited
	ctx.cursorPos = math.min(math.max(cursor or (from + #text), 0), #edited)
	ctx.anchorPos = nil
	ctx.caretAtEnd = nil

	local handler = handlers[element.oninput]

	return handler and inputAnswer(handler, edited) or { type = "_inputRefresh"}
end

--- A press on a scroll bar, as the message it comes to: the bar is the box's own, so what it does
--- is scroll that box. Taking hold of the thumb drags it; pressing the track beside it takes the
--- thumb to the pointer, which is what a track is for.
---@generic Message
---@param ctx wonderland.plugin.Layout.Context
---@param x number
---@param y number
---@return Message? message
---@param self wonderland.plugin.Layout<Message>
function Layout:barPress(ctx, x, y)
	local chain = pointerChain(assert(ctx.screen), assert(ctx.root), x, y)

	local screen = assert(ctx.screen)

	-- The innermost bar under the pointer, because a box that scrolls may hold another one.
	for at = #chain, 1, -1 do
			local hit = chain[at]
			local thumb, top, width = barOf(screen, hit)

			if thumb ~= nil and top ~= nil and width ~= nil and hit.element.onscroll ~= 0
			and x >= hit.absX + hit.node.width - width then
				local bar = assert(screen.bars[hit.index - 1])

				-- A press on the thumb takes hold of it where it was pressed, so it does not jump
				-- under the pointer; a press on the track takes the thumb to the pointer, which is
				-- what says which part of the content is being asked for.
				local grab = y - top

				if grab < 0 or grab > thumb then
					grab = math.floor(thumb / 2)
				end

				local span = hit.node.height - thumb
				local position = (y - grab - hit.absY) / (span > 0 and span or 1)

				ctx.barDrag = {
				hit = hit,
				grab = grab,
				thumb = thumb,
				max = bar.max,
				change = handlers[hit.element.onscroll] or messages[hit.element.onscroll],
				}

				return scrollMessage(ctx.barDrag.change, nil, math.min(math.max(position, 0), 1) * bar.max)
			end
		end

	return nil
end

--- The first few lines of a string, which is what a paste into a field with lines to spare is.
---@param text string
---@param lines number
local function firstLines(text, lines)
	local at, seen = 1, 1

	while seen < lines do
		local newline = text:find("\n", at, true)

		if newline == nil then
			return text
		end

		seen = seen + 1
		at = newline + 1
	end

	local last = text:find("\n", at, true)

	return last ~= nil and text:sub(1, last - 1) or text
end

--- What control and a key does with the clipboard, in the field that has the keyboard: what is
--- copied, cut and pasted over is the selection, and the whole of what the field holds where there
--- is no selection -- which is all a field with nothing selected has to give.
---
--- A field of one line takes the first line of what was pasted, because a paste of a paragraph
--- into a name is a name; a paragraph takes the lines it has room for, since a limit on a
--- paragraph is a limit on what it holds. Nothing is written to the clipboard by a field with
--- nothing in it, and a paste of nothing is no edit at all.
---@generic Message
---@param element wonderland.Element
---@param ctx wonderland.plugin.Layout.Context
---@param key string
---@param value string
---@param cursor number
---@param from number # The first byte a selection covers, or the caret where there is none
---@param to number
---@param edit fun(edited: string): Message | wonderland.plugin.Layout.Internal?
---@return Message | wonderland.plugin.Layout.Internal? message
---@param self wonderland.plugin.Layout<Message>
function Layout:clipboardKey(element, ctx, key, value, cursor, from, to, edit)
	local clipboard = self.clipboard

	if clipboard == nil then
		return nil
	end

	if key == "c" or key == "x" then
		if value == "" then
			return nil
		end

		clipboard:setText(from < to and value:sub(from + 1, to) or value)

		if key == "c" then
			return nil
		end

		-- Cutting is copying and then not having it, and a field with nothing selected has only the
		-- whole of its value to cut.
		ctx.anchorPos = nil
		ctx.cursorPos = from

		return edit(from < to and (value:sub(1, from) .. value:sub(to + 1)) or "")
	end

	local pasted = clipboard:getText()

	if pasted == nil or pasted == "" then
		return nil
	end

	if bit.band(element.flags, MULTILINE) == 0 then
		pasted = pasted:match("^[^\n]*")
	end

	if element.maxLines > 0 then
		local kept = value:sub(1, from) .. value:sub(to + 1)
		local room = element.maxLines - lineCount(kept) + 1

		if room < 1 then
			return nil
		end

		pasted = firstLines(pasted, room)
	end

	if pasted == nil or pasted == "" then
		return nil
	end

	-- What is pasted lands where the caret is, over a selection where there is one: replacing a
	-- selection is what a paste into a field with one is for.
	ctx.anchorPos = nil
	ctx.cursorPos = from + #pasted

	return edit(value:sub(1, from) .. pasted .. value:sub(to + 1))
end

--- The keyboard put on the next thing that can be focused, which is what tab is for: a screen with
--- no pointer in it is a screen a person still has to be able to fill in. It wraps at the end,
--- because a screen is a cycle of the things on it rather than a line, and what comes after the
--- last one is the first.
---
--- What a field is left holding is its value with the caret at the end of it, which is where a
--- focus that arrived by keyboard has been: tabbing into a field is what a person does to replace
--- what is in it.
---@generic Message
---@param ctx wonderland.plugin.Layout.Context
---@param backwards boolean?
---@return Message | wonderland.plugin.Layout.Internal? message
---@param self wonderland.plugin.Layout<Message>
function Layout:focusNext(ctx, backwards)
	if ctx.ui == nil then
		return nil
	end

	---@type wonderland.Element[]
	local focusable = {}

	collectFocusable(ctx.ui, focusable)

	if #focusable == 0 then
		return nil
	end

	local at = 0

	for index, element in ipairs(focusable) do
			if wonderlandElement.nameOf(element) == ctx.focusedName then
				at = index
				break
			end
		end

	local next = at + (backwards and -1 or 1)

	if next < 1 then
		next = #focusable
	elseif next > #focusable then
		next = 1
	end

	local element = focusable[next]
	if element == nil then return nil end

	ctx.focusedName = wonderlandElement.nameOf(element)
	ctx.cursorPos = #wonderlandElement.inputOf(element)
	ctx.caretAtEnd = nil
	ctx.anchorPos = nil
	ctx.typed = nil
	ctx.caretClick = nil
	ctx.repeatKey, ctx.repeatMods, ctx.repeatAt, ctx.repeatTyped = nil, nil, nil, nil

	return { type = "_inputRefresh"}
end

--- Where a line and a column of the value come to, as a byte of it: the line the value is split into
--- by its breaks, and the column from the start of that line, clamped to what the line holds.
---@param value string
---@param line number
---@param column number
local function byteAt(value, line, column)
	local start = 1

	for _ = 1, line do
			local break_ = value:find("\n", start, true)

			if not break_ then
				return nil
			end

			start = break_ + 1
		end

	return math.min(start - 1 + column, lineEnd(value, start - 1))
end

--- The caret put where a line and a column of the value are, which is what a click in a field comes
--- to. The ui walks the text the field draws, so it says which line a point is on and which byte of
--- it the point is at. A column past the end of its line is the end of it, and a line the value does
--- not have leaves the caret where it was.
---
--- The other end of a selection is a line and a column of its own, which is where a drag started:
--- the two ends are put in one call so that neither is read against a value the other has moved.
---@param window wonderland.RenderWindow
---@param line number
---@param column number # How many bytes of that line come before the caret
---@param anchorLine number? # And where the other end of a selection is, where one was made
---@param anchorColumn number?
---@param self wonderland.plugin.Layout
function Layout:setCaret(window, line, column, anchorLine, anchorColumn)
	local ctx = self.contexts[window]

	if not ctx or not ctx.focusedName or ctx.ui == nil then
		return
	end

	local element = findElementById(assert(ctx.ui), ctx.focusedName)

	if element == nil or bit.band(element.flags, TEXT_INPUT) == 0 then
		return
	end

	-- The value as the keys before this frame have left it, as everywhere else a key is handled.
	local value = ctx.typed or wonderlandElement.inputOf(element)
	local at = byteAt(value, line, column)

	if at == nil then
		return
	end

	ctx.cursorPos = at
	ctx.caretAtEnd = nil

	-- A double click asked for the word at the point rather than the point itself. The ui has
	-- just turned that point into a byte, which is where a word can be measured from.
	if ctx.selectWord then
		ctx.selectWord = nil
		local first, last = wordRange(value, at)

		if first < last then
			ctx.anchorPos, ctx.cursorPos = first, last
		end
	end

	if anchorLine ~= nil then
		ctx.anchorPos = byteAt(value, anchorLine, anchorColumn or 0)
	end
end

--- What a key does to the field that has the keyboard, as the message the app is told. It is one
--- call rather than the body of an event handler because one key is handled more than once: the
--- display repeats a held key, and so does the library -- see `Layout:event`, which says what is
--- repeating, and `UI:tick`, which is what has the clock -- and every one of those is the same key
--- doing the same thing to the value the one before it left.
---@generic Message
---@param window wonderland.RenderWindow
---@param key string # The key itself, which is what a named key is handled as
---@param modifiers winit.KeyModifiers?
---@param typed string # What the key types, which is what a field takes of it and not always the key: the key itself where it types nothing of its own
---@return Message | wonderland.plugin.Layout.Internal? message
---@param self wonderland.plugin.Layout<Message>
function Layout:key(window, key, modifiers, typed)
	local ctx = self.contexts[window]

	if not ctx then
		return nil
	end

	-- Tab is the one key that is not about what has the keyboard but about which thing has it, so
	-- it is answered before anything is looked up -- and it works with nothing focused at all,
	-- which is where a window starts.
	if key == "tab" then
		return self:focusNext(ctx, modifiers ~= nil and modifiers.shift == true)
	end

	if not ctx.focusedName then
		return nil
	end

	local element = findElementById(assert(ctx.ui), ctx.focusedName)

	if element == nil then
		return nil
	end

	-- A thing that answers a click and is not a field is worked by the keyboard as well as by the
	-- pointer when it is the thing the keyboard is on: return or space takes it.
	if bit.band(element.flags, TEXT_INPUT) == 0 then
		if (key == "return" or key == "space") and element.onclick ~= 0 then
			if handlers[element.onclick] ~= nil then return nil end

			return messages[element.onclick]
		end

		return nil
	end

	-- What is typed into is the value as it is now, which is not necessarily the one the last frame
	-- drew: a key is handled as it arrives, and a key held down arrives several times between two
	-- frames. Every key applied to the field the frame drew would apply it to the same value over
	-- and over -- a backspace held down taking the same character each time while the caret walks
	-- back, which is a caret that leaves the text behind rather than deleting it.
	local value = ctx.typed or wonderlandElement.inputOf(element)
	local cursor = caretOf(ctx, element)

	--- The value an edit left the field with, kept for the keys before the next frame and
	--- reported to the app.
	---@param edited string
	local function edit(edited)
		ctx.typed = edited

		local handler = handlers[element.oninput]

		return handler and inputAnswer(handler, edited) or { type = "_inputRefresh"}
	end

	--- The bytes a selection covers, from the earlier end, clamped to what the value holds: the
	--- caret and the anchor, whichever way round they are. A selection of nothing is one byte twice,
	--- which is no selection at all.
	---@return number from
	---@return number to
	local function selected()
		local anchor = ctx.anchorPos
		local limit = #value

		if anchor == nil then
			return math.min(cursor, limit), math.min(cursor, limit)
		end

		anchor = math.min(math.max(anchor, 0), limit)

		local at = math.min(math.max(cursor, 0), limit)

		return math.min(anchor, at), math.max(anchor, at)
	end

	--- What is typed lands where the caret is, over a selection where there is one: a selection is
	--- what a person made to replace it.
	---@param text string
	local function typeIn(text)
		local from, to = selected()

		ctx.anchorPos = nil
		ctx.cursorPos = from + #text

		return edit(value:sub(1, from) .. text .. value:sub(to + 1))
	end

	--- A stretch of the value taken out, with the caret where it was taken from. Every edit that
	--- takes something away goes through this, so a selection is taken away as one thing and the
	--- anchor goes with it.
	---@param from number
	---@param to number
	local function cutOut(from, to)
		ctx.anchorPos = nil
		ctx.cursorPos = from

		return edit(value:sub(1, from) .. value:sub(to + 1))
	end

	--- The caret moved, which is what every key that walks it does: on its own it puts the caret and
	--- forgets the selection, and with shift held it keeps the other end of it where it was, which is
	--- how a selection is made with the keyboard.
	---@param at number
	---@return wonderland.plugin.Layout.Internal
	local function moveTo(at)
		if modifiers ~= nil and modifiers.shift == true then
			if ctx.anchorPos == nil then
				ctx.anchorPos = cursor
			end
		else
			ctx.anchorPos = nil
		end

		ctx.cursorPos = at

		return { type = "_inputRefresh"}
	end

	if key == "escape" then
		ctx.focusedName = nil
		ctx.cursorPos = 0
		ctx.caretAtEnd = nil
		ctx.anchorPos = nil
		return { type = "_inputRefresh"}
	elseif key == "return" then
		local submit = handlers[element.onsubmit]

		-- A paragraph takes the break, and control with return is what sends it: a
		-- field that is one line has nothing to break, so return sends it.
		if bit.band(element.flags, MULTILINE) ~= 0 and not (modifiers and modifiers.ctrl) then
			-- Up to the lines the field is held to: a paragraph with a limit on it is one whose
			-- last line is the last line, so a break typed at the end of it is a key that does
			-- nothing rather than a line that is drawn past the box it was given.
			local most = element.maxLines

			if most > 0 and lineCount(value) >= most then
				return nil
			end

			return typeIn("\n")
		elseif submit then
			return submit(value)
		end
	elseif key == "backspace" then
		-- A selection is taken away as one thing, and a character otherwise: a backspace that took
		-- one byte would leave half of a letter behind.
		local from, to = selected()

		if from < to then
			return cutOut(from, to)
		end

		-- With control it takes the word before the caret rather than the character before it,
		-- which is the same key either way.
		local back = (modifiers ~= nil and modifiers.ctrl == true) ? wordBack(value, cursor) : utf8.back(value, cursor)

		if back < cursor then
			return cutOut(back, cursor)
		end
	elseif key == "delete" then
		local from, to = selected()

		if from < to then
			return cutOut(from, to)
		end

		local ahead = utf8.forward(value, cursor)

		if ahead > cursor then
			return cutOut(cursor, ahead)
		end
	elseif key == "left" then
		-- With control it walks a word rather than a character, which is the same key either way.
		return moveTo(modifiers ~= nil and modifiers.ctrl == true
		and wordBack(value, cursor)
		or utf8.back(value, cursor))
	elseif key == "right" then
		return moveTo(modifiers ~= nil and modifiers.ctrl == true
		and wordForward(value, cursor)
		or utf8.forward(value, cursor))
	elseif key == "home" then
		return moveTo(lineStart(value, cursor) - 1)
	elseif key == "end" then
		return moveTo(lineEnd(value, cursor))
	elseif key == "up" then
		return moveTo(lineAcross(value, cursor, -1))
	elseif key == "down" then
		return moveTo(lineAcross(value, cursor, 1))
	elseif modifiers and modifiers.ctrl then
		if key == "w" then
			-- The word before the caret, or the selection where there is one: what control and w is
			-- in every editor there is.
			local from, to = selected()

			if from < to then
				return cutOut(from, to)
			end

			local back = wordBack(value, cursor)

			if back < cursor then
				return cutOut(back, cursor)
			end
		elseif key == "a" or key:byte(1) == 1 then
			-- Select all: the caret at the end of the value and the other end of the selection at
			-- the start of it.
			ctx.anchorPos, ctx.cursorPos = 0, #value
			ctx.caretClick = nil

			return { type = "_inputRefresh"}
		elseif key == "v" or key == "c" or key == "x" then
			local from, to = selected()

			local clipboardKey = self.clipboardKey
			return clipboardKey(self, element, ctx, key, value, cursor, from, to, edit)
		end
	elseif key == "space" then
		return typeIn(" ")
	elseif typed ~= nil and typed:byte(1) >= 32 and (typed ~= key or #key == 1) then
		-- What is typed is what the key types rather than what it is named: shift and 1 is named 1 and
		-- types "!". A key that types nothing was handed its own name as what it types, so a name of
		-- more than one character is a key this does not handle rather than something typed.
		return typeIn(typed)
	end
end

---@generic Message
---@param self wonderland.plugin.Layout<Message>
---@param event wonderland.Event
---@return Message?
function Layout:event(event)
	if event.name == "focusOut" then
		-- The pointer is not in this window any more, so nothing is under it.
		local ctx = self.contexts[event.window]

		if ctx then
			ctx.pointer = nil

			-- The window does not have the keyboard any more either, so a key that was held down in
			-- it is not held down in it: what repeats stops, and a key released while the window is
			-- away comes back as a release that nothing is repeating.
			ctx.repeatKey, ctx.repeatMods, ctx.repeatAt, ctx.repeatTyped = nil, nil, nil, nil
		end
	elseif event.name == "touchStart" then
		-- A touch that goes down on a box that drags is that box's, where the backend can be told:
		-- the press then goes down with the finger, so a hold is that press staying down rather
		-- than the right button's menu, and the moves after the hold go to the box rather than
		-- scrolling the list under it. What does not claim keeps the platform's touch exactly as it
		-- was. See `captureTouch`, which is what a backend that reads touches offers.
		local ctx = self.contexts[event.window]
		local window = event.window
		local capture = window ~= nil and window.captureTouch or nil

		if ctx ~= nil and capture ~= nil then
			local hit = findTopmostAt(assert(ctx.screen), assert(ctx.root), event.x, event.y, hasTouchDrag)

			if hit ~= nil then
				-- A box dragged both ways has the finger from the start: up and down is its own.
				capture(window, bit.band(hit.element.flags, DRAGS) ~= 0 and 0 or TOUCH_HOLD, event.id)
			end
		end
	elseif event.name == "mouseLeave" then
		-- The pointer is not in the window any more, so nothing is under it. A touch has no
		-- hover: once the finger that stood in for a pointer is off the glass, the place it last
		-- was is not a place anything is, and keeping it would keep that thing hovered until a
		-- pointer moved again -- which on a touch screen may be never.
		local ctx = self.contexts[event.window]

		if ctx then
			ctx.pointer = nil

			-- Nothing is hovered now, so a frame is owed only if something was: the frame the
			-- gpu has is the one drawn with the boxes the pointer left. See `UI:event`.
			ctx.hoverChanged = (ctx.hoverKey or 0) ~= 0 or (ctx.hoverTag or 0) ~= 0
			ctx.pointerDraw = false

			-- What the pointer asked the window to draw it with goes with it: a hand or an
			-- I-beam left over something nobody is over is the same lie as the hover.
			setShape(ctx, nil)
		end
	elseif event.name == "mouseMove" then
		local ctx = self.contexts[event.window]
		if not ctx then return end

		setPointer(ctx, event.x, event.y)

		-- What a move leaves behind is worked out as the event goes by, and what did not change
		-- is not a frame: see `UI:event`, which is what asks for one. A drag is a frame by
		-- itself, whatever is hovered.
		ctx.hoverChanged, ctx.pointerDraw = false, false

		if ctx.barDrag ~= nil then
			local drag = ctx.barDrag
			local hit = drag.hit
			local span = hit.node.height - drag.thumb
			local at = (event.y - drag.grab - hit.absY) / (span > 0 and span or 1)
			local to = math.min(math.max(at, 0), 1) * drag.max

			return scrollMessage(drag.change, nil, to)
		end

		if ctx.padDrag then
			return reportPad(ctx.padDrag, event.x, event.y)
		end

		if ctx.dragging then
			return report(ctx.dragging, event.x, event.y)
		end

		-- A pointer held down in a field is a selection being made: where it is now is the caret, and
		-- where the press was is the other end of it. The point is left for the ui, which is what
		-- knows where the text of the field is: see `UI:caretClick`.
		if ctx.selecting then
			-- A click is rarely held perfectly still, and one that drifted is still a click: until the
			-- pointer has gone further than a hand drifts there is no selection being made.
			local from = ctx.selectFrom
			if not ctx.selectMoved and from ~= nil and withinSlop(event.x, event.y, from.x, from.y) then
				return nil
			end

			ctx.selectMoved = true
			ctx.caretClick = { x = event.x, y = event.y}

			return nil
		end

		-- What the pointer is over, by one numeric walk of the solved tree: the boxes it is inside,
		-- then the answers the event needs from them in the painter's order. A box that takes the
		-- pointer covers what is painted below it -- a page under a dim layer is not over, even
		-- though the pointer's place is inside it -- and what is over the layer stays.
		local screen = assert(ctx.screen)
		local hits, blockZ, blockOrder = collectHover(screen, assert(ctx.root), event.x, event.y)
		local refs = screen.refs

		-- The set the pointer is over, in the numbers `Screen:markPointer` gives the frame it
		-- built: two moves that agree on them are over the same boxes, which is no frame at all.
		-- A count, a sum and a mix of the element indices, because two different sets that agree
		-- on all three are not a set this screen can hold.
		local hoverCount, hoverSum, hoverTag = 0, 0, 0
		local anyWithMouseDown, anyTextInput = false, false
		local edge, edgeZ, edgeOrder = nil, 0, 0
		local handler, handlerX, handlerY = nil, 0, 0
		local handlerWidth, handlerHeight = 0, 0
		local handlerZ, handlerOrder = 0, 0

		for at = 1, hits do
			local z, order = hoverHitZ[at], hoverHitOrder[at]

			if blockOrder == 0 or not paintedBelow(z, order, blockZ, blockOrder) then
				local node = refs[hoverHitIndex[at]]
				if node == nil then error("a node in the hover hits is missing") end
				local element = pointers[node.element]
				if element == nil then error("an element in the hover hits is missing") end
				local flags = element.flags

				if node.visible ~= 0 then
					local elementIndex = node.element

					hoverCount = hoverCount + 1
					hoverSum = hoverSum + elementIndex
					hoverTag = bit.bxor(hoverTag, elementIndex)
				end

				-- An edge that can be dragged is the one shape that is not the pointer: which way it
				-- is dragged is which way its cursor points across the screen or down it. The
				-- topmost one is what a press would take hold of, as it is for everything else.
				if bit.band(flags, RESIZE) ~= 0
				and (edge == nil or z > edgeZ or (z == edgeZ and order > edgeOrder))
				and onResizeEdge(element, event.x, event.y, hoverHitX[at], hoverHitY[at], node) then
					edge = (element.resizeEdge == EDGE_RIGHT or element.resizeEdge == EDGE_LEFT) and "sizewe" or "sizens"
					edgeZ, edgeOrder = z, order
				end

				if bit.band(flags, TEXT_INPUT) ~= 0 then
					anyTextInput = true
				end
				if bit.band(flags, TEXT_INPUT) ~= 0 or bit.band(flags, bit.bor(SLIDE, DRAGS)) ~= 0
				or element.onmousedown ~= 0 or element.onclick ~= 0 then
					anyWithMouseDown = true
				end

				-- What answers a move is the box painted last among those that do: what is drawn
				-- over another is what the pointer is on, and a box drawn under it is not the one
				-- that hears about it.
				if element.onmousemove ~= 0
				and (handler == nil or z > handlerZ or (z == handlerZ and order > handlerOrder)) then
					handler = element
					handlerX, handlerY = hoverHitX[at], hoverHitY[at]
					handlerWidth, handlerHeight = node.width, node.height
					handlerZ, handlerOrder = z, order
				end
			end
		end

		ctx.hoverChanged = hoverCount * 0x100000000 + hoverSum ~= (ctx.hoverKey or 0)
		or hoverTag ~= (ctx.hoverTag or 0)

		-- A field is typed in, not pressed: the I-beam says so even when the field or its row
		-- also answers a click.
		setShape(ctx, edge or (anyTextInput and "text" or anyWithMouseDown and "hand2" or nil))

		if handler ~= nil then
			local tell = handlers[handler.onmousemove]

			if tell then
				-- An element that answers the pointer draws where it is, which is a frame of
				-- the screen already built: `UI:event` walks it again and does not build it.
				ctx.pointerDraw = true

				return tell(event.x - handlerX, event.y - handlerY, handlerWidth, handlerHeight, ctx.modifiers)
			end
		end
	elseif event.name == "mousePress" then
		local ctx = self.contexts[event.window]
		if ctx == nil then return nil end
		setPointer(ctx, event.x, event.y, true)

		-- A press is the hand leaving the keyboard: what was repeating stops, whether or not it
		-- was the field that was pressed.
		ctx.repeatKey, ctx.repeatMods, ctx.repeatAt, ctx.repeatTyped = nil, nil, nil, nil

		-- Which button it was is what says what a press means. A platform that does not name one
		-- -- one of them does not -- is a press of the left one, which is what every press meant
		-- before any of them were named.
		local button = event.button or 1

		-- The button that is not the left one is a menu where the pointer is, and nothing else:
		-- what answers a click is not told about it, and the keyboard stays where it was.
		if button == 3 then
			local pressed = findTopmostAt(assert(ctx.screen), assert(ctx.root), event.x, event.y,
			hasContextMenu)

			if pressed then
				return contextMessage(handlers[pressed.element.oncontextmenu] or messages[pressed.element.oncontextmenu], event.x - pressed.absX,
				event.y - pressed.absY, pressed.node.width, pressed.node.height, ctx.modifiers,
				event.x, event.y)
			end

			-- A field with no menu of its own takes the right button -- a long press, on a phone --
			-- as a press on the word under it: the word is selected, as a double click selects it,
			-- which is what is then copied, cut or typed over.
			local field = findTopmostAt(assert(ctx.screen), assert(ctx.root), event.x, event.y, hasMouseDownOrClick)

			if field and bit.band(field.element.flags, TEXT_INPUT) ~= 0 then
				ctx.focusedName = wonderlandElement.nameOf(field.element)
				ctx.cursorPos = #wonderlandElement.inputOf(field.element)
				ctx.caretAtEnd = nil
				ctx.caretClick = { x = event.x, y = event.y }
				ctx.selectFrom = nil
				ctx.selecting = nil
				ctx.anchorPos = nil
				ctx.selectWord = true
				ctx.typed = nil
			end

			return nil
		end

		if button ~= 1 then
			return nil
		end

		-- A press on a scroll bar is a press on the box the bar belongs to rather than on what is
		-- drawn under it: the bar is over the strip it reserved, and what is behind it is not
		-- something anyone was aiming at.
		local bar = self:barPress(ctx, event.x, event.y)

		if bar ~= nil then
			return bar
		end

		-- A press on the edge of a box that resizes is a press on that edge and nothing else: it is
		-- asked before anything the box itself would do with a press, so a pane that resizes and a
		-- row that is clicked are not the same press twice. What it reports is asked of the app on
		-- the move that follows rather than here: a press on an edge is not a resize until the
		-- pointer has moved, and a frame is nothing to build for a size that has not changed.
		local edgeHit = findResizeEdge(assert(ctx.screen), assert(ctx.root), event.x, event.y)

		if edgeHit ~= nil then
			local drag = resizeFor(edgeHit, edgeHit.element, event.x, event.y)

			ctx.dragging = drag
			setShape(ctx, drag.vertical and "sizens" or "sizewe")

			return nil
		end

		local info = findTopmostAt(assert(ctx.screen), assert(ctx.root), event.x, event.y, hasMouseDownOrClick)

		-- Update focus: set on text input click, clear otherwise
		if info and bit.band(info.element.flags, TEXT_INPUT) ~= 0 then
			ctx.focusedName = wonderlandElement.nameOf(info.element)
			-- Where in what it holds the pointer is, which is not something the layout can work
			-- out: the text a field draws is the app's, and which line and which character of it a
			-- point is at comes from the run the ui walks. Until the ui has placed the caret from
			-- it, the caret is at the end of the value -- which is what a field that draws none
			-- gets, and what every click in one did before the ui knew about it.
			ctx.caretClick = { x = event.x, y = event.y}
			-- Where the press was is the other end of the selection a drag makes: a press that is
			-- let go of where it landed is a caret, and one that is dragged is a selection.
			ctx.selectFrom = { x = event.x, y = event.y}
			ctx.selecting = true
			ctx.selectMoved = nil
			ctx.selectWord = nil
			ctx.anchorPos = nil
			ctx.cursorPos = #wonderlandElement.inputOf(info.element)
			ctx.caretAtEnd = nil
			ctx.typed = nil
		else
			ctx.focusedName = nil
			ctx.cursorPos = 0
			ctx.caretAtEnd = nil
			ctx.caretClick = nil
			ctx.selectFrom = nil
			ctx.selecting = nil
			ctx.selectWord = nil
			ctx.anchorPos = nil
		end

		if info then
			-- The box that draws its own press hears about it before the click does: the click is
			-- what a press is for, and a press that changes the screen still shows its feedback for
			-- the frames that follow. What the handler answers is nothing, so the click below is
			-- still the message the app is told.
			local drew = handlers[info.element.onpress]

			if drew ~= nil then
				drew(event.x - info.absX, event.y - info.absY, info.node.width, info.node.height,
					event.touch == true)
			end

			local now = time.now()
			local isTextInput = bit.band(info.element.flags, TEXT_INPUT) ~= 0
			local isDblClick = (info.element.ondblclick ~= 0 or isTextInput)
			-- A field is known by its name: the first press focuses it, and the screen built for that
			-- may have it as another element.
			and (ctx.lastPressElement == info.element
				or (isTextInput and ctx.lastPressField ~= nil and ctx.lastPressField == ctx.focusedName))
			and ctx.lastPressTime
			and (now - ctx.lastPressTime) <= DOUBLE_CLICK_THRESHOLD
			and withinSlop(event.x, event.y, ctx.lastPressX, ctx.lastPressY)

			ctx.lastPressElement = info.element
			ctx.lastPressField = isTextInput and ctx.focusedName or nil
			ctx.lastPressTime = now
			ctx.lastPressX = event.x
			ctx.lastPressY = event.y

			if isDblClick then
				ctx.lastPressElement = nil
				ctx.lastPressField = nil
				ctx.lastPressTime = nil

				if isTextInput then
					-- The press is already where the caret goes; the ui turns that point into a
					-- byte and setCaret grows it to the word around it.
					ctx.caretClick = { x = event.x, y = event.y}
					ctx.selectFrom = nil
					ctx.selecting = nil
					ctx.anchorPos = nil
					ctx.selectWord = true
				end

				if info.element.ondblclick ~= 0 then
					if handlers[info.element.ondblclick] ~= nil then return nil end

					return messages[info.element.ondblclick]
				end

				return nil
			end

			if info.element.onclick ~= 0 then
				if handlers[info.element.onclick] ~= nil then return nil end

				return messages[info.element.onclick]
			end

			if bit.band(info.element.flags, SLIDE) ~= 0 then
				-- The box is kept, not the pointer's place in it: a drag goes on where the pointer
				-- goes, and it is measured along the box it started in.
				local drag = dragFor(assert(ctx.screen), info, info.element)

				ctx.dragging = drag
				return report(drag, event.x, event.y)
			end

			if bit.band(info.element.flags, DRAGS) ~= 0 then
				local pad = {
					change = assert(handlers[info.element.onchange]),
					x = info.absX,
					y = info.absY,
					width = info.node.width,
					height = info.node.height
				}
				ctx.padDrag = pad
				return reportPad(pad, event.x, event.y)
			end

			local pressed = handlers[info.element.onmousedown]

			if pressed then
				local relX = event.x - info.absX
				local relY = event.y - info.absY
				return pressed(relX, relY, info.node.width, info.node.height, ctx.modifiers)
			end
		end
	elseif event.name == "mouseScroll" then
		local ctx = self.contexts[event.window]

		-- A wheel arrives without a place in the window -- the platform reports that it turned,
		-- not where -- so it goes to the box the pointer was last seen in. A finger dragging the
		-- content says where it is, and that is the box it moves. A window the pointer has never
		-- been in has no box for a wheel, and the app's own event handler is what hears it.
		local x, y = event.x, event.y
		if x == nil and ctx and ctx.pointer ~= nil then x, y = ctx.pointer.x, ctx.pointer.y end

		if ctx and x ~= nil and y ~= nil and (event.dy ~= 0 or event.dx ~= 0) then
			local hit = wheelTarget(ctx, x, y)

			if hit ~= nil and hit.element.onscroll ~= 0 then
				local bar = event.pixels and hit.node.scrolls == 1 and assert(ctx.screen).bars[hit.index - 1] or nil
				if bar ~= nil then
					-- A finger dragging the content is a distance, and the content goes where the
					-- finger put it: an absolute place, as a bar dragged is, kept inside what the
					-- box can scroll. The moves of a drag come faster than frames, and the frame's
					-- offset is behind the last of them, so each goes on from where the last one put
					-- the content. The box is known by its place in the layout: its element is made
					-- again every frame.
					local last = ctx.touchScroll
					local from = hit.node.scroll
					if last ~= nil and last.index == hit.index and time.now() - last.at < 0.25 then
						from = last.to
					end
					local to = math.min(math.max(from + event.dy, 0), bar.max)
					ctx.touchScroll = { index = hit.index, to = to, at = time.now() }
					return scrollMessage(handlers[hit.element.onscroll] or messages[hit.element.onscroll], nil, to)
				end

				-- How far a wheel asks the content to move is the app's to work out: a row of a
				-- list and a page of a document are not the same distance, and what the platform
				-- reports is the wheel turning rather than the distance.
				return scrollMessage(handlers[hit.element.onscroll] or messages[hit.element.onscroll], event.dy ~= 0 and event.dy or event.dx, nil)
			end
		end
	elseif event.name == "fileDrop" then
		local ctx = self.contexts[event.window]

		-- Files dropped on a window go to the innermost box under where they landed that asked for
		-- them, and a window with no box for them hands the event to the app -- which is what a
		-- screen that takes a file anywhere on it does.
		if ctx then
			local hit = findTopmostAt(assert(ctx.screen), assert(ctx.root), event.x, event.y,
			hasDrop)

			if hit then
				return dropMessage(handlers[hit.element.ondrop] or messages[hit.element.ondrop], event.paths or {}, event.x - hit.absX,
				event.y - hit.absY)
			end
		end
	elseif event.name == "keyPress" then
		local ctx = self.contexts[event.window]

		-- A press the keyboard says is one of its own repeats is not a key: what it repeats is the key
		-- the clock is already repeating, and taking it as well would be the two rates added together
		-- -- a hold that takes two characters at some moments and one at others. A keyboard repeating
		-- a key it is holding sends a release and then the press of that repeat together, so which
		-- presses are its own is not something that can be worked out from what arrives: it is what
		-- the keyboard is asked -- see the keyboard in winit, which marks the press of a repeat.
		if self.keyRepeatInterval > 0 and event.repeated == true and ctx ~= nil
		and ctx.repeatKey == event.key then
			return nil
		end

		-- What the key types is what it does to the field, and the key itself is what it types where it
		-- types nothing of its own: a named key is one of those, and is handled as itself.
		local typed = typedBy(event) or event.key
		local keyHandler = self.key
		local message = keyHandler(self, event.window, event.key, event.modifiers, typed)

		-- What is held down from here: the key the ui is to repeat, at the rate it was given. A press
		-- of a key is a press of it whatever the clock was doing -- a key pressed again while the
		-- clock is repeating the same one is a key of its own, and the wait before it repeats starts
		-- here rather than going on with the hold before it.
		if ctx then
			-- What is held, as the keyboard last said: a mouse event does not carry the modifiers, and
			-- a menu or a range of rows is what the modifiers were asked about.
			ctx.modifiers = event.modifiers
			ctx.repeatKey, ctx.repeatMods, ctx.repeatAt, ctx.repeatTyped = nil, nil, nil, nil

			if repeats(event.key, event.modifiers, typed) and ctx.focusedName then
				-- What is repeated is the key, and what it does over again is what it typed: a held
				-- shift and 1 is "!" over and over rather than 1, and the name is what a release of
				-- the key is matched against.
				ctx.repeatKey, ctx.repeatMods = event.key, event.modifiers
				ctx.repeatTyped = typed
			end
		end

		return message
	elseif event.name == "keyRelease" then
		-- The key is up, so what was repeating stops with it: a key that is let go of does not repeat
		-- once more, and nothing else has to arrive to say so. A release the keyboard says is one of
		-- its own repeats is not a key coming up -- the key is still held -- so that one is what the
		-- hold goes on through: see the keyboard in winit, which is what tells them apart.
		local ctx = self.contexts[event.window]

		if ctx then
			ctx.modifiers = event.modifiers

			if ctx.repeatKey == event.key and event.repeated ~= true then
				ctx.repeatKey, ctx.repeatMods, ctx.repeatAt, ctx.repeatTyped = nil, nil, nil, nil
			end
		end
	elseif event.name == "mouseRelease" then
		local ctx = self.contexts[event.window]
		if ctx == nil then return nil end
		setPointer(ctx, event.x, event.y, false)

		local button = event.button or 1

		if button ~= 1 then
			return nil
		end

		if ctx.barDrag ~= nil then
			ctx.barDrag = nil

			return nil
		end

		if ctx.selecting then
			ctx.selecting = nil

			-- The last place the pointer was is a move of its own: a selection dragged to where the
			-- pointer was let go of is the one a person made, and the release does not move it.
			-- One that never went further than a click drifts leaves the caret where the press put it.
			if ctx.selectMoved then
				ctx.caretClick = { x = event.x, y = event.y}
			end

			return nil
		end

		if ctx.padDrag then
			local pad = ctx.padDrag
			ctx.padDrag = nil

			return reportPad(pad, event.x, event.y)
		end

		local drag = ctx.dragging

		if drag then
			ctx.dragging = nil
			return report(drag, event.x, event.y)
		end

		-- A box that drew the press hears that it is over. It is asked of what is under the
		-- pointer now rather than of what the press landed on: a press dragged off the box it began
		-- on is one whose feedback should stop, and a box it was dragged onto never began one.
		local ended = findTopmostAt(assert(ctx.screen), assert(ctx.root), event.x, event.y, hasPressEnd)

		if ended ~= nil then
			local tell = handlers[ended.element.onpressend]

			if tell ~= nil then
				tell()
			end
		end

		local info = findTopmostAt(assert(ctx.screen), assert(ctx.root), event.x, event.y, hasMouseUp)

		if info then
			local relX = event.x - info.absX
			local relY = event.y - info.absY
			local released = handlers[info.element.onmouseup]

			if released then
				return released(relX, relY, info.node.width, info.node.height, ctx.modifiers)
			end
		end
	end
end

---@class wonderland.plugin.Layout.HoverWalk
---@field hits number
---@field blockZ number
---@field blockOrder number
---@field indexes number[]
---@field xs number[]
---@field ys number[]
---@field zs number[]
---@field orders number[]

---@param screen wonderland.Layout.Screen
---@param root number
---@param x number
---@param y number
---@param walk fun(screen: wonderland.Layout.Screen, root: number, x: number, y: number): number, number, number
---@return wonderland.plugin.Layout.HoverWalk
local function hoverWalkResult(screen, root, x, y, walk)
	local hits, blockZ, blockOrder = walk(screen, root, x, y)
	local indexes, xs, ys, zs, orders = {}, {}, {}, {}, {}

	for at = 1, hits do
		indexes[at] = hoverHitIndex[at]
		xs[at] = hoverHitX[at]
		ys[at] = hoverHitY[at]
		zs[at] = hoverHitZ[at]
		orders[at] = hoverHitOrder[at]
	end

	return {
		hits = hits,
		blockZ = blockZ,
		blockOrder = blockOrder,
		indexes = indexes,
		xs = xs,
		ys = ys,
		zs = zs,
		orders = orders,
	}
end

-- The Lua and C hover walks, exposed so the equivalence test can compare them without
-- depending on which path the JIT state switches the dispatch to.
---@param screen wonderland.Layout.Screen
---@param root number
---@param x number
---@param y number
---@return wonderland.plugin.Layout.HoverWalk
function Layout.collectHoverLua(screen, root, x, y)
	return hoverWalkResult(screen, root, x, y, collectHoverLua)
end

if nativeHover ~= nil then
	---@param screen wonderland.Layout.Screen
	---@param root number
	---@param x number
	---@param y number
	---@return wonderland.plugin.Layout.HoverWalk
	function Layout.collectHoverNative(screen, root, x, y)
		return hoverWalkResult(screen, root, x, y, collectHoverNative)
	end
end

return Layout
