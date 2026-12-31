-- What the pointer and the keyboard do to a screen: the wheel and a scroll bar, the buttons that
-- are not the left one, the keyboard going from one thing to the next, and the two things a style
-- says about text -- how tall it is, and what it does when it does not fit.
--
-- These need a screen, so they need a gpu and a font on the machine: they skip where either is
-- missing, the way the rendering tests do.
--
-- A screen is a gpu device of its own, and a machine hands a process a few dozen of them and no
-- more: these tests draw one screen each and ask it everything they have to ask, rather than one
-- screen an assertion.
local test = require("lde-test")
local elementModule = require("wonderland.element")
local wonderland = require("wonderland")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

---@generic T
---@param list T[]?
---@param index number
---@return T
local function itemAt(list, index)
	local value = list ~= nil and list[index] or nil
	if value == nil then error("missing item at " .. tostring(index)) end
	return value
end

---@generic K, V
---@param map table<K, V>
---@param key K
---@return V
local function itemIn(map, key)
	local value = map[key]
	if value == nil then error("missing map entry") end
	return value
end

local FONT_PATHS = {
	"/usr/share/fonts/google-noto/NotoSans-Regular.ttf",
	"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
	"/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf",
	"/usr/share/fonts/TTF/DejaVuSans.ttf",
	"/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
	"/Library/Fonts/Arial.ttf",
	"/System/Library/Fonts/Supplemental/Arial.ttf",
	"C:/Windows/Fonts/arial.ttf",
}

local fontPath = nil
for _, path in ipairs(FONT_PATHS) do
	local file = io.open(path, "rb")

	if file then
		file:close()
		fontPath = path
		break
	end
end

-- A font that draws emoji, which is what a machine draws a check mark with, and which nothing in
-- the test names: a screen has it in the chain it falls back through, which is how a check mark
-- gets drawn at all.
local EMOJI_PATHS = {
	"/usr/share/fonts/google-noto-color-emoji-fonts/Noto-COLRv1.ttf",
	"/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
	"/System/Library/Fonts/Apple Color Emoji.ttc",
	"C:/Windows/Fonts/seguiemj.ttf",
}

local emojiPath = nil
for _, path in ipairs(EMOJI_PATHS) do
	local file = io.open(path, "rb")

	if file then
		file:close()
		emojiPath = path
		break
	end
end

local gpuErr = nil

if fontPath then
	local ok, err = pcall(function()
		local screen = wonderland.headless.new(function()
			return div():children(text("x"))
		end, { width = 8, height = 8, fontPath = assert(fontPath) })

		screen:close()
	end)

	if not ok then
		gpuErr = tostring(err)
		print("interaction tests skipped: " .. gpuErr)
	end
end

local canRender = fontPath ~= nil and gpuErr == nil

---@class InteractionMessage
---@field type string
---@field by number
---@field to number
---@field x number
---@field y number
---@field paths string[]
---@field value string
---@field shift boolean
---@field windowX number
---@field windowY number

local WIDTH, HEIGHT = 200, 140

---@type winit.KeyModifiers
local NO_MODIFIERS = { shift = false, lock = false, ctrl = false, alt = false, super = false }
---@type winit.KeyModifiers
local SHIFT_MODIFIERS = { shift = true, lock = false, ctrl = false, alt = false, super = false }
---@type winit.KeyModifiers
local CTRL_MODIFIERS = { shift = false, lock = false, ctrl = true, alt = false, super = false }

--- A screen of the view, drawn once so that a press has boxes to land on.
---@param view fun(): wonderland.Element
---@param onMessage fun(message: InteractionMessage)?
---@return wonderland.Headless<InteractionMessage>
local function aScreen(view, onMessage)
	local screen = wonderland.headless.new(view, {
		width = WIDTH,
		height = HEIGHT,
		fontPath = assert(fontPath),
		onMessage = onMessage,
	})

	screen:draw()

	return screen
end

--- An event into the screen: a typed event literal already names the window it happened in.
---@generic Message
---@param screen wonderland.Headless<Message>
---@param event wonderland.Event
---@return Message?
local function send(screen, event)
	return screen:event(event)
end

--- The runs of columns with ink on them in a band of rows, which is one run per thing drawn a few
--- pixels apart: the letters of a word are pixels apart, and two things in a row are the gap
--- between them apart.
---@param pixels string
---@param top number
---@param bottom number
local function inkRuns(pixels, top, bottom)
	---@type { first: number, last: number }[]
	local runs = {}
	---@type { first: number, last: number }?
	local current = nil
	local blank = 0

	for x = 0, WIDTH - 1 do
		local inked = false

		for y = top, bottom do
			local at = (y * WIDTH + x) * 4 + 1
			local r, g, b = pixels:byte(at, at + 2)

			if (r or 0) + (g or 0) + (b or 0) > 30 then
				inked = true
				break
			end
		end

		if inked then
			if current ~= nil and blank <= 4 then
				current.last = x
			else
				current = { first = x, last = x }
				runs[#runs + 1] = assert(current)
			end

			blank = 0
		else
			blank = blank + 1
		end
	end

	return runs
end

--- The name an element was given, which is how the layout knows which field has the keyboard.
---@param screen wonderland.Headless
local function focusedName(screen)
	local element = screen.plugins.layout:getCaret(screen.window)

	return element ~= nil and elementModule.nameOf(element) or nil
end

--- The screen as it was solved, and the node it was built from: where the size text came out to and
--- how wide a line that was cut is are read from the nodes.
---@param screen wonderland.Headless
---@return wonderland.Layout.Screen
---@return number root
local function solved(screen)
	local ctx = assert(screen.plugins.layout.contexts[screen.window])

	return assert(ctx.screen), assert(ctx.root)
end

-- A pane of twenty rows of twenty pixels in a box a hundred tall: three hundred pixels of content
-- past what the box shows, which is what its bar is drawn from.
---@class InteractionScrollMessage
---@field type "scroll"
---@field by number?
---@field to number?

---@param onScroll fun(by: number?, to: number?): InteractionScrollMessage
local function aPane(onScroll)
	local rows = {}

	for index = 1, 20 do
		rows[index] = div():style(sty():wrel(1.0):h(20)):children(text(string.format("Row %d", index)))
	end

	return div():style(sty():w(200):h(100):column():bar(8, 20, "#ffffff"))
		:children(rows)
		:scroll(0)
		:onScroll(onScroll)
end

---@param said InteractionScrollMessage[]
---@return fun(by: number?, to: number?): InteractionScrollMessage
local function scrollSaid(said)
	return function(by, to)
		local message = { type = "scroll", by = by, to = to }

		said[#said + 1] = message

		return message
	end
end

test.skipIf(not canRender)("claims a touch that starts on a box that drags, and leaves the rest to the platform", function()
	local claims = {}

	local screen = aScreen(function()
		return div():style(sty():fill():column()):children({
			-- A box that answers the press and the moves after it: what a list that swipes its
			-- rows away, or a row lifted to another place, is made of.
			div():style(sty():w(200):h(40)):onMouseDown(function() end):onMouseMove(function() end),
			-- A box that only answers a click: a track row or a button.
			div():style(sty():w(200):h(40)):onClick({ type = "clicked" }),
			-- A box that answers the press but not a drag: a colour picker's square.
			div():style(sty():w(200):h(40)):onMouseDown(function() end),
		})
	end)

	screen.window.captureTouch = function(_, hold, id)
		claims[#claims + 1] = { hold = hold, id = id }
		return true
	end

	send(screen, { window = screen.window, name = "touchStart", id = 7, x = 20, y = 20, pressure = 1 })
	test.equal(#claims, 1, "the box that drags took the touch")
	test.equal(claims[1].hold, 0.35, "with the hold an app's own gesture times itself against")
	test.equal(claims[1].id, 7, "for the finger that went down")

	send(screen, { window = screen.window, name = "touchStart", id = 2, x = 20, y = 60, pressure = 1 })
	test.equal(#claims, 1, "a box that is only clicked does not: a long press there is still its menu")

	send(screen, { window = screen.window, name = "touchStart", id = 3, x = 20, y = 100, pressure = 1 })
	test.equal(#claims, 1, "nor does one that takes a press and no drag")

	screen.window.captureTouch = nil
	send(screen, { window = screen.window, name = "touchStart", id = 4, x = 20, y = 20, pressure = 1 })
	test.equal(#claims, 1, "and a backend that does not read touches is simply not told")

	screen:close()
end)

test.skipIf(not canRender)("sends a wheel to the box under the pointer that scrolls", function()
	local said = {}

	local screen = aScreen(function()
		return div():style(sty():fill():column()):children({
			aPane(scrollSaid(said)),
			div():style(sty():w(50):h(20)),
		})
	end)

	-- Over the pane: the box under the pointer hears about it, and is told how far it turned.
	send(screen, { window = screen.window, name = "mouseMove", x = 20, y = 20 })

	local message = send(screen, { window = screen.window, name = "mouseScroll", dx = 0, dy = 1 })

	test.truthy(message ~= nil, "the box under the pointer hears the wheel")
	test.equal(assert(message).by, 1)
	test.equal(#said, 1)

	-- Below it: nothing scrolls there, so the event is left for the app, which is what a screen
	-- with no box for it wants.
	send(screen, { window = screen.window, name = "mouseMove", x = 20, y = 115 })

	test.falsy(send(screen, { window = screen.window, name = "mouseScroll", dx = 0, dy = 1 }), "and a wheel elsewhere is nobody's here")
	test.equal(#said, 1)

	screen:close()
end)

-- A wheel over a layer that takes the pointer belongs to nothing under it: the page below an open
-- overlay must not scroll as the wheel turns.
test.skipIf(not canRender)("a wheel over a box that takes the pointer does not scroll under it", function()
	local said = {}

	local screen = aScreen(function()
		return div():style(sty():fill():column()):children({
			aPane(scrollSaid(said)),
			div():style(sty():fill():offset(0, 0):z(10)):blockPointer(),
		})
	end)

	send(screen, { window = screen.window, name = "mouseMove", x = 20, y = 20 })

	test.falsy(send(screen, { window = screen.window, name = "mouseScroll", dx = 0, dy = 1 }), "the layer swallows the wheel")
	test.equal(#said, 0, "and the pane under it does not move")

	screen:close()
end)

test.skipIf(not canRender)("drags the bar of a box that scrolls, and only its bar", function()
	local said = {}

	local screen = aScreen(function()
		return div():style(sty():fill()):children(aPane(scrollSaid(said)))
	end)

	-- A press on a row of the pane is a press on the row, and not on the bar down the side of it.
	send(screen, { window = screen.window, name = "mousePress", x = 100, y = 50, button = 1 })

	test.equal(#said, 0, "a press on the content is not a press on the bar")

	-- The bar is the strip down the right hand side of the pane, eight pixels wide, and the thumb
	-- is the share of the content the box shows: a press below it is a press on the track.
	local pressed = assert(send(screen, { window = screen.window, name = "mousePress", x = 196, y = 50, button = 1 }))

	test.equal(pressed.to, 152, "a press on the track says where in the content the thumb was put")

	local dragged = assert(send(screen, { window = screen.window, name = "mouseMove", x = 196, y = 100 }))

	test.greater(dragged.to, pressed.to, "and a drag goes on moving it")

	send(screen, { window = screen.window, name = "mouseRelease", x = 196, y = 100, button = 1 })

	test.falsy(send(screen, { window = screen.window, name = "mouseMove", x = 196, y = 60 }), "until it is let go of")

	screen:close()
end)

test.skipIf(not canRender)("keeps the ends of a bar for buttons that ask for a notch", function()
	local said, bar = {}, {}

	local screen = aScreen(function()
		local pane = aPane(scrollSaid(said))

		pane:style(sty():w(200):h(100):column():pad(6):bar(8, 10, "#00000000", 15)):scroll(150):canvas(function(canvas)
			bar.width, bar.top, bar.thumb, bar.ends, bar.boxY = canvas.barWidth, canvas.barTop, canvas.barThumb, canvas.barEnds, canvas.boxY
		end)

		return div():style(sty():fill()):children(pane)
	end)

	---@param name string
	---@param y number
	local function at(name, y) return send(screen, { window = screen.window, name = name, x = 196, y = y, button = 1 }) end

	-- What a canvas is told is what is pressed: seventy pixels between the ends, and the thumb is
	-- where the content is in them.
	screen:draw()
	test.equal(bar.width, 8)
	test.equal(bar.ends, 15)
	local top = bar.top - bar.boxY
	test.truthy(top > 15 and top + bar.thumb < 85, "the thumb is between the ends")

	test.equal(assert(at("mousePress", 4)).by, -1, "the upper end is up")
	test.falsy(at("mouseMove", 60), "and takes hold of nothing")
	at("mouseRelease", 60)
	test.equal(assert(at("mousePress", 90)).by, 1, "the lower one is down")
	at("mouseRelease", 90)

	local held = assert(at("mousePress", math.floor(top + bar.thumb / 2)))
	test.truthy(math.abs(held.to - 150) < 6, "taking hold of the thumb leaves the content where it is")
	local last = assert(at("mouseMove", 100)).to
	at("mouseMove", 0)
	test.equal(assert(at("mouseMove", 200)).to, last, "it goes as far as there is")
	test.equal(assert(at("mouseMove", 0)).to, 0, "and back to the beginning")
	at("mouseRelease", 0)

	screen:close()
end)

test.skipIf(not canRender)("gives a press of the right button to the context menu alone", function()
	---@type InteractionMessage[]
	local seen = {}
	---@type winit.KeyModifiers?
	local held = nil

	local screen = aScreen(function()
		return div():style(sty():fill():column()):children({
			div():style(sty():w(100):h(60)):children(text("a row"))
				:onClick({ type = "click" })
				:onContextMenu(function(x, y, _, _, _, windowX, windowY)
					return { type = "menu", x = x, y = y, windowX = windowX, windowY = windowY }
				end),
			div():style(sty():w(100):h(60)):onMouseDown(function(_, _, _, _, modifiers)
				---@cast modifiers winit.KeyModifiers
				held = modifiers

				return { type = "pressed" }
			end),
		})
	end, function(message)
		seen[#seen + 1] = message
	end)

	local message = send(screen, { window = screen.window, name = "mousePress", x = 20, y = 20, button = 3 })

	test.equal(assert(message).type, "menu", "the right button opens a menu")
	test.equal(assert(message).x, 20, "where in the box it was pressed")
	test.equal(assert(message).windowX, 20, "and where in the window")
	test.equal(assert(message).windowY, 20)

	send(screen, { window = screen.window, name = "mouseRelease", x = 20, y = 20, button = 3 })

	test.equal(#seen, 1, "and neither the press nor the release is a click")

	screen:click(20, 20)

	test.equal(#seen, 2, "the left button is a click, and only a click")
	test.equal(itemAt(seen, 2).type, "click")

	-- A mouse event carries no modifiers, so what is held is what the keyboard last said: a person
	-- holds shift down before pressing the pointer. What a press is told about is a box that is not
	-- a click: a click answers first, and a press after it is never reached.
	send(screen, { window = screen.window, name = "keyPress", key = "left-shift", modifiers = SHIFT_MODIFIERS })
	send(screen, { window = screen.window, name = "mousePress", x = 20, y = 100, button = 1 })

	test.truthy(held ~= nil, "and a press is told what was held")
	test.equal(assert(held).shift, true)

	screen:close()
end)

--- A field that reports what is typed into it.
---@param name string
local function aField(name)
	return div():style(sty():w(100):h(20)):input({
		name = name,
		value = "",
		oninput = function(value)
			return { type = "typed", value = value }
		end,
	})
end

test.skipIf(not canRender)("moves the keyboard with tab, and works what it lands on", function()
	---@type InteractionMessage[]
	local seen = {}

	local screen = aScreen(function()
		return div():style(sty():fill():column()):children({
			aField("first"),
			aField("second"),
			div():style(sty():w(100):h(20)):focus(sty():bg("#333333")):named("button"):onClick({
				type = "pressed",
			}),
		})
	end, function(message)
		seen[#seen + 1] = message
	end)

	---@return number
	local function presses()
		---@type InteractionMessage[]
		local messages = seen
		local count = 0

		for index = 1, #messages do
			local message = messages[index]
			if message.type == "pressed" then
				count = count + 1
			end
		end

		return count
	end

	test.equal(focusedName(screen), nil, "nothing has the keyboard to begin with")

	screen:click(10, 10)

	test.equal(focusedName(screen), "first", "a click puts the keyboard in the field it landed in")

	send(screen, { window = screen.window, name = "keyPress", key = "tab", modifiers = NO_MODIFIERS })

	test.equal(focusedName(screen), "second", "tab goes to the field after it")

	send(screen, { window = screen.window, name = "keyPress", key = "tab", modifiers = SHIFT_MODIFIERS })

	test.equal(focusedName(screen), "first", "and shift with it goes back")

	send(screen, { window = screen.window, name = "keyPress", key = "tab", modifiers = SHIFT_MODIFIERS })
	screen:draw()

	test.equal(focusedName(screen), nil, "and back past the first is the last thing on the screen")
	test.equal(itemIn(screen.plugins.layout.contexts, screen.window).focusedName, "button",
		"which is the thing that answers a click, and has no caret")

	send(screen, { window = screen.window, name = "keyPress", key = "tab", modifiers = NO_MODIFIERS })

	test.equal(focusedName(screen), "first", "tab carries on around the screen")

	-- On to the second field and then to the thing that answers a click, which is what the work
	-- below is about.
	send(screen, { window = screen.window, name = "keyPress", key = "tab", modifiers = NO_MODIFIERS })
	send(screen, { window = screen.window, name = "keyPress", key = "tab", modifiers = NO_MODIFIERS })
	screen:draw()

	test.equal(focusedName(screen), nil, "the thing after the last field has no caret")
	test.falsy(screen.plugins.ui:caretFor(screen.window),
		"and nothing for a screen to blink every half second: a caret is what a field has")

	send(screen, { window = screen.window, name = "keyPress", key = "return", modifiers = NO_MODIFIERS })

	test.equal(presses(), 1, "and return works it")

	send(screen, { window = screen.window, name = "keyPress", key = "space", modifiers = NO_MODIFIERS })

	test.equal(presses(), 2, "and so does space")

	screen:close()
end)

-- A box that asks for what is left is given nothing where nothing is left, rather than a share of
-- what is not there: a box with a negative width is drawn inside out, and the line after it lands
-- on top of it -- which reads as a rendering fault rather than as a row with no room in it.
-- What the pointer is drawn with over a box that resizes: an edge is a cursor of its own where the
-- platform has one, and a hand where it does not -- a shape asked for by a name a backend does not
-- know is one it falls over on, so a window that lists nothing is asked for nothing new.
test.skipIf(not canRender)("the pointer over a resizable edge is drawn as the cursor for it", function()
	local asked = {}

	local screen = aScreen(function()
		return div():style(sty():fill():row()):children(
			div():style(sty():w(100):hrel(1.0)):resize({ edge = "right", grab = 8,
				onchange = function(size) return { type = "resized", size = size } end })
		)
	end)

	-- A window that draws resize cursors says so, and a screen with no window has none of this:
	-- the stand-in is given the two calls a window has.
	screen.window.cursors = { pointer = true, hand2 = true, sizewe = true, sizens = true }
	screen.window.setCursor = function(_, shape)
		asked[#asked + 1] = shape
	end
	screen.window.resetCursor = function()
		asked[#asked + 1] = "default"
	end

	---@param x number
	---@param y number
	local function move(x, y)
		send(screen, { window = screen.window, name = "mouseMove", x = x, y = y })
	end

	move(50, 70)
	test.equal(#asked, 0, "a pointer in the middle of a box is left as it was")

	move(97, 70)
	test.equal(asked[#asked], "sizewe", "and one on the edge it resizes by is the cursor across it")

	-- Asked once: setting a cursor is a round trip to the server, and a move that changes nothing
	-- about what the pointer is over is not a second one.
	move(96, 70)
	test.equal(#asked, 1, "which is asked for once while it stays on the edge")

	move(50, 70)
	test.equal(asked[#asked], "default", "and letting go of the edge is the cursor it had")

	screen:close()
end)

test.skipIf(not canRender)("an edge on a window with no such cursor is a hand", function()
	local asked = {}

	local screen = aScreen(function()
		return div():style(sty():fill():column()):children(
			div():style(sty():hrel(1.0):wrel(1.0)):resize({ edge = "bottom", grab = 8,
				onchange = function(size) return { type = "resized", size = size } end })
		)
	end)

	-- Every window has the hand: a backend that draws no resize cursor is asked for the one it has,
	-- which is what the pointer over something draggable is.
	screen.window.setCursor = function(_, shape)
		asked[#asked + 1] = shape
	end
	screen.window.resetCursor = function()
		asked[#asked + 1] = "default"
	end

	send(screen, { window = screen.window, name = "mouseMove", x = 100, y = 137 })

	test.equal(asked[#asked], "hand2", "the bottom edge of a box is grabbed with a hand")

	screen:close()
end)

test.skipIf(not canRender)("a share of nothing is nothing rather than less than nothing", function()
	local screen = aScreen(function()
		-- A row of forty with a hundred pixels of children in it: nothing is left over, so what is
		-- left over is nothing rather than the negative number the arithmetic comes to.
		return div():style(sty():row():w(40):h(20):gap(8):bg("#000000")):children({
			div():style(sty():w(100):h(20)),
			div():style(sty():w("auto"):h(20)),
		})
	end)

	local nodes, root = solved(screen)

	test.equal(nodes:node(root + 1).width, 100, "the box that asked for more than there is gets it")
	test.equal(nodes:node(root + 2).width, 0, "and the one beside it gets what is left, which is nothing")

	screen:close()
end)

test.skipIf(not canRender)("draws text at the size and in the family a style names", function()
	local screen = aScreen(function()
		return div():style(sty():fill():column():gap(4):bg("#000000")):children({
			text("Hxg"):style(sty():fg("#ffffff")),
			text("Hxg"):style(sty():fg("#ffffff"):text("xs")),
			text("Hxg"):style(sty():fg("#ffffff"):text(30)),
			text("Hxg"):style(sty():fg("#ffffff"):text("3xl")),
			text("Hxg"):style(sty():fg("#ffffff"):font("A Family Nobody Has")),
		})
	end)

	local nodes, root = solved(screen)
	local base = nodes:node(root + 1).height
	local small = nodes:node(root + 2).height
	local counted = nodes:node(root + 3).height
	local named = nodes:node(root + 4).height
	local unknown = nodes:node(root + 5).height

	test.greater(base, small, "a size below the one an app starts at is shorter than it")
	test.greater(counted, base, "and one above it is taller")
	test.equal(named, counted, "a size from the scale is the pixels it names")
	test.greater(unknown, 0, "and a family this machine does not have is drawn in one it has")

	screen:close()
end)

test.skipIf(not canRender)("cuts a line that does not fit to the room it has", function()
	local screen = aScreen(function()
		-- One unbroken word: a space between words is wider than the gaps a font leaves inside
		-- one, and a run of ink would then be two runs for reasons that are not the line being
		-- drawn twice.
		local title = "averylongtitlefarwithoutspaces"

		return div():style(sty():fill():column():bg("#000000")):children({
			div():style(sty():w(40):h(20)):children(
				text(title):style(sty():fg("#ffffff"):ellipsis())
			),
			div():style(sty():w(40):h(20)):children(text(title):style(sty():fg("#ffffff"))),
			div():style(sty():w(100):h(20):row():gap(8)):children({
				text(title):style(sty():fg("#ffffff"):ellipsis()),
				text("3:21"):style(sty():fg("#ffffff")),
			}),
		})
	end)

	local pixels = assert(screen:getPixels())
	local cut = inkRuns(pixels, 0, 19)
	local whole = inkRuns(pixels, 20, 39)
	local row = inkRuns(pixels, 40, 59)

	screen:close()

	local cutFirst, wholeLast = itemAt(cut, 1), itemAt(whole, #whole)
	local rowFirst, rowSecond = itemAt(row, 1), itemAt(row, 2)
	test.equal(#cut, 1, "a line asked to be cut is drawn once")
	test.truthy(cutFirst.last <= 39, string.format("and stops at its box, at %d", cutFirst.last))
	test.greater(wholeLast.last, 40, "while one that was not draws past the box it is in")
	test.greater(wholeLast.last, cutFirst.last, "which is shorter than what it would have been")

	test.equal(#row, 2, "a title beside a duration in a row is two things drawn")
	test.truthy(rowFirst.last < rowSecond.first, "and the title stops before the time beside it starts")
	test.greater(rowSecond.last, 60, "which is where the row put it")
end)

test.skipIf(not canRender)("lays a cut line out as wide as it was cut to", function()
	local screen = aScreen(function()
		return div():style(sty():fill():column():bg("#000000")):children(
			div():style(sty():w(60):h(20)):children(
				text("a title far too long for its box"):style(sty():fg("#ffffff"):ellipsis())
			)
		)
	end)

	local nodes, root = solved(screen)
	local line = nodes:node(root + 2)

	screen:close()

	test.truthy(line.width < 60, string.format("the line is as wide as it was cut to, at %f", line.width))
	test.greater(line.width, 0, "and something of it is left")
end)

test.skipIf(not canRender)("pastes into the field that has the keyboard, and copies and cuts what it holds", function()
	---@type InteractionMessage[]
	local seen = {}

	local screen = aScreen(function()
		return div():style(sty():fill():column()):children(aField("notes"))
	end, function(message)
		seen[#seen + 1] = message
	end)

	screen:click(10, 10)

	test.truthy(screen.clipboard ~= nil, "a screen has a clipboard of its own to paste from")

	screen.clipboard:setText("pasted text")
	send(screen, { window = screen.window, name = "keyPress", key = "v", modifiers = CTRL_MODIFIERS })

	test.equal(#seen, 1, "the field is told what it holds after a paste")
	test.equal(itemAt(seen, 1).value, "pasted text")

	-- What was pasted is behind the caret, so a second paste lands after it.
	send(screen, { window = screen.window, name = "keyPress", key = "v", modifiers = CTRL_MODIFIERS })

	test.equal(itemAt(seen, 2).value, "pasted textpasted text")

	-- A field of one line takes the first line of what was pasted: a paste of a paragraph into a
	-- name is a name.
	screen.clipboard:setText("first line\nsecond line")
	send(screen, { window = screen.window, name = "keyPress", key = "v", modifiers = CTRL_MODIFIERS })

	test.equal(itemAt(seen, 3).value, "pasted textpasted textfirst line")

	-- Copying takes the whole value, which is all a field without a selection has to give.
	send(screen, { window = screen.window, name = "keyPress", key = "c", modifiers = CTRL_MODIFIERS })

	test.equal(screen.clipboard:getText(), itemAt(seen, 3).value, "what the field holds is what the clipboard holds")
	test.equal(#seen, 3, "and copying changes nothing about the field")

	send(screen, { window = screen.window, name = "keyPress", key = "x", modifiers = CTRL_MODIFIERS })

	test.equal(screen.clipboard:getText(), "pasted textpasted textfirst line", "cutting copies it")
	test.equal(itemAt(seen, 4).value, "", "and takes it out of the field")

	screen:close()
end)

---@class DroppedMessage
---@field type "dropped"
---@field paths string[]
---@field x number
---@field y number

---@param paths string[]
---@param x number
---@param y number
---@return DroppedMessage
local function onDropped(paths, x, y)
	local message = { type = "dropped", paths = paths, x = x, y = y }

	return message
end

test.skipIf(not canRender)("gives files dropped on a window to the box they landed on", function()
	local dropped = {}

	---@param paths string[]
	---@param x number
	---@param y number
	---@return DroppedMessage
	local function recordDrop(paths, x, y)
		local message = onDropped(paths, x, y)

		dropped[#dropped + 1] = message

		return message
	end

	local screen = aScreen(function()
		return div():style(sty():fill():column()):children({
			div():style(sty():w(200):h(60):bg("#202020")):onDrop(recordDrop),
			div():style(sty():w(200):h(60):bg("#101010")),
		})
	end)

	local message = send(screen, {
		window = screen.window,
		name = "fileDrop",
		paths = { "/music/one.flac", "/music/two.flac" },
		x = 40,
		y = 20,
	})

	test.equal(assert(message).type, "dropped", "the box the files landed on hears about them")
	test.equal(assert(message).paths[1], "/music/one.flac", "and is told which files they were")
	test.equal(assert(message).x, 40, "and where in it they landed")
	test.equal(#dropped, 1)

	-- A box that asked for nothing is not what a drop is for, and the event is left for the app,
	-- which is what a screen that takes a file anywhere does.
	test.falsy(send(screen, { window = screen.window, name = "fileDrop", paths = { "/music/three.flac" }, x = 40, y = 100 }))
	test.equal(#dropped, 1)

	screen:close()
end)

test.skipIf(not canRender or emojiPath == nil)("draws an emoji in its own colours", function()
	-- The emoji face itself is the default here, rather than whatever family a fallback chain
	-- happens to choose: which of the machine's fonts draws a check mark is a question about the
	-- machine, and this test is about what a colour glyph looks like when it is drawn.
	local screen = wonderland.headless.new(function()
		return div():style(sty():fill():bg("#000000")):children(
			text("✅"):style(sty():fg("#ffffff"):text(32))
		)
	end, { width = WIDTH, height = HEIGHT, fontPath = assert(emojiPath) })
	screen:draw()

	local pixels = assert(screen:getPixels())

	screen:close()

	-- What is drawn where the check mark is is the emoji's own colours -- a green square with a
	-- white check on it -- rather than the colour the text is in, which here is white: a white
	-- square would be a screen with no green on it at all.
	local green, white = 0, 0

	for y = 0, HEIGHT - 1 do
		for x = 0, WIDTH - 1 do
			local at = (y * WIDTH + x) * 4 + 1
			local r, g, b = pixels:byte(at, at + 2)

			r, g, b = r or 0, g or 0, b or 0

			if g > r + 30 and g > b + 30 then
				green = green + 1
			elseif r > 200 and g > 200 and b > 200 then
				white = white + 1
			end
		end
	end

	test.greater(green, 40, string.format("the square of it is its own green: %d pixels", green))
	test.greater(white, 4, "and the check on it is drawn as it is")
end)

test.skipIf(not canRender)("a text field asks for the typing cursor, even when it also clicks", function()
	local asked = {}

	local screen = aScreen(function()
		return div():style(sty():fill()):children(
			div():style(sty():w(200):h(40)):input({
				name = "field",
				value = "",
				oninput = function() return { type = "typed" } end,
			}):onClick({ type = "focused" })
		)
	end)

	screen.window.cursors = { text = true, hand2 = true }
	screen.window.setCursor = function(_, shape)
		asked[#asked + 1] = shape
	end
	screen.window.resetCursor = function()
		asked[#asked + 1] = "default"
	end

	send(screen, { window = screen.window, name = "mouseMove", x = 50, y = 20 })
	test.equal(asked[#asked], "text", "a field is typed in, not pressed")

	screen:close()
end)

test.skipIf(not canRender)("drags a box both ways, held to it wherever the pointer goes", function()
	local screen = aScreen(function()
		return div():style(sty():fill():column()):children({
			div():style(sty():w(100):h(50)):onDrag(function(x, y, width, height)
				return { type = "aim", x = x / width, y = y / height }
			end)
		})
	end)
	local claimed
	screen.window.captureTouch = function(_, hold)
		claimed = hold
		return true
	end
	send(screen, { window = screen.window, name = "touchStart", id = 1, x = 20, y = 20, pressure = 1 })
	test.equal(claimed, 0, "a finger moving up or down in it is not scrolling")

	local window = screen.window
	local said = assert(send(screen, { window = window, name = "mousePress", x = 25, y = 25, button = 1 }))
	test.equal(said.x, 0.25)
	test.equal(said.y, 0.5)
	said = assert(send(screen, { window = window, name = "mouseMove", x = 190, y = -40 }))
	test.equal(said.x, 1, "past its edge is its edge")
	test.equal(said.y, 0)
	test.falsy(send(screen, { window = window, name = "mouseMove", x = 195, y = -60 }), "and the same place again is not said twice")
	said = assert(send(screen, { window = window, name = "mouseRelease", x = 50, y = 25, button = 1 }))
	test.equal(said.x, 0.5, "where it was let go of is where it stays")
	test.falsy(send(screen, { window = window, name = "mouseMove", x = 10, y = 10 }), "and then it is over")

	screen:close()
end)
