-- A screen with no window behind it, which is how the ui is checked: it is rendered
-- offscreen and the pixels it produced are asserted.
local ffi = require("ffi")
local test = require("lde-test")

---@class HeadlessMessage
---@field type string
---@field value string
---@field size number
---@field by number
---@field row number

local image = require("image")
local wonderland = require("wonderland")
local Atlas = require("wonderland.font.atlas")
local elements = require("wonderland.element")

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

--- Hand a typed event to the screen, the way the window loop would.
---@param screen wonderland.Headless<unknown>
---@param event wonderland.Event
local function sendEvent(screen, event)
	return screen:event(event)
end

-- The fixtures are found beside this file rather than by the working directory a test is run from.
local HERE = (debug.getinfo(1, "S").source:sub(2):match("^(.*)[/\\]") or ".")
local SPINNER = HERE .. "/fixtures/spinner.gif"

local CHARACTERS = " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"

---@type winit.KeyModifiers
local NO_MODIFIERS = { shift = false, lock = false, ctrl = false, alt = false, super = false }

---@param overrides table<string, boolean>?
---@return winit.KeyModifiers
local function modifiersOf(overrides)
	if overrides == nil then return NO_MODIFIERS end

	return {
		shift = overrides.shift == true,
		lock = overrides.lock == true,
		ctrl = overrides.ctrl == true,
		alt = overrides.alt == true,
		super = overrides.super == true,
	}
end


-- Any font will do; the test skips where the machine has none.
local FONT_PATHS = {
	"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
	"/usr/share/fonts/dejavu/DejaVuSans.ttf",
	"/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf",
	"/usr/share/fonts/TTF/DejaVuSans.ttf",
	"/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
	"/usr/share/fonts/google-noto/NotoSans-Regular.ttf",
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

-- Rendering needs a gpu, which a build machine may not have: rather than fail there,
-- say why and skip. The renderer needs no window, only a device.
local gpuErr = nil
if fontPath then
	local ok, err = pcall(function()
		local screen = wonderland.headless.new(function()
			return div()
		end, { width = 8, height = 8, fontPath = assert(fontPath) })

		screen:close()
	end)

	if not ok then
		gpuErr = tostring(err)
		print("headless tests skipped: " .. gpuErr)
	end
end

local canRender = fontPath ~= nil and gpuErr == nil

-- Whether this machine draws arabic at all, asked of the chain an app's text is drawn through: a
-- machine with no arabic on it skips the tests below rather than failing them.
local drawsArabic = false

if canRender then
	local Registry = require("wonderland.font.registry")
	local reader = require("wonderland.font.reader")

	local ok, found = pcall(function()
		for _, path in ipairs(Registry.new():fallbacks("sans-serif")) do
			---@type wonderland.font.Face?
			local face = reader.open(path, 0)

			if face ~= nil and face:hasGlyph(0x645) then
				return true
			end
		end

		return false
	end)

	drawsArabic = ok and found == true
end

local WHITE = { r = 1.0, g = 1.0, b = 1.0, a = 1.0 }
local BLACK = { r = 0.0, g = 0.0, b = 0.0, a = 1.0 }
local BLUE = { r = 0.0, g = 0.0, b = 1.0, a = 1.0 }

---@param pixels string
---@param width number
---@param x number
---@param y number
local function pixelAt(pixels, width, x, y)
	local first = (y * width + x) * 4 + 1
	local r, g, b, a = pixels:byte(first, first + 3)

	return tonumber(r) or 0, tonumber(g) or 0, tonumber(b) or 0, tonumber(a) or 0
end

---@class InkRun
---@field first number # Leftmost column with ink on it
---@field last number # Rightmost one

--- The columns that have ink on them, as one run per group of touching glyphs.
---@param pixels string
---@param width number
---@param height number
local function inkRuns(pixels, width, height)
	---@type InkRun[]
	local runs = {}
	---@type InkRun?
	local current = nil

	for x = 0, width - 1 do
		local covered = false
		for y = 0, height - 1 do
			local r, g, b = pixelAt(pixels, width, x, y)
			if (r or 0) + (g or 0) + (b or 0) > 30 then
				covered = true
				break
			end
		end

		if covered then
			if current then
				current.last = x
			else
				---@type InkRun
				current = { first = x, last = x }
			end
		elseif current then
			runs[#runs + 1] = current
			current = nil
		end
	end

	if current then
		runs[#runs + 1] = current
	end

	return runs
end

---@param width number
---@param height number
---@param value string
---@param align "start" | "center"
---@return string pixels
---@return number screenWidth
local function renderText(width, height, value, align)
	local screen = wonderland.headless.new(function()
		return div():style({
			direction = "column",
			justify = "center",
			align = align,
			bg = { r = 0.0, g = 0.0, b = 0.0, a = 1.0 },
		}):children({
			text(value):style({ fg = WHITE }),
		})
	end, { width = width, height = height, fontPath = assert(fontPath) })

	screen:draw()
	local pixels = assert((screen:getPixels()))
	screen:close()

	return pixels, width
end

test.skipIf(not canRender)("draws the background it was asked for", function()
	local screen = wonderland.headless.new(function()
		return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 }, bg = { r = 0.25, g = 0.5, b = 0.75, a = 1.0 } })
	end, { width = 4, height = 4, fontPath = assert(fontPath) })

	screen:draw()
	local pixels = assert((screen:getPixels()))
	screen:close()

	local r, g, b, a = pixelAt(pixels, 4, 2, 2)

	-- The colour is written as a float and read back as a byte, so allow the one the
	-- conversion can differ by.
	---@param value number?
	---@param expected number
	---@return boolean
	local function near(value, expected)
		return value ~= nil and math.abs(value - expected) <= 1
	end

	test.truthy(near(r, 64), "a quarter of the way to white")
	test.truthy(near(g, 127))
	test.truthy(near(b, 191))
	test.equal(a, 255)
end)

test.skipIf(not canRender)("draws text where the layout put it", function()
	local pixels, width = renderText(40, 30, "abc", "start")

	-- Being laid out from the left, the ink starts at the left edge and stops well short of the
	-- right one, and it reaches across the room three letters take. Where one letter's ink stops and
	-- the next one's starts is the rasteriser's business -- letters set at the spacing the font asks
	-- for can meet at a pixel -- so what is counted here is the line, not its gaps.
	local inked = inkRuns(pixels, width, 30)
	local first, last = itemAt(inked, 1), itemAt(inked, #inked)

	test.truthy(first ~= nil, "the line is drawn")
	test.truthy(first.first <= 2, "the first starts at the left edge")
	test.truthy(last.last < 34, "and the last does not reach the right edge")
	test.truthy(last.last - first.first >= 18, "and the three letters take the room they take")
end)

-- A glyph quad is exactly as wide as its ink, so a quad that starts halfway across a
-- pixel loses its last column: the fragment at its right edge falls outside it. The
-- same letter centred is therefore the case that used to come out clipped.
test.skipIf(not canRender)("draws a glyph the same width wherever it lands", function()
	local left, leftWidth = renderText(40, 30, "w", "start")
	local centred, centredWidth = renderText(101, 30, "w", "center")

	local leftRuns = inkRuns(left, leftWidth, 30)
	local centredRuns = inkRuns(centred, centredWidth, 30)

	test.equal(#leftRuns, 1, "one letter, one run of ink")
	test.equal(#centredRuns, 1)

	local leftFirst, centredFirst = itemAt(leftRuns, 1), itemAt(centredRuns, 1)
	local drawnWidth = leftFirst.last - leftFirst.first + 1
	local centredDrawn = centredFirst.last - centredFirst.first + 1
	test.equal(centredDrawn, drawnWidth, "a centred glyph keeps every column")

	local atlas = assert(Atlas.fromPath({ characters = CHARACTERS, pixelHeight = 18 }, assert(fontPath)))
	local glyph = atlas:getCharUVs("w")
	test.equal(drawnWidth, math.ceil(glyph.width), "and it is as wide as the atlas says")
end)

-- The frame buffers start at a screenful and grow, and writing past the end of one used
-- to be a hard error, which a long enough list reached.
test.skipIf(not canRender)("draws a screen bigger than the buffers it started with", function()
	local ROWS = 300

	local screen = wonderland.headless.new(function()
		local rows = {}

		for index = 1, ROWS do
			rows[index] = div():style({
				direction = "row",
				width = { rel = 1.0 },
				height = { abs = 20 },
			}):children({
				text(string.format("Row %d of the list", index)):style({ fg = WHITE }),
			})
		end

		return div():style({
			direction = "column",
			bg = { r = 0.0, g = 0.0, b = 0.0, a = 1.0 },
		}):children(rows)
	-- The window is the clip a frame starts with, so a screen whose frame is meant to be enormous
	-- has to be enormous: what is outside it is not drawn.
	end, { width = 400, height = 6200, fontPath = assert(fontPath) })

	screen:draw()

	local ctx = assert(screen.plugins.render:getContext(screen.window))
	test.greater(ctx.quads, 4096, "the frame is past what the buffers start with")

	local pixels = assert((screen:getPixels()))
	screen:close()

	local runs = inkRuns(pixels, 400, 6200)
	test.greater(#runs, 0, "and it drew the first rows of it")
end)

-- The frame is written into one buffer that is kept, rather than a table of numbers
-- built and thrown away per repaint.
test.skipIf(not canRender)("writes a repaint into the buffer it already has", function()
	local screen = wonderland.headless.new(function()
		return div():style({
			direction = "column",
			bg = { r = 0.0, g = 0.0, b = 0.0, a = 1.0 },
		}):children({
			text("a line of text"):style({ fg = WHITE }),
		})
	end, { width = 200, height = 60, fontPath = assert(fontPath) })

	local batch = screen.plugins.ui.batch

	screen:draw()
	local instances, capacity, quads = batch.instances, batch.capacity, batch.quads

	screen:draw()
	test.truthy(batch.instances == instances, "the same memory is written into again")
	test.equal(batch.capacity, capacity, "and a frame the same size does not grow it")
	test.equal(batch.quads, quads, "and the same screen makes the same quads")

	screen:close()
end)

-- The layout is one flat array of plain data, so a repaint that comes out the same as the
-- frame the gpu already has rebuilds nothing.
test.skipIf(not canRender)("a repaint that comes out the same is not built again", function()
	local screen = wonderland.headless.new(function()
		return div():style({ bg = { r = 0.0, g = 0.0, b = 0.0, a = 1.0 } }):children(
			text("a line of text"):style({ fg = WHITE })
		)
	end, { width = 200, height = 60, fontPath = assert(fontPath) })

	local ui = screen.plugins.ui
	local ctx = assert(screen.plugins.layout.contexts[screen.window])

	screen:draw()
	local quads = ui.batch.quads
	test.greater(quads, 0, "the first frame is always built")

	ui:refreshView(screen.window)
	test.falsy(assert(ctx.screen).changed, "the second came out the same")
	test.equal(ui.batch.quads, quads, "so nothing was built")

	screen:close()
end)

-- Which is only safe because a line carries the id of the run it measured into: two lines
-- of the same width are still two different lines. Tabular digits make that case exactly.
test.skipIf(not canRender)("a line that changed is noticed even at the same width", function()
	local value = "12"
	local screen = wonderland.headless.new(function()
		return div():style({ bg = { r = 0.0, g = 0.0, b = 0.0, a = 1.0 } }):children(
			text(value):style({ fg = WHITE })
		)
	end, { width = 200, height = 60, fontPath = assert(fontPath) })

	local ui = screen.plugins.ui
	local ctx = assert(screen.plugins.layout.contexts[screen.window])

	screen:draw()
	local before = assert(ctx.screen):node(1).width

	value = "21"
	ui:refreshView(screen.window)

	test.equal(assert(ctx.screen):node(1).width, before, "the two lines are the same width")
	test.truthy(assert(ctx.screen).changed, "and still a change")

	screen:close()
end)

test.skipIf(not canRender)("hands a click to the screen and gives back its message", function()
	local message = nil
	local screen = wonderland.headless.new(function()
		return div():style({
			direction = "row",
			justify = "center",
			align = "center",
			width = { rel = 1.0 },
			height = { rel = 1.0 },
			bg = { r = 0, g = 0, b = 0, a = 1 },
		}):children({
			div():style({
				width = { abs = 20 },
				height = { abs = 20 },
				bg = { r = 1, g = 1, b = 1, a = 1 },
			}):onClick({ type = "clicked" }),
		})
	end, {
		width = 40,
		height = 40,
		fontPath = assert(fontPath),
		onMessage = function(received)
			message = received
		end,
	})

	screen:draw()
	screen:click(20, 20)
	screen:close()

	test.truthy(message, "the click produced a message")
	test.equal(message and message.type, "clicked")
end)

test.skipIf(not canRender)("a click goes to the box on top", function()
	local message = nil
	local screen = wonderland.headless.new(function()
		return div():style(sty():fill():column()):children({
			div():style(sty():size(200, 200):bg("#111111")):onClick({ type = "under" }),
			div():style(sty():size(200, 200):z(5):offset(0, 0)):onClick({ type = "over" }),
		})
	end, {
		width = 300,
		height = 300,
		fontPath = assert(fontPath),
		onMessage = function(received)
			message = received
		end,
	})

	screen:draw()
	screen:click(100, 100)
	screen:close()

	test.truthy(message, "the click produced a message")
	test.equal(message and message.type, "over", "the later, higher box is what the click reached")
end)

-- A layer that takes the pointer is what an open overlay is: the page under it is covered, even
-- where the layer itself does nothing with the press, so nothing under the dim reacts.
test.skipIf(not canRender)("a click does not reach the box under a box that takes the pointer", function()
	---@type string[]
	local seen = {}
	local screen = wonderland.headless.new(function()
		return div():style(sty():fill():column()):children({
			div():style(sty():fill()):onClick({ type = "under" }),
			div():style(sty():fill():offset(0, 0):z(10)):blockPointer():onClick({ type = "dismiss" }),
		})
	end, {
		width = 300,
		height = 300,
		fontPath = assert(fontPath),
		onMessage = function(received)
			seen[#seen + 1] = received.type
		end,
	})

	screen:draw()
	screen:click(100, 100)
	screen:close()

	test.equal(#seen, 1, "one box answered the press")
	test.equal(seen[1], "dismiss", "and it is the layer over the page, not the page")
end)

-- The colour a box is drawn in, at a point in it, so what the pointer does to it can be read.
---@param screen wonderland.Headless
local function centrePixel(screen)
	local pixels = assert((screen:getPixels()))

	return pixelAt(pixels, 200, 100, 60)
end

--- A screen with one button in it, which is what the pointer tests point at.
---@return wonderland.Headless
local function withButton()
	return wonderland.headless.new(function()
		return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 } }):children(
			div()
				:style({ width = { abs = 200 }, height = { abs = 120 }, bg = { r = 0.0, g = 0.0, b = 0.0, a = 1.0 } })
				:hover({ bg = { r = 1.0, g = 0.0, b = 0.0, a = 1.0 } })
				:active({ bg = { r = 0.0, g = 0.0, b = 1.0, a = 1.0 } })
		)
	end, { width = 200, height = 200, fontPath = assert(fontPath) })
end

test.skipIf(not canRender)("a hover style is used while the pointer is over the element", function()
	local screen = withButton()

	screen:draw()

	local r, g, b = centrePixel(screen)
	test.equal(r, 0, "the box is drawn with the style it was given")
	test.equal(g, 0)
	test.equal(b, 0)

	-- Nothing is hovered until the pointer moves: a window does not know where it is.
	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 100, y = 60 })

	-- A window asks for the frame itself once the pointer has changed something; a screen with
	-- no window is drawn by hand, which is what a redraw would come to.
	screen:draw()

	local overR, overG, overB = centrePixel(screen)
	test.equal(overR, 255, "and with the hover style while the pointer is on it")
	test.equal(overG, 0)
	test.equal(overB, 0)

	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 100, y = 190 })
	screen:draw()

	local offR = centrePixel(screen)
	test.equal(offR, 0, "and back to it when the pointer leaves again")

	screen:close()
end)

-- A touch screen has no pointer above it: the finger that stood in for one is gone, and the last
-- place it was is not a place anything is. What it was over must not stay hovered until another
-- move that may never come.
test.skipIf(not canRender)("a mouseLeave leaves nothing hovered where the pointer was", function()
	local screen = withButton()

	screen:draw()
	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 100, y = 60 })
	screen:draw()

	local overR = centrePixel(screen)
	test.equal(overR, 255, "the button is hovered while the pointer is over it")

	sendEvent(screen, { name = "mouseLeave", window = screen.window })
	screen:draw()

	local r, g, b = centrePixel(screen)
	test.equal(r, 0, "and the hover is gone once the pointer has left")
	test.equal(g, 0)
	test.equal(b, 0)

	test.equal(screen.plugins.layout:pointer(screen.window), nil, "and the place it was is forgotten")

	screen:close()
end)

-- A popup over a page: a layer that takes the pointer, holding three rows, over a button that
-- sends `under`. The boxes are kept so a test can ask which of them the frame draws hovered.
---@param messages HeadlessMessage[]
---@return wonderland.Headless screen
---@return fun(): wonderland.Element?, wonderland.Element[]
local function withPopup(messages)
	local page, rows
	local screen = wonderland.headless.new(function()
		page = div():style(sty():size(200, 60)):hover(sty():size(200, 60):bg("#ff0000")):onClick({ type = "under" })
		rows = {}
		for at = 1, 3 do
			rows[at] = div()
				:style(sty():size(160, 40):bg("#101010"))
				:hover(sty():size(160, 40):bg("#00ff00"))
				:onClick({ type = "row", row = at })
		end
		return div():style(sty():fill():column()):children({
			page,
			div():style(sty():fill():offset(0, 0):z(10)):blockPointer():onClick({ type = "dismiss" })
				:children({ div():style(sty():size(160, 120):offset(20, 100):column()):children(rows) }),
		})
	end, {
		width = 300,
		height = 300,
		fontPath = assert(fontPath),
		onMessage = function(message)
			messages[#messages + 1] = message
		end,
	})
	return screen, function()
		return page, rows
	end
end

-- What the pointer is over in a frame with a popup in it: the row it is on is hovered, the page
-- under the layer is not, and a move to another row owes a frame while a move within one owes
-- none -- the rows are what the hover signature says changed.
test.skipIf(not canRender)("a popup row follows the pointer and the page under its layer does not", function()
	local messages = {}
	local screen, boxes = withPopup(messages)
	-- A frame is asked for at most once a frame's time: this is about which frame is drawn, so the
	-- test asks for them as often as it likes.
	screen.plugins.ui.frameInterval = 0

	local function frame()
		sendEvent(screen, { name = "redraw", window = screen.window })
	end
	---@param x number
	---@param y number
	local function moveTo(x, y)
		sendEvent(screen, { name = "mouseMove", window = screen.window, x = x, y = y })
	end
	---@param element wonderland.Element?
	---@return boolean
	local function hovered(element)
		return element ~= nil and element.flags & elements.HOVERED ~= 0
	end
	local function clear()
		for at = #messages, 1, -1 do messages[at] = nil end
	end

	screen:draw()
	screen.window.shouldRedraw = false

	-- The page's button is under the layer, so it is not the pointer's even though the pointer is
	-- inside it.
	moveTo(100, 30)
	test.truthy(screen.window.shouldRedraw, "the pointer arriving under the layer asks for a frame")
	frame()
	local page, rows = boxes()
	test.falsy(hovered(page), "the button under the layer is not hovered")
	test.falsy(hovered(rows[1]) or hovered(rows[2]) or hovered(rows[3]), "and no row is")

	-- One row at a time: each move onto another row asks for a frame, and that frame marks it.
	moveTo(100, 120)
	test.truthy(screen.window.shouldRedraw, "the pointer arriving on the first row asks for one")
	screen.window.shouldRedraw = false
	frame()
	_, rows = boxes()
	test.truthy(hovered(rows[1]), "the row under the pointer is hovered")
	test.falsy(hovered(rows[2]) or hovered(rows[3]), "and the others are not")

	moveTo(101, 121)
	test.falsy(screen.window.shouldRedraw, "moving within that row asks for no frame")
	frame()
	_, rows = boxes()
	test.truthy(hovered(rows[1]), "and it is still the row under the pointer")

	moveTo(100, 160)
	test.truthy(screen.window.shouldRedraw, "arriving on the second row asks for one")
	screen.window.shouldRedraw = false
	frame()
	_, rows = boxes()
	test.truthy(hovered(rows[2]), "the second row is the one hovered")
	test.falsy(hovered(rows[1]) or hovered(rows[3]), "and the others are not")

	-- Three moves with no frame between them: the one frame after them is of where the pointer
	-- ended, which is what says the signature is not of the set each move passed through.
	moveTo(100, 120)
	moveTo(100, 160)
	moveTo(100, 200)
	frame()
	_, rows = boxes()
	test.truthy(hovered(rows[3]), "the row the pointer came to is the one drawn hovered")
	test.falsy(hovered(rows[1]) or hovered(rows[2]), "and the ones it passed over are not")

	-- A press on a row is the row's, and a press under the layer is the layer's alone.
	clear()
	screen:click(100, 160)
	test.equal(#messages, 1, "one box answered the press")
	test.equal(messages[1] and messages[1].type, "row", "and it is the row under the pointer")
	test.equal(messages[1] and messages[1].row, 2)

	clear()
	screen:click(100, 30)
	test.equal(#messages, 1, "one box answered the press under the layer")
	test.equal(messages[1] and messages[1].type, "dismiss", "and it is the layer, not the page")

	screen:close()
end)

-- A hover style may lay a box out differently, and the frame that follows the pointer is built
-- with it marked before the build: the box under the pointer is drawn at the size its style asks
-- for on the frame it arrives in, and the frame after it, with the pointer still, keeps it.
test.skipIf(not canRender)("a hover style that changes a box's size is solved for", function()
	local rows
	local screen = wonderland.headless.new(function()
		rows = {}

		for at = 1, 3 do
			rows[at] = div():style(sty():wrel(1.0):h(20)):hover(sty():h(60))
		end

		return div():style(sty():fill():column()):children(rows)
	end, { width = 200, height = 200, fontPath = assert(fontPath) })

	---@param element wonderland.Element
	local function nodeOf(element)
		local context = itemIn(screen.plugins.layout.contexts, screen.window)
		local scr = assert(context.screen)

		for at = 1, scr.count do
			if scr:node(at).element == element.index then
				return scr:node(at)
			end
		end
	end

	screen:draw()
	test.equal(assert(nodeOf(rows[1])).height, 20, "the row is as tall as its own style says")

	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 100, y = 10 })
	screen:draw()

	test.equal(assert(nodeOf(rows[1])).height, 60, "and as tall as the style the pointer gives it")
	test.equal(assert(nodeOf(rows[2])).y, 60, "the row after it is placed after the size it came out")

	screen:draw()
	test.equal(assert(nodeOf(rows[1])).height, 60, "the frame after it keeps the size")
	test.equal(assert(nodeOf(rows[2])).y, 60)

	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 100, y = 70 })
	screen:draw()

	test.equal(assert(nodeOf(rows[1])).height, 20, "a row the pointer left goes back to its own size")
	test.equal(assert(nodeOf(rows[2])).height, 60, "and the one it came to is the taller one")
	test.equal(assert(nodeOf(rows[3])).y, 80, "placed after the two before it")

	screen:close()
end)

-- A frame the pointer has not moved in, and that comes out to what the frame before it did, has
-- nothing to ask the tree: what it is over is what the frame it was built from marked, and one
-- solve is the whole of what a screen with a pointer on it costs. See `Layout:refreshView`.
test.skipIf(not canRender)("a frame the pointer has not moved in solves the tree once", function()
	local screen = withButton()

	screen:draw()
	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 100, y = 60 })
	screen:draw()

	local scr = assert(itemIn(screen.plugins.layout.contexts, screen.window).screen)
	---@type { solve: fun(self: wonderland.Layout.Screen, width: number, height: number, provisional: boolean?): wonderland.Layout.Screen }
	local Screen = assert(assert(getmetatable(scr)).__index)
	local solves, realSolve = 0, Screen.solve

	Screen.solve = function(self, w, h, provisional)
		solves = solves + 1

		return realSolve(self, w, h, provisional)
	end

	local ok, err = pcall(function()
		screen:draw()
		test.equal(solves, 1, "the pointer is still and the frame came out the same: one solve")

		solves = 0
		screen:draw()
		test.equal(solves, 1, "and the frame after it")
	end)

	Screen.solve = realSolve
	assert(ok, err)
	screen:close()
end)

-- A move is told to the box painted last among those that answer one: what is drawn over another
-- is what the pointer is on, and the box under it is not the one that hears about it.
test.skipIf(not canRender)("the box painted over another is the one a move is told to", function()
	local messages = {}
	local screen = wonderland.headless.new(function()
		return div():style(sty():fill():column()):children({
			div():style(sty():fill()):onMouseMove(function() return { type = "under" } end),
			div():style(sty():size(50, 50):offset(0, 0)):onMouseMove(function() return { type = "over" } end),
		})
	end, {
		width = 200,
		height = 200,
		fontPath = assert(fontPath),
		onMessage = function(message)
			messages[#messages + 1] = message
		end,
	})

	screen:draw()
	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 10, y = 10 })

	test.equal(#messages, 1, "one box answered the move")
	test.equal(messages[1] and messages[1].type, "over", "the one drawn over the other")

	screen:close()
end)

test.skipIf(not canRender)("an active style is used while the pointer is held down on the element", function()
	local screen = withButton()

	screen:draw()
	sendEvent(screen, { name = "mousePress", window = screen.window, x = 100, y = 60, button = 1 })
	screen:draw()

	local r, g, b = centrePixel(screen)
	test.equal(r, 0, "held down, the active style is the one used")
	test.equal(g, 0)
	test.equal(b, 255)

	sendEvent(screen, { name = "mouseRelease", window = screen.window, x = 100, y = 60, button = 1 })
	screen:draw()

	local overR = centrePixel(screen)
	test.equal(overR, 255, "and letting go leaves it hovered, not pressed")
	test.equal(select(3, centrePixel(screen)), 0)

	sendEvent(screen, { name = "focusOut", window = screen.window })
	screen:draw()

	local awayR, awayG, awayB = centrePixel(screen)
	test.equal(awayR, 0, "and a window the pointer is no longer in has nothing under it")
	test.equal(awayG, 0)
	test.equal(awayB, 0)

	screen:close()
end)

-- A frame is only asked for when the screen solves to something the gpu does not have. Every
-- repaint goes through here: a pointer moving across the same element, a window resized back to
-- the size it was, a message that changed nothing on screen. Asking for a frame for those spends
-- one on nothing, and spends it waiting for the display, with the next event queued behind it.
-- A box that scrolls shows only what is inside it. Without that, a list would draw over whatever
-- is below it, and the row that is half out of the pane would be half a row too many.
test.skipIf(not canRender)("a box that scrolls draws only what is inside it", function()
	local screen = wonderland.headless.new(function()
		local pane = div():style({ direction = "column", width = { abs = 200 }, height = { abs = 100 } })
			:scroll(50)

		pane:children(
			div():style({ width = { abs = 200 }, height = { abs = 100 }, bg = { r = 1.0, g = 0.0, b = 0.0, a = 1.0 } }),
			div():style({ width = { abs = 200 }, height = { abs = 100 }, bg = { r = 0.0, g = 0.0, b = 1.0, a = 1.0 } })
		)

		return pane
	end, { width = 200, height = 200, fontPath = assert(fontPath) })

	screen:draw()

	local pixels = assert((screen:getPixels()))
	local r, _, b = pixelAt(pixels, 200, 100, 25)
	test.equal(r, 255, "the row scrolled up shows the part of it that is left")
	test.equal(b, 0)

	local overR, _, overB = pixelAt(pixels, 200, 100, 75)
	test.equal(overR, 0, "and the next one is below it")
	test.equal(overB, 255)

	local outsideR, _, outsideB = pixelAt(pixels, 200, 100, 150)
	test.equal(outsideR, 0, "and below the pane there is nothing at all")
	test.equal(outsideB, 0)
	test.equal(select(2, pixelAt(pixels, 200, 100, 150)), 0, "not even a colour of its own")

	screen:close()
end)

-- A box scrolled past either end shows the end, not a hole and not a bar walking out of it. An
-- app that keeps its own offset can go below zero -- a bounce, a wheel turned the other way -- and
-- the box it is in is the only thing that can put it back.
test.skipIf(not canRender)("a box scrolled past its start draws as if it were at the start", function()
	-- One screen drawn twice rather than one per offset: a screen is a gpu device, and a process is
	-- handed a few dozen of them, so the suite keeps to one wherever a second draw of another view
	-- is all a second screen would be.
	local offset = -500

	local screen = wonderland.headless.new(function()
		local pane = div():style({ direction = "column", width = { abs = 200 }, height = { abs = 100 },
			bar = { width = 8, least = 20, color = { r = 1.0, g = 1.0, b = 1.0, a = 1.0 } } }):scroll(offset)

		pane:children(
			div():style({ width = { abs = 200 }, height = { abs = 100 }, bg = { r = 1.0, g = 0.0, b = 0.0, a = 1.0 } }),
			div():style({ width = { abs = 200 }, height = { abs = 100 }, bg = { r = 0.0, g = 0.0, b = 1.0, a = 1.0 } })
		)

		return pane
	end, { width = 200, height = 100, fontPath = assert(fontPath) })

	---@param at number
	local function barOf(at)
		offset = at
		screen:draw()

		return pixelAt(assert((screen:getPixels())), 200, 196, 5)
	end

	local above, atStart = barOf(-500), barOf(0)

	test.equal(above, atStart, "an offset above the start is the start")

	screen:close()
end)

-- A box with round corners is drawn as the box it is and cut in the shader, which is why it
-- costs one quad: what is left is the box, with the corners taken off it and the middle of every
-- side where it was.
test.skipIf(not canRender)("draws a box with round corners", function()
	local screen = wonderland.headless.new(function()
		return div():style({ width = { abs = 40 }, height = { abs = 40 }, bg = WHITE, radius = 12 })
	end, { width = 40, height = 40, fontPath = assert(fontPath) })

	screen:draw()

	local pixels = assert((screen:getPixels()))
	screen:close()

	test.equal(select(1, pixelAt(pixels, 40, 20, 20)), 255, "the middle of the box is the box")
	test.equal(select(1, pixelAt(pixels, 40, 20, 0)), 255, "and so is the middle of a side")
	test.equal(select(1, pixelAt(pixels, 40, 0, 20)), 255)

	local r, g, b = pixelAt(pixels, 40, 0, 0)
	test.equal(r, 0, "while the corner is drawn as what is behind it")
	test.equal(g, 0)
	test.equal(b, 0)
end)

-- A slider is a box that reports where in itself it was pressed and dragged, as the value that
-- sits there: pressing in it goes straight to that value, dragging follows the pointer even past
-- the ends of the box, and letting go is the end of the drag rather than the end of the slider.
test.skipIf(not canRender)("a slider reports where it was pressed and dragged", function()
	local slid = {}

	local screen = wonderland.headless.new(function()
		return div():style({ width = { abs = 100 }, height = { abs = 40 },
			bg = { r = 0, g = 0, b = 0, a = 1 } }):children(
			div():style({ width = { abs = 100 }, height = { abs = 40 } })
				:slider({
					value = 0,
					min = 0,
					max = 100,
					onchange = function(value) return { type = "slid", value = value } end,
				})
		)
	end, {
		width = 100,
		height = 40,
		fontPath = assert(fontPath),
		onMessage = function(message)
			slid[#slid + 1] = message.value
		end,
	})

	---@param name "mousePress" | "mouseMove" | "mouseRelease"
	---@param x number
	local function send(name, x)
		sendEvent(screen, { name = name, window = screen.window, x = x, y = 20, button = 1 })
	end

	---@return number
	local function last()
		return slid[#slid]
	end

	screen:draw()
	send("mousePress", 75)
	test.equal(last(), 75, "pressing three quarters along is three quarters of the way")

	send("mouseMove", 140)
	test.equal(last(), 100, "dragging past the right end stops at it")

	send("mouseMove", 50)
	test.equal(last(), 50, "and back in the middle is the middle")

	send("mouseMove", -20)
	test.equal(last(), 0, "while past the left end stops at that")

	send("mouseRelease", 25)
	test.equal(last(), 25, "letting go leaves it where it was let go")

	send("mouseMove", 90)
	test.equal(last(), 25, "and moving after that is not dragging it")

	test.equal(#slid, 5, "which is the press, the three drags and letting go, and nothing else")

	screen:close()
end)

-- A line with nothing in it is drawn as nothing rather than looked up: an empty field, a chevron
-- that is not there, a body line that is blank -- a run of no glyphs is most rows of most screens.
test.skipIf(not canRender)("draws a line with nothing in it as nothing", function()
	local screen = wonderland.headless.new(function()
		return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 }, bg = BLACK }):children({
			text(""):style({ fg = WHITE }),
			div():style({ width = { abs = 40 }, height = { abs = 10 }, bg = BLUE }):children(""),
			text("x"):style({ fg = WHITE }),
		})
	end, { width = 60, height = 30, fontPath = assert(fontPath) })

	local ok, err = pcall(function()
		screen:draw()
	end)

	test.truthy(ok, "a screen with nothing in it is a screen that draws" .. (ok and "" or ": " .. tostring(err)))

	local pixels = assert((screen:getPixels()))
	local inked = inkRuns(pixels, 60, 30)

	test.truthy(#inked > 0, "and the line beside the empty ones is still drawn")

	screen:close()
end)

-- A box is resized by a press on one of its edges: what is reported is how big it is asked to be,
-- which is the size it was when the edge was grabbed plus how far the pointer has come since, held
-- between the two sizes the app named. It is a size rather than a difference because what the box
-- is drawn at is the app's: the frame after the message is the one that is that size, and a box
-- that reported a difference would be an app adding up what it already knows.
test.skipIf(not canRender)("a box resized by an edge reports the size it is asked to be", function()
	local sizes = {}

	---@param pane wonderland.Element
	local function sidebar(pane)
		return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 }, bg = BLACK }):children(
			pane:resize({
				edge = "right",
				min = 100,
				max = 400,
				onchange = function(size) return { type = "resized", size = size } end,
			}):children(div():style({ width = { rel = 1.0 }, height = { rel = 1.0 } }))
		)
	end

	local screen = wonderland.headless.new(function()
		return sidebar(div():style({ width = { abs = 200 }, height = { rel = 1.0 }, bg = BLUE }))
	end, {
		width = 300,
		height = 100,
		fontPath = assert(fontPath),
		onMessage = function(message)
			sizes[#sizes + 1] = message.size
		end,
	})

	---@param name "mousePress" | "mouseMove" | "mouseRelease"
	---@param x number
	local function send(name, x)
		sendEvent(screen, { name = name, window = screen.window, x = x, y = 50, button = 1 })
	end

	---@return number
	local function last()
		return sizes[#sizes]
	end

	screen:draw()

	-- The edge is grabbed inside the box, so the press is on the last few pixels of it, and a press
	-- is not a resize by itself: the box is already the size it says.
	send("mousePress", 199)
	test.equal(#sizes, 0, "a press on the edge resizes nothing until the pointer moves")

	send("mouseMove", 249)
	test.equal(last(), 250, "and then the box is as much wider as the pointer has gone")

	send("mouseMove", 500)
	test.equal(last(), 400, "dragging past the widest the app allows stops at it")

	send("mouseMove", 0)
	test.equal(last(), 100, "and past the narrowest stops at that")

	send("mouseRelease", 249)
	test.equal(last(), 250, "letting go leaves the box where it was let go")

	send("mouseMove", 280)
	test.equal(last(), 250, "and moving after that is not resizing it")

	test.equal(#sizes, 4, "which is the three drags and letting go, and nothing else")

	screen:close()
end)

test.skipIf(not canRender)("a press away from the edge is a press on the box", function()
	local messages = {}

	local screen = wonderland.headless.new(function()
		return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 }, bg = BLACK }):children(
			div():style({ width = { abs = 200 }, height = { rel = 1.0 }, bg = BLUE })
				:resize({ edge = "right", onchange = function(size) return { type = "resized", size = size } end })
				:onClick({ type = "clicked" })
		)
	end, {
		width = 300,
		height = 100,
		fontPath = assert(fontPath),
		onMessage = function(message)
			messages[#messages + 1] = message.type
		end,
	})

	---@param name "mousePress" | "mouseMove" | "mouseRelease"
	---@param x number
	local function send(name, x)
		sendEvent(screen, { name = name, window = screen.window, x = x, y = 50, button = 1 })
	end

	screen:draw()

	-- The middle of the box is not its edge, so what a press there is is what the box itself does
	-- with a press -- and a drag from there moves nothing.
	send("mousePress", 100)
	send("mouseMove", 160)
	send("mouseRelease", 160)

	test.equal(#messages, 1, "the press was a click and the drag was nothing")
	test.equal(messages[1], "clicked")

	-- And the edge is a press on the edge rather than one on the box: the click is not told, and no
	-- size is reported until the pointer has moved.
	send("mousePress", 199)
	send("mouseRelease", 199)

	test.equal(#messages, 1, "while a press on the edge is neither a click nor a resize by itself")

	screen:close()
end)

test.skipIf(not canRender)("an edge on the far side of a box grows it the other way", function()
	local sizes = {}

	local screen = wonderland.headless.new(function()
		return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 }, bg = BLACK }):children(
			div():style({ width = { abs = 200 }, height = { rel = 1.0 }, bg = BLUE }):resize({
				edge = "left",
				grab = 8,
				onchange = function(size) return { type = "resized", size = size } end,
			})
		)
	end, {
		width = 300,
		height = 100,
		fontPath = assert(fontPath),
		onMessage = function(message)
			sizes[#sizes + 1] = message.size
		end,
	})

	---@param name "mousePress" | "mouseMove" | "mouseRelease"
	---@param x number
	local function send(name, x)
		sendEvent(screen, { name = name, window = screen.window, x = x, y = 50, button = 1 })
	end

	screen:draw()

	-- The left edge is the one grabbed, and the pointer moving left is the box growing: a box that
	-- grew by a pointer moving right would be a box resized by the wrong side of itself.
	send("mousePress", 4)
	send("mouseMove", 4 - 40)

	test.equal(sizes[#sizes], 240, "dragging the left edge left makes the box wider")

	-- What the pointer is measured from is where it was when it took hold, and being inside the box
	-- is what counts as being on its edge: a press past it is a press on what is behind it.
	send("mouseRelease", 4 - 40)

	test.equal(#sizes, 1, "and one press is one message")

	screen:close()
end)

-- The nub of a slider is a child of it that the layout puts where the value is, because how wide
-- the box a slider was given came out is the one thing an app cannot work out for itself. It
-- travels across the box less the nub, so the ends of the box are the ends of the slider.
test.skipIf(not canRender)("puts a slider's nub where the value is", function()
	local value = 0

	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 100 }, height = { abs = 10 },
			bg = { r = 0, g = 0, b = 0, a = 1 } }):children(
			div():style({ direction = "row", width = { abs = 100 }, height = { abs = 10 } })
				:slider({ value = value, min = 0, max = 100, onchange = function() end })
				:children({
					div():style({ width = { abs = 20 }, height = { abs = 10 },
						bg = { r = 1, g = 1, b = 1, a = 1 } }):thumb(),
				})
		)
	end, { width = 100, height = 10, fontPath = assert(fontPath) })

	local function nubLeft()
		screen:draw()

		local pixels = assert((screen:getPixels()))

		for x = 0, 99 do
			if select(1, pixelAt(pixels, 100, x, 5)) == 255 then
				return x
			end
		end

		return 100
	end

	value = 50
	test.equal(nubLeft(), 40, "half way is the box less the nub, halved")

	value = 0
	test.equal(nubLeft(), 0, "at the low end it starts at the start of the box")

	value = 100
	test.equal(nubLeft(), 80, "and at the high end it ends at the end of it")

	value = 25
	test.equal(nubLeft(), 20, "while a quarter of the way is a quarter of the space it has")

	screen:close()
end)

-- What a pointer grabs when it drags a slider is the nub, so where it is pressed is measured to
-- the middle of the nub: a nub that is a fifth of the box has a tenth of it either side of the
-- pointer at either of its ends.
test.skipIf(not canRender)("a slider is dragged by the middle of its nub", function()
	local slid = {}

	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 100 }, height = { abs = 40 },
			bg = { r = 0, g = 0, b = 0, a = 1 } }):children(
			div():style({ direction = "row", width = { abs = 100 }, height = { abs = 40 } })
				:slider({
					value = 0,
					min = 0,
					max = 100,
					onchange = function(value) return { type = "slid", value = value } end,
				})
				:children({
					div():style({ width = { abs = 20 }, height = { abs = 40 },
						bg = { r = 1, g = 1, b = 1, a = 1 } }):thumb(),
				})
		)
	end, {
		width = 100,
		height = 40,
		fontPath = assert(fontPath),
		onMessage = function(message)
			slid[#slid + 1] = message.value
		end,
	})

	---@param name "mousePress" | "mouseMove" | "mouseRelease"
	---@param x number
	local function send(name, x)
		sendEvent(screen, { name = name, window = screen.window, x = x, y = 20, button = 1 })
	end

	---@return number
	local function last()
		return slid[#slid]
	end

	screen:draw()
	send("mousePress", 50)
	test.equal(last(), 50, "pressing half way along is half way, nub and all")

	send("mouseMove", 10)
	test.equal(last(), 0, "and the left end of it is where the nub's middle is, so the pointer is")

	send("mouseMove", 90)
	test.equal(last(), 100, "which is the same at the right end")

	send("mouseMove", 30)
	test.equal(last(), 25, "so a quarter of the way along what the nub travels is a quarter of it")

	screen:close()
end)

-- The first frame of a window is the one frame that is built whether anything is owed it or not:
-- a window that has just been made has nothing to show, and nothing asking for a frame is what a
-- loop does before anything has happened in it.
test.skipIf(not canRender)("draws the first frame a loop asks for", function()
	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 20 }, height = { abs = 20 },
			bg = { r = 1, g = 0, b = 0, a = 1 } })
	end, { width = 20, height = 20, fontPath = assert(fontPath) })

	-- The frame a window loop asks for, rather than a screen drawn by hand.
	screen.window.frameAsked = true
	screen.plugins.ui:frame(screen.window)

	local r, g = pixelAt(assert((screen:getPixels())), 20, 10, 10)

	test.equal(r, 255, "the first frame of a window is drawn")
	test.equal(g, 0)

	screen:close()
end)

-- A caret is drawn by the library, in the field that has the keyboard: where it is comes from the
-- value -- the run of it is what has the advances -- and how tall it is comes from the font, so a
-- field that says nothing about its caret still has one.
test.skipIf(not canRender)("draws a caret where the typing is", function()
	local value = ""

	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 100 }, height = { abs = 60 } }):children(
			div():style({ width = { abs = 100 }, height = { abs = 60 },
				bg = { r = 0, g = 0, b = 0, a = 1 }, fg = WHITE })
				:input({ name = "field", value = value, oninput = function(typed)
					return { type = "typed", value = typed }
				end })
		)
	end, { width = 100, height = 60, fontPath = assert(fontPath), onMessage = function(message)
		if message.type == "typed" then
			value = message.value
		end
	end })

	-- The caret is the only ink in the field, so anything of the field's own colour is it.
	---@param row number
	local function caretLeft(row)
		screen.plugins.ui:frame(screen.window)

		local pixels = assert((screen:getPixels()))

		for x = 0, 99 do
			local r, g, b = pixelAt(pixels, 100, x, row)

			if r > 200 and g > 200 and b > 200 then
				return x
			end
		end

		return -1
	end

	local blink = screen.plugins.ui.caretBlink

	screen.plugins.ui.caretBlink = 0
	test.equal(caretLeft(10), -1, "a field nothing has clicked in has no caret")

	screen:click(50, 10)
	test.equal(screen.plugins.layout:getFocusedId(screen.window), "field", "clicking it takes the keyboard")
	test.equal(caretLeft(10), 0, "and the caret is at the start of what is typed")

	sendEvent(screen, { name = "keyPress", window = screen.window, key = "a", modifiers = NO_MODIFIERS })
	test.equal(value, "a", "what is typed is the app's")

	local typed = caretLeft(10)
	test.greater(typed, 0, "so the caret is drawn after it")

	sendEvent(screen, { name = "keyPress", window = screen.window, key = "home", modifiers = NO_MODIFIERS })
	test.equal(caretLeft(10), 0, "and home takes it back to the start of the line")

	-- A field focused by the app rather than by a click -- a page that opens with one, or a dialog
	-- asking for a name -- takes the caret after what it holds: no point was given to place it at.
	value = "abc"
	screen:draw()
	screen.plugins.layout:setFocus(screen.window, "field")
	screen:draw()
	test.equal(screen.plugins.layout:getCursorPos(screen.window), 3,
		"a focus with no click puts the caret after the value")

	-- The paragraph below starts from the start of the line, as a document does.
	sendEvent(screen, { name = "keyPress", window = screen.window, key = "home", modifiers = NO_MODIFIERS })

	-- A paragraph: the caret of the second line is a line's height down, which is the line it is on
	-- rather than the box it is in.
	value = "a\nb"

	-- Drawn first, because the key is handled against the field the last frame built: what the app
	-- hands back is what is in the field from the frame after it. This is a screen drawn by hand
	-- rather than a frame the state asked for, which is what an app changing its own state is.
	screen:draw()
	sendEvent(screen, { name = "keyPress", window = screen.window, key = "down", modifiers = NO_MODIFIERS })
	test.equal(caretLeft(30), 0, "the caret of a paragraph is on the line the typing is on")
	test.equal(caretLeft(10), -1, "and not on the line above it")

	sendEvent(screen, { name = "keyPress", window = screen.window, key = "end", modifiers = NO_MODIFIERS })
	test.greater(caretLeft(30), 0, "which is a line of its own, placed in that line")

	-- A selection hides the caret: what the highlight says is where the typing would go, and a bar
	-- drawn over one end of it says it twice.
	sendEvent(screen, { name = "keyPress", window = screen.window, key = "a", modifiers = modifiersOf({ ctrl = true }) })
	screen:draw()

	local ctx = assert(screen.plugins.layout.contexts[screen.window])
	local visible = screen.plugins.layout:getCaret(screen.window)

	test.truthy(visible ~= nil, "the field still has the keyboard")
	test.equal(ctx.caret, nil, "and a selection over all of it is no caret to draw")

	screen.plugins.ui.caretBlink = blink
	screen:close()
end)

-- A field that puts the text it draws somewhere of its own -- centred, as the todo example's field
-- is -- is one whose caret follows the text rather than the box: a caret at the top of a box whose
-- text is in the middle is a caret in the wrong place.
test.skipIf(not canRender)("draws a caret beside the text a field draws, wherever it put it", function()
	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 100 }, height = { abs = 40 } }):children(
			div():style({ direction = "row", align = "center", width = { abs = 100 }, height = { abs = 40 },
				bg = { r = 0, g = 0, b = 0, a = 1 }, fg = WHITE })
				:input({ name = "field", value = "a", oninput = function(typed) return { type = "typed", value = typed } end })
				:children(text("a"):style({ fg = { r = 0.5, g = 0.5, b = 0.5, a = 1 } }))
		)
	end, { width = 100, height = 40, fontPath = assert(fontPath) })

	screen.plugins.ui.caretBlink = 0
	screen:click(50, 20)

	---@param find fun(r: number, g: number, b: number): boolean
	---@return number? first
	---@return number? last # The rows that colour is drawn on
	local function rows(find)
		screen.plugins.ui:frame(screen.window)

		local pixels = assert((screen:getPixels()))
		local first, last = nil, nil

		for y = 0, 39 do
			for x = 0, 99 do
				local r, g, b = pixelAt(pixels, 100, x, y)

				if find(r, g, b) then
					first = first or y
					last = y
					break
				end
			end
		end

		return first, last
	end

	-- The caret is the field's own colour, and the text is the colour the line was given: two
	-- different greys, so which rows are whose is plain.
	local caretFirst, caretLast = rows(function(r) return r > 200 end)
	local textFirst, textLast = rows(function(r) return r > 100 and r < 200 end)

	-- Compared by the end and the middle of each rather than by their first row: the top of a
	-- glyph is the faintest part of it, so where the ink starts is not where the pixels start.
	test.truthy(caretFirst, "the caret is drawn")
	test.truthy(textFirst, "and so is the text")
	test.truthy((caretLast or 0) >= (textLast or 0) - 2, "the caret ends where the line of text does")
	test.truthy(((caretFirst or 0) + (caretLast or 0)) / 2 >= ((textFirst or 0) + (textLast or 0)) / 2 - 4,
		"and is beside it rather than at the top of the box")

	screen:close()
end)

-- A blink is a frame half a second away, and the loop has no timer: what a screen with something
-- to do on its own asks for is the end of its wait, and the frame that comes with it.
test.skipIf(not canRender)("asks the loop for the time a blinking caret is due", function()
	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 100 }, height = { abs = 30 } }):children(
			div():style({ width = { abs = 100 }, height = { abs = 30 },
				bg = { r = 0, g = 0, b = 0, a = 1 }, fg = WHITE })
				:input({ name = "field", value = "typed", oninput = function(typed) return { type = "typed", value = typed } end })
		)
	end, { width = 100, height = 30, fontPath = assert(fontPath) })

	local ui = screen.plugins.ui
	local ctx = assert(screen.plugins.layout.contexts[screen.window])
	local asked = 0
	---@type number?
	local seconds = nil

	-- Only the deadline is looked at: what a screen asks a loop for is when to come back, and this
	-- is a loop that does nothing else.
	---@diagnostic disable-next-line: missing-fields
	local handler = {
		---@param value number
		setTimeout = function(_, value)
			---@cast value number
			asked, seconds = asked + 1, value
		end,
	}
	---@cast handler wonderland.plugin.TickHost

	ui.caretBlink = 0.5
	screen:click(50, 15)

	ui:tick(screen.window, handler)
	test.equal(asked, 1, "the loop is told when to come back")
	test.truthy(seconds ~= nil and seconds > 0 and seconds <= 0.5,
		"which is within the half second the caret blinks for")

	screen.window.shouldRedraw = false
	ctx.caretAt = 0
	ui:tick(screen.window, handler)
	test.truthy(screen.window.shouldRedraw, "and a caret that is due asks for a frame")
	test.equal(asked, 2, "with the one after it asked for as well")

	screen:close()
end)

-- A key arrives with the keys before it still not drawn, and each of them is applied to what the one
-- before it left rather than to the field the last frame drew. Applied to the field the last frame
-- drew, the letters would each be typed into the same empty line with the caret walking along it:
-- what is typed is the app's, and the app hands it back a frame later.
--
-- A key that is *held*, and a key pressed again while the clock is repeating it, are repeats, and a
-- repeat is the clock's to take: see the test below about the rate a held key repeats at.
test.skipIf(not canRender)("applies every key before the next frame to what the one before it left", function()
	local value = ""

	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 100 }, height = { abs = 30 } }):children(
			div():style({ width = { abs = 100 }, height = { abs = 30 }, bg = { r = 0, g = 0, b = 0, a = 1 },
				fg = WHITE })
				:input({ name = "field", value = value, oninput = function(typed)
					return { type = "typed", value = typed }
				end })
		)
	end, { width = 100, height = 30, fontPath = assert(fontPath), onMessage = function(message)
		if message.type == "typed" then
			value = message.value
		end
	end })

	--- A tap of a key: it goes down and comes back up, which is what a key that is pressed rather
	--- than held does.
	---@param key string
	---@return nil
	local function tap(key)
		sendEvent(screen, { name = "keyPress", window = screen.window, key = key, modifiers = NO_MODIFIERS })
		sendEvent(screen, { name = "keyRelease", window = screen.window, key = key, modifiers = NO_MODIFIERS })
	end

	-- Clicking takes the keyboard and puts the caret at the end of what is in the field.
	screen:click(50, 15)

	tap("a")
	test.equal(value, "a", "a key tapped types its letter")

	-- Two more before the frame that would show the first: what they are applied to is what the key
	-- before them left, which is not what is on screen.
	tap("b")
	test.equal(value, "ab", "and the next one types into what that one left")
	tap("c")
	test.equal(value, "abc", "and the one after it into what that one left")

	screen:close()
end)

-- What a caret costs is one quad: a blink is the last quad of the frame the gpu already has, going
-- out and coming back, and a frame the window asks for with nothing behind it is a frame of what is
-- already there. Neither of them looks at the view, the measure or the solve.
test.skipIf(not canRender)("a blink is one quad and no screen is built for it", function()
	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 100 }, height = { abs = 30 } }):children(
			div():style({ width = { abs = 100 }, height = { abs = 30 },
				bg = { r = 0, g = 0, b = 0, a = 1 }, fg = WHITE })
				:input({ name = "field", value = "typed", oninput = function(typed) return { type = "typed", value = typed } end })
		)
	end, { width = 100, height = 30, fontPath = assert(fontPath) })

	local ui = screen.plugins.ui
	local layout = screen.plugins.layout
	local ctx = assert(layout.contexts[screen.window])

	ui.frameInterval = 0
	ui.caretBlink = 0

	screen:click(50, 15)
	screen:draw()

	local refreshes = 0
	local refresh = layout.refreshView

	---@param plugin wonderland.plugin.Layout
	---@param window wonderland.RenderWindow
	layout.refreshView = function(plugin, window)
		refreshes = refreshes + 1

		return refresh(plugin, window)
	end

	-- A frame the window asked for, with nothing behind it: what is already built is what it gets.
	screen.window.frameAsked = true
	ui:frame(screen.window)
	test.equal(refreshes, 0, "an ask with nothing behind it does not solve the screen")

	local quads = ui.batch.quads

	ui.caretBlink = 0.5
	ctx.caretAt = 0
	ui:frame(screen.window)
	test.equal(ui.batch.quads, quads - 1, "a blink takes the caret's quad out of the frame")
	test.equal(refreshes, 0, "and nothing is solved or walked for it")

	ctx.caretAt = 0
	ui:frame(screen.window)
	test.equal(ui.batch.quads, quads, "and the next one puts it back")
	test.equal(refreshes, 0, "which is the same frame with one more quad in it")

	-- A frame that is owed is still a frame a caret can blink in: the clock it blinks on is its own,
	-- and what a screen with something to do asks for is the end of the loop's wait, which is a
	-- frame it asked for itself.
	ctx.caretAt = 0
	ui:requestRedraw(screen.window, true)
	ui:frame(screen.window)
	test.equal(ui.batch.quads, quads - 1, "and a blink in a frame that was owed is the same one quad")

	screen:close()
end)

-- A frame with nothing to draw into -- a minimized window, an Android surface taken away in the
-- background -- is dropped. The view it owed is still owed: the next frame that has a target
-- builds it, rather than repainting the screen built before the app's state changed.
test.skipIf(not canRender)("a dropped frame keeps the view it owed", function()
	local screen = wonderland.headless.new(function()
		return div():style({ width = { abs = 20 }, height = { abs = 20 } })
	end, { width = 20, height = 20, fontPath = assert(fontPath) })

	local ui = screen.plugins.ui
	local layout = screen.plugins.layout
	ui.frameInterval = 0
	screen:draw()

	local refreshes = 0
	local refresh = layout.refreshView

	---@param plugin wonderland.plugin.Layout
	---@param window wonderland.RenderWindow
	layout.refreshView = function(plugin, window)
		refreshes = refreshes + 1

		return refresh(plugin, window)
	end

	local retarget = ui.renderPlugin.retarget
	ui.renderPlugin.retarget = function() return false end
	ui:requestRedraw(screen.window, true)
	ui:frame(screen.window)
	test.equal(refreshes, 0, "a frame with no target builds nothing")

	ui.renderPlugin.retarget = retarget
	ui:frame(screen.window)
	test.equal(refreshes, 1, "the next frame with a target builds the view the dropped one owed")

	screen:close()
end)

-- A field that takes more than one line: return breaks the line rather than sending it,
-- control with return sends it, and the caret moves between the lines and the ends of them. What
-- is typed is the app's to keep, as it is in a field of one line: the message comes back and the
-- screen is built again with it.
test.skipIf(not canRender)("types into a field that takes more than one line", function()
	local draft = ""
	local sent = {}

	local screen = wonderland.headless.new(function()
		return div():style({ width = { abs = 100 }, height = { abs = 60 },
			bg = { r = 0, g = 0, b = 0, a = 1 } }):children(
			div():style({ width = { abs = 100 }, height = { abs = 60 } })
				:input({
					name = "notes",
					value = draft,
					multiline = true,
					oninput = function(value) return { type = "typed", value = value } end,
					onsubmit = function(value) return { type = "sent", value = value } end,
				})
		)
	end, {
		width = 100,
		height = 60,
		fontPath = assert(fontPath),
		onMessage = function(message)
			sent[#sent + 1] = message

			if message.type == "typed" then
				draft = message.value
			end
		end,
	})

	--- A key, and the frame the app would draw to take the message it produced.
	---@param key string
	---@param ctrl boolean? # Whether the key was held with control
	local function pressCtrl(key, ctrl)
		sendEvent(screen, {
			name = "keyPress",
			window = screen.window,
			key = key,
			modifiers = { shift = false, lock = false, ctrl = ctrl or false, alt = false, super = false },
		})
		screen:draw()
	end
	---@cast pressCtrl fun(key: string, ctrl: boolean?)

	screen:draw()
	screen:click(50, 30)

	pressCtrl("a")
	pressCtrl("b")
	pressCtrl("return")
	pressCtrl("c")

	test.equal(draft, "ab\nc", "return breaks the line rather than sending what is in it")

	-- Up keeps how far into its line the caret was, counted from the start of it: it was at the
	-- end of a line of one character, which is one byte in, so it lands one byte into the line
	-- above, which is after the "a".
	pressCtrl("up")
	pressCtrl("X")
	test.equal(draft, "aXb\nc", "and the caret moves between lines")

	pressCtrl("end")
	pressCtrl("Y")
	test.equal(draft, "aXbY\nc", "end goes to the end of the line the caret is on")

	pressCtrl("home")
	pressCtrl("Z")
	test.equal(draft, "ZaXbY\nc", "and home to its start")

	pressCtrl("return", true)
	test.equal(sent[#sent].type, "sent", "control with return is what sends it")
	test.equal(sent[#sent].value, "ZaXbY\nc", "with the whole paragraph")

	screen:close()
end)

-- A shadow is the box it belongs to, moved and drawn with its edge spread out: it is drawn
-- behind the box, so what shows of it is what the box does not cover, and it is soft, so what
-- shows fades with the distance from the box rather than stopping at it.
test.skipIf(not canRender)("draws a shadow behind the box", function()
	local screen = wonderland.headless.new(function()
		return div():style({ width = { abs = 60 }, height = { abs = 60 },
			bg = { r = 0.5, g = 0.5, b = 0.5, a = 1.0 } }):children(
			div():style({
				width = { abs = 20 },
				height = { abs = 20 },
				top = 10,
				left = 20,
				position = "relative",
				bg = WHITE,
				radius = 4,
				shadow = { x = 0, y = 8, blur = 6, color = { r = 0.0, g = 0.0, b = 0.0, a = 0.4 } },
			})
		)
	end, { width = 60, height = 60, fontPath = assert(fontPath) })

	screen:draw()

	local pixels = assert((screen:getPixels()))
	screen:close()

	-- The box is where it was put, and the side the shadow was not moved towards has nothing
	-- on it but the screen. The screen is a half grey, which reaches the gpu as byte 128 rather than
	-- 127: a colour is narrowed to the nearest byte of the 255 on the way, and half of 255 is nearer
	-- to 128 than to 127.
	test.equal(select(1, pixelAt(pixels, 60, 30, 20)), 255, "the box is the box")
	test.equal(select(1, pixelAt(pixels, 60, 30, 4)), 128, "and above it there is nothing but the screen")

	-- Below it the shadow is: darker than the screen, lighter than the box, and lighter the
	-- further from the box it gets, which is what spreading its edge over six pixels means.
	local near = select(1, pixelAt(pixels, 60, 30, 31))
	local far = select(1, pixelAt(pixels, 60, 30, 41))

	test.truthy(near < 100, "the shadow darkens what is under it")
	test.truthy(near > 0, "and is not the box")
	test.truthy(far > near, "while fading out with the distance")
	test.truthy(far < 128, "and is still there eleven pixels past the box")
	test.equal(select(1, pixelAt(pixels, 60, 30, 50)), 128, "and is gone further down than it was blurred")
end)

-- What is not asked to fade has an edge where the box does: the same shadow with no blur is a
-- band the width of the offset below it, and nothing at all past that.
test.skipIf(not canRender)("a shadow with no blur has a hard edge", function()
	local screen = wonderland.headless.new(function()
		return div():style({ width = { abs = 60 }, height = { abs = 60 },
			bg = { r = 0.5, g = 0.5, b = 0.5, a = 1.0 } }):children(
			div():style({
				width = { abs = 20 },
				height = { abs = 20 },
				top = 10,
				left = 20,
				position = "relative",
				bg = WHITE,
				shadow = { x = 0, y = 8, blur = 0, color = { r = 0.0, g = 0.0, b = 0.0, a = 0.4 } },
			})
		)
	end, { width = 60, height = 60, fontPath = assert(fontPath) })

	screen:draw()

	local pixels = assert((screen:getPixels()))
	screen:close()

	test.truthy(select(1, pixelAt(pixels, 60, 30, 34)) < 90, "the band under the box is the shadow")
	test.equal(select(1, pixelAt(pixels, 60, 30, 40)), 128, "and past the offset there is the screen alone")
	test.equal(select(1, pixelAt(pixels, 60, 30, 28)), 255, "and the box is still the box")
end)

-- A box cut down by the pane it is in is still a box with round corners: only what is left of it
-- is drawn, and where it was cut it is cut square, because those are not its own corners. The
-- corners it does have are still round, which is what a box scrolled to the middle of its list
-- has at both ends.
test.skipIf(not canRender)("a rounded box cut by a pane keeps only the corners it has", function()
	local screen = wonderland.headless.new(function()
		local pane = div():style({ direction = "column", width = { abs = 100 }, height = { abs = 60 } }):scroll(30)

		pane:children(
			div():style({ width = { abs = 100 }, height = { abs = 60 }, bg = WHITE, radius = 20 }),
			div():style({ width = { abs = 100 }, height = { abs = 20 } }),
			div():style({ width = { abs = 100 }, height = { abs = 60 }, bg = WHITE, radius = 20 })
		)

		return pane
	end, { width = 100, height = 60, fontPath = assert(fontPath) })

	screen:draw()

	local pixels = assert((screen:getPixels()))
	screen:close()

	-- The first box is scrolled 30 up, so its own top is above the pane and the pane cuts it: at
	-- the pane's first row the box is at its left edge, square. Its last row is 30 down, inside
	-- the pane, and there its own round corner is.
	test.equal(select(1, pixelAt(pixels, 100, 0, 0)), 255, "where it was cut it is still the box")
	test.equal(select(1, pixelAt(pixels, 100, 20, 20)), 255, "and so is the middle of it")
	test.equal(select(1, pixelAt(pixels, 100, 0, 29)), 0, "while its own corner is cut off")

	-- The second box starts 50 down, so the pane does not cut it: its own top corner is, and it is
	-- drawn where it landed.
	test.equal(select(1, pixelAt(pixels, 100, 0, 50)), 0, "the box below is round at the top too")
	test.equal(select(1, pixelAt(pixels, 100, 50, 58)), 255, "and it is drawn where it lands")
end)

-- A picture cut by the pane it is in is drawn where it is rather than squeezed into the part of it
-- that shows: what a cut shows is the part of the picture that is there, at the scale the box draws
-- it at. A glyph is a picture of its own, so this is what a line scrolled halfway out of a list is
-- made of, and one squeezed into the half of it that shows is a line of squashed letters.
test.skipIf(not canRender)("draws the part of a picture a cut pane shows, not a squeezed picture", function()
	local path = os.tmpname() .. ".png"
	local written = image.new(1, 2, 3)

	written:setPixel(0, 0, 255, 0, 0)
	written:setPixel(0, 1, 0, 0, 255)
	assert(written:save(path))
	written:close()

	-- A pane of ten rows over a picture of twenty, scrolled halfway down it: what shows is the
	-- picture's own second half, so the pane's first row is the line the two halves meet on -- red
	-- and blue together. A picture squeezed into the ten rows that show would start at its own top,
	-- which is red alone.
	local screen = wonderland.headless.new(function(_, assets)
		local art = assets:image(path)

		local pane = div():style({ direction = "column", width = { abs = 20 }, height = { abs = 10 } })
			:scroll(10)

		pane:children(
			div():style({ width = { abs = 20 }, height = { abs = 20 }, bgImage = art.texture,
				bgImageUV = art.uv })
		)

		return pane
	end, { width = 20, height = 10, fontPath = assert(fontPath) })

	screen:draw()

	local pixels = assert((screen:getPixels()))
	screen:close()

	local r, _, b = pixelAt(pixels, 20, 5, 0)

	test.truthy(r < 200, "the pane's first row is not the top of the picture")
	test.truthy(b > 50, "and the half of it below that line is drawn with it")

	os.remove(path)
end)

-- A rounded clip cuts what spills past its edges and nothing else: what it holds inside it is
-- drawn where and how it is, not stretched over the pane. A glyph is a picture of its own, so
-- this is what every icon in a pill or a card is made of.
test.skipIf(not canRender)("draws what is inside a rounded clip as it is without one", function()
	---@param clipped boolean
	---@return string
	local function drawn(clipped)
		local screen = wonderland.headless.new(function()
			local box = div():style({
				direction = "row",
				align = "center",
				justify = "center",
				width = { abs = 60 },
				height = { abs = 40 },
				radius = 999,
				bg = BLACK,
			})

			if clipped then
				box:clip()
			end

			box:children(text("A"):style({ fg = WHITE, fontSize = 20 }))

			return box
		end, { width = 60, height = 40, fontPath = assert(fontPath) })

		screen:draw()
		local pixels = assert((screen:getPixels()))
		screen:close()

		return pixels
	end

	local plain = drawn(false)
	local clipped = drawn(true)

	for y = 0, 39 do
		for x = 0, 59 do
			local r1, g1, b1, a1 = pixelAt(plain, 60, x, y)
			local r2, g2, b2, a2 = pixelAt(clipped, 60, x, y)

			test.equal(r2, r1, string.format("the clipped glyph's red at %d,%d", x, y))
			test.equal(g2, g1, string.format("its green at %d,%d", x, y))
			test.equal(b2, b1, string.format("its blue at %d,%d", x, y))
			test.equal(a2, a1, string.format("its alpha at %d,%d", x, y))
		end
	end
end)

-- A picture cut by a rounded clip stays where it is under the cut: what shows is the part of the
-- picture that is there, at the scale its box draws it at, and the corner the clip takes off is
-- the clip's rather than the picture's.
test.skipIf(not canRender)("draws a picture cut by a rounded clip at its own place", function()
	local path = os.tmpname() .. ".png"
	local written = image.new(20, 20, 3)

	for y = 0, 19 do
		for x = 0, 19 do
			if x < 10 then
				if y < 10 then
					written:setPixel(x, y, 255, 0, 0)
				else
					written:setPixel(x, y, 0, 0, 255)
				end
			elseif y < 10 then
				written:setPixel(x, y, 0, 255, 0)
			else
				written:setPixel(x, y, 255, 255, 0)
			end
		end
	end

	assert(written:save(path))
	written:close()

	---@param clipped boolean
	---@return string
	local function drawn(clipped)
		local screen = wonderland.headless.new(function(_, assets)
			local art = assets:image(path)
			local box = div():style({
				direction = "column",
				width = { abs = 40 },
				height = { abs = 40 },
				radius = 20,
				bg = BLACK,
			})

			if clipped then
				box:clip()
			end

			box:children(div():style({ width = { abs = 20 }, height = { abs = 20 },
				bgImage = art.texture, bgImageUV = art.uv }))

			return box
		end, { width = 40, height = 40, fontPath = assert(fontPath) })

		screen:draw()
		local pixels = assert((screen:getPixels()))
		screen:close()

		return pixels
	end

	local plain = drawn(false)
	local clipped = drawn(true)

	local samples = {
		{ x = 8, y = 8, name = "red" },
		{ x = 12, y = 8, name = "green" },
		{ x = 8, y = 12, name = "blue" },
		{ x = 12, y = 12, name = "yellow" }
	}

	for _, sample in ipairs(samples) do
		local r1, g1, b1 = pixelAt(plain, 40, sample.x, sample.y)
		local r2, g2, b2 = pixelAt(clipped, 40, sample.x, sample.y)

		test.equal(r2, r1, "the cut picture keeps its red where it was: " .. sample.name)
		test.equal(g2, g1, "and its green: " .. sample.name)
		test.equal(b2, b1, "and its blue: " .. sample.name)
	end

	local cornerR, cornerG, cornerB = pixelAt(clipped, 40, 1, 1)
	test.equal(cornerR, 0, "the corner past the clip's round edge is the background")
	test.equal(cornerG, 0)
	test.equal(cornerB, 0)

	os.remove(path)
end)

-- A frame is built once for the frame rather than once for every event behind it, so what an
-- event asks for is a frame and not a screen: the frame itself is what comes out the same as the
-- one already drawn. A pointer moving within what it is already over asks for nothing at all,
-- because what it picks is a style per element and the set of elements it is over is unchanged.
-- A frame the *window* asks for -- what an expose is -- is drawn whatever it comes out to,
-- because what it is for is a window that lost what it was showing.
test.skipIf(not canRender)("a frame that comes out the same is not drawn", function()
	local screen = withButton()

	-- A frame is asked for at most once a frame's time, which is what a display shows: this is
	-- about which frame is drawn, so the test asks for them as often as it likes.
	screen.plugins.ui.frameInterval = 0

	screen:draw()
	screen.window.shouldRedraw = false

	screen.plugins.ui:refreshView(screen.window)
	test.falsy(screen.window.shouldRedraw, "a screen that came out the same asks for no frame")

	local drawn = 0
	local draw = screen.plugins.render.draw

	---@param plugin wonderland.plugin.Render
	---@param ctx wonderland.plugin.Render.Context
	screen.plugins.render.draw = function(plugin, ctx)
		drawn = drawn + 1
		return draw(plugin, ctx)
	end

	--- What the loop does for a frame it was asked for.
	local function frame()
		sendEvent(screen, { name = "redraw", window = screen.window })
	end

	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 100, y = 60 })
	test.truthy(screen.window.shouldRedraw, "the pointer arriving on the button asks for one")
	frame()
	test.equal(drawn, 1, "and it is drawn, because the button under the pointer changed")

	screen.window.shouldRedraw = false
	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 110, y = 62 })
	test.falsy(screen.window.shouldRedraw,
		"moving about within the same element asks for no frame at all")

	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 100, y = 190 })
	test.truthy(screen.window.shouldRedraw, "while leaving it asks for one")
	frame()
	test.equal(drawn, 2)

	screen.window.shouldRedraw = false
	frame()
	test.equal(drawn, 3, "and a frame the window asks for is drawn whatever it solves to")

	-- A frame that came too soon to be shown waits for the display, and what the window manager
	-- asks for is the display: the frame that was held back is the one that goes out.
	screen.plugins.ui.frameInterval = 1 / 60
	screen.window.shouldRedraw = false
	-- As if no frame had gone out yet: the frames above were drawn as fast as they were asked for.
	itemIn(screen.plugins.layout.contexts, screen.window).framedAt = nil
	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 100, y = 60 })
	test.truthy(screen.window.shouldRedraw, "a frame asks for the one after it")

	screen.window.shouldRedraw = false
	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 100, y = 190 })
	test.falsy(screen.window.shouldRedraw, "while one that comes too soon waits for the display")

	screen.window.frameAsked = true
	sendEvent(screen, { name = "mouseMove", window = screen.window, x = 100, y = 60 })
	test.truthy(screen.window.shouldRedraw, "and is drawn when the window manager asks for it")
	screen.window.frameAsked = nil

	-- A resize is the window's own, so it is not held back: a window left at the size before the
	-- last one is a window that looks frozen.
	screen.window.shouldRedraw = false
	sendEvent(screen, { name = "resize", window = screen.window })
	test.truthy(screen.window.shouldRedraw, "and a window that changed size is drawn at once")
	screen.window.shouldRedraw = false
	screen.plugins.ui.frameInterval = 0

	screen:close()
end)

-- A window that is not on screen -- hidden, or minimized -- has a surface the compositor has taken
-- away, and drawing into it blocks: the loop a player is fed from stops until the window comes back.
-- So the frame such a window asks for is put off rather than presented, and what it is drawn from
-- when it comes back is the screen as it is now, not as it was when it went away.
test.skipIf(not canRender)("does not draw a window that is not on screen, and draws it when it comes back", function()
	local background = { r = 0.0, g = 0.0, b = 0.0, a = 1.0 }

	local screen = wonderland.headless.new(function()
		return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 }, bg = background })
	end, { width = 10, height = 10, fontPath = assert(fontPath) })

	screen:draw()

	local drawn = 0
	local draw = screen.plugins.render.draw

	---@param plugin wonderland.plugin.Render
	---@param ctx wonderland.plugin.Render.Context
	screen.plugins.render.draw = function(plugin, ctx)
		drawn = drawn + 1
		return draw(plugin, ctx)
	end

	--- What the loop does with the frame an event asked for.
	local function frame()
		sendEvent(screen, { name = "redraw", window = screen.window })
	end

	local window = screen.window
	window.visible = false
	window.shouldRedraw = false

	-- What the screen was given while it was away is not in the frame it went away with, and what
	-- asks for one is the app rather than the window: a present is the strongest ask there is.
	background.r = 1.0
	screen.plugins.ui:present(window)
	frame()

	test.equal(drawn, 0, "nothing is drawn for a window that is not on screen")
	test.truthy(window.shouldRedraw, "and the frame it was asked for is still owed")

	-- Shown again: a frame of the screen as it is now, not the one it was left with.
	window.visible = true
	sendEvent(screen, { name = "map", window = window })
	frame()

	test.equal(drawn, 1, "and it is drawn as soon as it is on screen again")

	local pixels = assert((screen:getPixels()))
	local r = pixelAt(pixels, 10, 5, 5)
	test.equal(r, 255, "with what the screen was given while it was away")

	-- A minimized window is the same thing by another name, and so is the ask its coming back makes.
	window.visible = false
	window.shouldRedraw = false
	background.r = 0.0
	screen.plugins.ui:present(window)
	frame()

	test.equal(drawn, 1, "a minimized window is not drawn either")

	window.visible = true
	sendEvent(screen, { name = "restore", window = window })
	frame()

	test.equal(drawn, 2, "and is drawn when it is restored")

	screen:close()
end)

-- What an app is doing on its own -- reading a device, playing a track -- does not stop because its
-- window is not on screen: the loop is still woken for it, and the deadline it asks for is still
-- given to the loop. See `app.run`, which asks every window what it wants waking for.
test.skipIf(not canRender)("keeps ticking a window that is not on screen, and still says when to come back", function()
	local screen = wonderland.headless.new(function()
		return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 } })
	end, { width = 10, height = 10, fontPath = assert(fontPath) })

	local ui = screen.plugins.ui
	local ticks = 0

	ui:onTick(function()
		ticks = ticks + 1

		return 1
	end, screen.window)

	---@type number?
	local seconds = nil

	---@diagnostic disable-next-line: missing-fields
	local handler = {
		---@param value number
		setTimeout = function(_, value)
			---@cast value number
			seconds = value
		end,
	}
	---@cast handler wonderland.plugin.TickHost

	screen.window.visible = false
	ui:tick(screen.window, handler)

	test.equal(ticks, 1, "a window that is not on screen still has its work done")
	test.truthy(seconds ~= nil and seconds > 0 and seconds <= 1,
		"and the loop is still told when its next turn is due")

	screen:close()
end)

test.skipIf(not canRender)("hands back nothing when a click misses", function()
	local message = nil
	local screen = wonderland.headless.new(function()
		return div():style({
			direction = "row",
			width = { rel = 1.0 },
			height = { rel = 1.0 },
			bg = { r = 0, g = 0, b = 0, a = 1 },
		}):children({
			div():style({
				width = { abs = 10 },
				height = { abs = 10 },
				bg = { r = 1, g = 1, b = 1, a = 1 },
			}):onClick({ type = "clicked" }),
		})
	end, {
		width = 40,
		height = 40,
		fontPath = assert(fontPath),
		onMessage = function(received)
			message = received
		end,
	})

	screen:draw()
	screen:click(35, 35)
	screen:close()

	test.falsy(message, "the click was nowhere near the button")
end)

-- A paragraph grows downwards as it is typed into, which is a box the app would have to size for
-- everything it might hold: `maxLines` is how many lines it holds before a break stops doing
-- anything, and `grow` is the box being as tall as what is in it rather than as tall as a guess.
test.skipIf(not canRender)("holds a paragraph to the lines it was given", function()
	local draft = "one"

	local screen = wonderland.headless.new(function()
		return div():style({ direction = "column", width = { abs = 120 }, height = { abs = 120 },
			bg = { r = 0, g = 0, b = 0, a = 1 } }):children(
			div():style({ direction = "row", width = { abs = 120 }, height = { abs = 6 }, fg = WHITE })
				:input({
					name = "notes",
					value = draft,
					multiline = true,
					maxLines = 2,
					grow = true,
					oninput = function(value) return { type = "typed", value = value } end,
				})
				:children(text(draft):style({ fg = { r = 0.5, g = 0.5, b = 0.5, a = 1 } }))
		)
	end, {
		width = 120,
		height = 120,
		fontPath = assert(fontPath),
		onMessage = function(message)
			if message.type == "typed" then
				draft = message.value
			end
		end,
	})

	local layout = screen.plugins.layout
	local ctx = assert(layout.contexts[screen.window])

	--- The field as the last solve left it, which is what a box that grows is measured by.
	local function field()
		return assert(assert(ctx.screen):child(assert(ctx.root), 1)) --[[@as wonderland.Node]]
	end

	--- A key, and the frame the app would draw to take the message it produced.
	---@param key string
	local function pressPlain(key)
		sendEvent(screen, { name = "keyPress", window = screen.window, key = key, modifiers = NO_MODIFIERS })
		screen:draw()
	end
	---@cast pressPlain fun(key: string)

	screen:draw()
	screen:click(60, 3)

	local oneLine = field().height

	test.greater(oneLine, 6, "the box is as tall as what is typed into it rather than as its style says")

	pressPlain("return")
	pressPlain("t")
	pressPlain("w")
	pressPlain("o")

	test.equal(draft, "one\ntwo", "a break makes a second line")
	test.equal(field().height, oneLine * 2, "and the box is as tall as the two of them")

	-- Two lines is what it holds, so a break at the end of the last of them is a key that does
	-- nothing rather than a line that is drawn past the box it was given.
	pressPlain("return")
	test.equal(draft, "one\ntwo", "while a break past the last line it holds is not taken")
	test.equal(field().height, oneLine * 2, "and the box does not grow for one either")

	screen:close()
end)

-- A key held down is one key arriving over and over, and how fast it arrives is not the screen's to
-- choose: a keyboard's own repeat is half a second away and then slow enough to watch, which is a
-- backspace that reads as a character at a time rather than as deleting. So the library repeats the
-- keys a hold keeps doing itself -- a rate of its own, and the same rate for a letter as for a
-- backspace -- and the app hears every one of them the way it hears a key.
--
-- The keyboard repeats a held key as well, and what its repeats are is not something that arrives
-- with them: a press of a key it is repeating is a press of it like any other. So the library is
-- told which they are -- see the keyboard in winit -- and takes the rest itself. A key that the
-- keyboard says is a repeat of a key the clock is repeating is left to the clock; a key that is
-- pressed again by hand is a key of its own, and what it does, it does at once.
test.skipIf(not canRender)("repeats a held key at a rate of its own", function()
	local value = "abc"

	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 100 }, height = { abs = 30 } }):children(
			div():style({ width = { abs = 100 }, height = { abs = 30 },
				bg = { r = 0, g = 0, b = 0, a = 1 }, fg = WHITE })
				:input({ name = "field", value = value, oninput = function(typed)
					return { type = "typed", value = typed }
				end })
		)
	end, { width = 100, height = 30, fontPath = assert(fontPath), onMessage = function(message)
		if message.type == "typed" then
			value = message.value
		end
	end })

	local ui = screen.plugins.ui
	local layout = screen.plugins.layout
	local ctx = assert(layout.contexts[screen.window])
	local asked = 0
	---@type number?
	local seconds = nil

	---@diagnostic disable-next-line: missing-fields
	local handler = {
		---@param value2 number
		setTimeout = function(_, value2)
			---@cast value2 number
			asked, seconds = asked + 1, value2
		end,
	}
	---@cast handler wonderland.plugin.TickHost

	--- A key, as the keyboard sends one.
	---@param name "keyPress" | "keyRelease"
	---@param pressed string # The key itself
	---@param repeated boolean? # Whether the keyboard said this press was one of its own repeats
	---@param modifiers table<string, boolean>? # And what was held with it, as much of it as the test cares about
	---@return HeadlessMessage?
	local function keyRepeat(name, pressed, repeated, modifiers)
		local message = sendEvent(screen, {
			name = name,
			window = screen.window,
			key = pressed,
			modifiers = modifiersOf(modifiers),
			repeated = repeated,
		})

		if message and screen.onMessage then
			screen.onMessage(message)
		end

		return message
	end

	--- A tick of the loop, with what is due made due: the clock is the loop's, and what the screen
	--- does with it is what is being checked -- so the wait is forced rather than sat through.
	---@param due boolean?
	local function tick(due)
		if due then
			ctx.repeatAt = 0
		end

		local message = ui:tick(screen.window, handler)

		if message and screen.onMessage then
			screen.onMessage(message)
		end

		return message
	end
	---@cast tick fun(due: boolean?): HeadlessMessage?

	-- The caret is a clock of its own, and this is a test about the other one. Frames are not held
	-- back either: what is being asked about is what asks for one, not how often one may go out --
	-- and a test fires its events closer together than any display has frames.
	ui.caretBlink = 0
	ui.frameInterval = 0

	screen:click(50, 15)

	keyRepeat("keyPress", "backspace")
	test.equal(value, "ab", "the key itself takes the character before the caret")
	test.equal(ctx.repeatKey, "backspace", "and a key that does something again and again is held down")

	-- Nothing yet: what comes first is the wait before a key repeats at all, and the loop is told
	-- when that is over.
	tick()
	test.equal(value, "ab", "and takes nothing more until the wait is over")
	test.truthy(seconds ~= nil and seconds > 0 and seconds <= layout.keyRepeatDelay,
		"which is the wait the loop is asked to come back after")

	test.equal(assert(tick(true)).type, "typed", "the wait over, the key is the app's again")
	test.equal(value, "a", "and it took the character before the caret")
	test.truthy(screen.window.shouldRedraw, "with a frame asked for, which is what shows it")

	-- The keyboard repeating the key itself is that key arriving again, and the clock is what is
	-- repeating it: its press is taken by nothing, and the one the clock has next is where it was --
	-- which is what says a hold is one rate rather than the keyboard's and the clock's added up.
	local due = ctx.repeatAt

	screen.window.shouldRedraw = false
	keyRepeat("keyPress", "backspace", true)
	test.equal(value, "a", "a press the keyboard says is its own repeat is not taken as a key")
	test.falsy(screen.window.shouldRedraw, "so it asks for no frame of its own")
	test.equal(ctx.repeatAt, due, "and the repeat the clock has next is not moved by it")

	-- A release the keyboard says is one of its own repeats is not a key coming up: the key is still
	-- held, and the hold goes on through it.
	keyRepeat("keyRelease", "backspace", true)
	test.equal(ctx.repeatKey, "backspace", "a release the keyboard says is its own repeat does not let go")

	ctx.repeatAt = 0
	test.equal(assert(tick(true)).type, "typed", "and the clock goes on repeating the key it holds")
	test.equal(value, "", "which took the character it was due to take")

	-- What the hand does is a release of its own, and a key that is let go of is not held any more:
	-- what was repeating stops with it, and it does not repeat once more on the way out.
	screen:draw()
	ctx.owed = false
	screen.window.shouldRedraw = false
	ctx.repeatAt = 0

	keyRepeat("keyRelease", "backspace")
	test.falsy(ctx.repeatKey, "a key that is let go of is not held down any more")
	test.falsy(tick(true), "and nothing repeats after it")
	test.falsy(screen.window.shouldRedraw, "so no frame is asked for either")

	-- A key pressed again is a key of its own, whatever the clock was doing: it does what it does at
	-- once rather than waiting out the wait a hold begins with, and the wait starts again from it.
	-- Typed into an empty field, so that what the press does is plain.
	keyRepeat("keyPress", "i")
	test.equal(value, "i", "a letter typed is a letter in the field")

	screen.window.shouldRedraw = false
	test.equal(assert(keyRepeat("keyPress", "backspace")).type, "typed",
		"and a backspace pressed again is a key of its own")
	test.equal(value, "", "which took the character it was pressed to take")
	test.truthy(screen.window.shouldRedraw, "and asked for the frame that shows it")
	test.falsy(ctx.repeatAt, "with the wait before it repeats starting again")

	-- Holding a key that types types it, by the same clock and at the same rate: a letter held down
	-- is letters at a fixed rate rather than a burst whenever the keyboard feels like one.
	keyRepeat("keyPress", "x")
	test.equal(ctx.repeatKey, "x", "a letter is held down like anything else")
	test.equal(value, "x", "which is the letter the press typed")

	ctx.repeatAt = 0
	test.equal(assert(tick(true)).type, "typed", "and the clock is what types it again")
	test.equal(value, "xx", "one letter a repeat, at the rate it was given")

	ctx.repeatAt = 0
	keyRepeat("keyPress", "x", true)
	test.equal(value, "xx", "while the keyboard's own repeat of it types nothing")

	-- A key that happens once is not one of those: return sends what is in the field rather than
	-- filling it in, and a chord with control is a command.
	keyRepeat("keyRelease", "x")
	keyRepeat("keyPress", "f5")
	keyRepeat("keyPress", "return")
	keyRepeat("keyPress", "a", nil, { ctrl = true })
	test.falsy(ctx.repeatKey, "and none of those is repeated by the library")

	-- Which selected the whole of what the field held, so a key that walks the caret is what puts it
	-- back to being one: the tests of a selection are further down.
	keyRepeat("keyPress", "right")

	-- With the library's repeat turned off, the keyboard's own is what a held key does: it is the
	-- presses that do the work, and there is nothing to say any of them is a repeat.
	layout.keyRepeatInterval = 0

	keyRepeat("keyPress", "backspace")
	test.equal(value, "x", "which takes a character")
	keyRepeat("keyPress", "backspace", true)
	test.equal(value, "", "and the keyboard's own repeat of it takes the next")

	screen:close()
end)

-- A key is not what it types: shift and 1 is the key 1 held, and "!" is what the keyboard made of
-- it. A field that typed the key itself would type "1" for shift and 1 -- and a key its release
-- cannot be matched to is a hold nothing lets go of, because the release of a key is named after
-- the key and not after what it typed.
test.skipIf(not canRender)("types what a key types, and repeats that while it is held", function()
	local value = ""

	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 100 }, height = { abs = 30 } }):children(
			div():style({ width = { abs = 100 }, height = { abs = 30 },
				bg = { r = 0, g = 0, b = 0, a = 1 }, fg = WHITE })
				:input({ name = "field", value = value, oninput = function(typed)
					return { type = "typed", value = typed }
				end })
		)
	end, { width = 100, height = 30, fontPath = assert(fontPath), onMessage = function(message)
		if message.type == "typed" then
			value = message.value
		end
	end })

	local ui = screen.plugins.ui
	local layout = screen.plugins.layout
	local ctx = assert(layout.contexts[screen.window])

	---@diagnostic disable-next-line: missing-fields
	local handler = { setTimeout = function() end }
	---@cast handler wonderland.plugin.TickHost

	--- A key, as the keyboard sends one: what it is, what it types, and what was held with it.
	---@param name "keyPress" | "keyRelease"
	---@param pressed string
	---@param typed string?
	---@param modifiers table<string, boolean>?
	---@param repeated boolean?
	---@return HeadlessMessage?
	local function keyTyped(name, pressed, typed, modifiers, repeated)
		local message = sendEvent(screen, {
			name = name,
			window = screen.window,
			key = pressed,
			text = typed,
			modifiers = modifiersOf(modifiers),
			repeated = repeated,
		})

		if message and screen.onMessage then
			screen.onMessage(message)
		end

		return message
	end

	local function beat()
		ctx.repeatAt = 0

		local message = ui:tick(screen.window, handler)

		if message and screen.onMessage then
			screen.onMessage(message)
		end

		return message
	end
	---@cast beat fun(): HeadlessMessage?

	ui.caretBlink = 0
	screen:click(50, 15)

	-- Shift and 1: the key is 1, and what it types is "!".
	keyTyped("keyPress", "1", "!", { shift = true })
	test.equal(value, "!", "a key types what the keyboard made of it rather than the key itself")
	test.equal(ctx.repeatKey, "1", "and what is held down is the key, which is what it is named")
	test.equal(ctx.repeatTyped, "!", "with what it types kept as what it repeats")

	-- The keyboard repeating the key is that key over and over, which is nothing: the clock is what
	-- is repeating it, and what it repeats is what the press typed.
	keyTyped("keyPress", "1", "!", { shift = true }, true)
	test.equal(value, "!", "a press the keyboard says is its own repeat types nothing")

	test.equal(assert(beat()).type, "typed", "and the clock repeats the key it holds")
	test.equal(value, "!!", "as what that key typed rather than as the key")

	-- The release is named after the key, and a shift that changed what it types does not change
	-- that: a hold that could not be matched to its own release would never be let go of.
	keyTyped("keyRelease", "1")

	test.falsy(ctx.repeatKey, "a release of the key let go of lets the hold go")
	test.falsy(beat(), "and the clock takes nothing after it")

	-- And a 1 of its own, with no shift, types 1.
	keyTyped("keyPress", "1", "1")
	test.equal(value, "!!1", "a key pressed again types what the keyboard makes of it now")

	screen:close()
end)

-- A click in a field is at a character rather than at the end of what it holds: which line and which
-- character of it a point is at comes from the text the field draws -- the run of it, and where the
-- walk put it -- so a click in the middle of a word puts the caret in the middle of it.
--
-- What moves the caret is the pointer and the keyboard, and what a selection is, is the caret and the
-- other end of it -- so the keys that select and what a selection is replaced by are here as well,
-- rather than on a screen of their own: a screen is a gpu device and a machine hands a process a few
-- dozen of them.
test.skipIf(not canRender)("puts the caret where in a field it was clicked, and selects with the keys", function()
	local value = "abcd\nef"

	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 200 }, height = { abs = 60 } }):children(
			div():style({ direction = "column", width = { abs = 200 }, height = { abs = 60 },
				padding = { left = 20 }, bg = { r = 0, g = 0, b = 0, a = 1 }, fg = WHITE })
				:input({ name = "field", value = value, multiline = true, oninput = function(typed)
					return { type = "typed", value = typed }
				end })
				:children(text(value):style({ fg = { r = 0.5, g = 0.5, b = 0.5, a = 1 } }))
		)
	end, { width = 200, height = 60, fontPath = assert(fontPath), onMessage = function(message)
		if message.type == "typed" then
			value = message.value
		end
	end })

	local layout = screen.plugins.layout

	screen.plugins.ui.caretBlink = 0

	-- How far into a line of the text a character boundary is, which is where a caret of that column
	-- is drawn: read from the same run the screen draws, so a click and the caret it comes to are
	-- measured against one thing rather than two.
	local fontManager = assert(screen.plugins.render.sharedResources).fontManager
	local run = assert(fontManager:getDefault()):getRun(value)

	---@param line number
	---@param column number
	---@return number
	local function pen(line, column)
		local line_ = itemAt(run.lines, line)
		local total = 0

		for at = 0, math.min(column, line_.count) - 1 do
			total = total + itemAt(run.glyphs, line_.first + at).advance
		end

		return total
	end

	local PAD = 20
	local LINE = run.height / run.lineCount

	--- A click, and the byte of the value the caret came to be at.
	---@param x number
	---@param y number
	---@return number
	local function clickAt(x, y)
		-- Each of these is a click of its own, not the second half of a double click.
		assert(screen.plugins.layout.contexts[screen.window]).lastPressTime = nil
		screen:click(x, y)

		return layout:getCursorPos(screen.window)
	end

	test.equal(clickAt(2, 5), 0, "a click before the first character is at the start of the line")
	test.equal(clickAt(PAD + pen(0, 2) - 1, 5), 2, "one just before a character boundary is that boundary")
	test.equal(clickAt(PAD + pen(0, 2) + 1, 5), 2, "and one just after it is the same one")
	test.equal(clickAt(PAD + pen(0, 4) + 40, 5), 4, "a click past the end of the line is the end of it")

	-- The line is the one the point is down from the top of the text, so a paragraph is one the
	-- caret can be put on any line of -- and a point below the last line is the last line.
	test.equal(clickAt(PAD + pen(1, 1) - 1, LINE + 5), 6, "a click on the second line is on the second line")
	test.equal(clickAt(2, LINE * 2 + 3), 5, "as is a click below the last one")

	-- And the caret is drawn where that is: the click above was at a boundary of the first line.
	clickAt(PAD + pen(0, 2) - 1, 5)

	local pixels = assert((screen:getPixels()))
	local caretX = nil

	for x = 0, 199 do
		for y = 0, 59 do
			local r, g, b = pixelAt(pixels, 200, x, y)

			if r > 200 and g > 200 and b > 200 then
				caretX = caretX or x
				break
			end
		end

		if caretX then
			break
		end
	end

	test.truthy(caretX ~= nil, "and the caret is drawn at all")
	test.truthy(caretX ~= nil and math.abs(caretX - (PAD + pen(0, 2))) <= 1,
		"at the boundary that was clicked rather than at the end of the value")

	--- A key, with what the keyboard made of it.
	---@param key string
	---@param modifiers table<string, boolean>?
	---@param typed string?
	local function pressModified(key, modifiers, typed)
		sendEvent(screen, { name = "keyPress", window = screen.window, key = key, text = typed,
			modifiers = modifiersOf(modifiers) })
	end

	--- The bytes of the value the field has selected.
	---@return number? from
	---@return number? to
	local function selected()
		local _, _, _, from, to = layout:getCaret(screen.window)

		return from, to
	end

	--- Where the field's text starts, and how far into a line a byte of it is: the pointer goes to
	--- the second, measured from the first.
	---@return number
	---@return fun(byte: number): number
	local function textOrigin()
		local fontManager = assert(screen.plugins.render.sharedResources).fontManager
		local measured = assert(fontManager:getDefault()):getRun(value)
		local line = itemAt(measured.lines, 0)

		return PAD, function(byte)
			local total = 0

			for at = 0, byte - 1 do
				total = total + itemAt(measured.glyphs, line.first + at).advance
			end

			return total
		end
	end

	value = "one two three"
	screen:draw()
	pressModified("home")

	test.equal(layout:getCursorPos(screen.window), 0, "a value untied of its breaks is one line")
	test.equal(selected(), nil, "with nothing selected")

	-- Shift and an arrow key is a selection: the caret moves and the other end of it stays where it
	-- was, which is what every editor there is does with it.
	pressModified("right", { shift = true })
	pressModified("right", { shift = true })
	pressModified("right", { shift = true })

	local from, to = selected()

	test.equal(from, 0, "shift and three right arrows select the first three bytes")
	test.equal(to, 3)
	test.equal(layout:getCursorPos(screen.window), 3, "with the caret at the end of what is selected")

	-- An arrow key on its own is not part of a selection: it puts the caret and lets it go.
	pressModified("left")

	test.equal(selected(), nil, "an arrow key on its own is no selection")
	test.equal(layout:getCursorPos(screen.window), 2, "and the caret is where it walked to")

	-- What is typed lands where the caret is and takes the selection with it.
	pressModified("right", { shift = true })
	pressModified("t", {}, "t")

	test.equal(value, "ont two three", "a key typed over a selection replaces it")
	test.equal(selected(), nil, "and there is nothing selected afterwards")

	-- Control and a is the whole of what the field holds.
	pressModified("a", { ctrl = true })

	test.equal(select(1, selected()), 0, "control and a selects from the start of the value")
	test.equal(layout:getCursorPos(screen.window), #value, "to the caret at the end of it")

	pressModified("backspace")

	test.equal(value, "", "and a backspace over a selection takes the whole of it")

	-- Control and an arrow key walks by words, and with shift it selects them: a selection of three
	-- words grows and shrinks a word at a time.
	value = "one two three"
	screen:draw()
	pressModified("home")
	pressModified("right", { ctrl = true, shift = true })

	test.equal(select(2, selected()), 3, "control and shift and right selects the word the caret is in")

	pressModified("right", { ctrl = true, shift = true })

	test.equal(select(2, selected()), 7, "and the one after it, with the space between them")

	pressModified("left", { ctrl = true, shift = true })

	test.equal(select(2, selected()), 4, "and control and shift and left takes that one back off, to where it starts")

	pressModified("right", { ctrl = true })

	test.equal(selected(), nil, "control and right on its own is no selection")
	test.equal(layout:getCursorPos(screen.window), 7, "and walks the caret to the end of the word it lands in")

	-- Control and w is the word before the caret, which is what it is in every editor there is.
	pressModified("w", { ctrl = true })

	test.equal(value, "one  three", "control and w takes the word before the caret away")
	test.equal(layout:getCursorPos(screen.window), 4, "and leaves the caret where it was taken from")

	pressModified("a", { ctrl = true })
	pressModified("w", { ctrl = true })

	test.equal(value, "", "and a selection is what it takes away where there is one")

	-- Control and backspace takes the word before the caret, as the same key does in every editor
	-- there is: a word rather than the one character a backspace takes.
	value = "one two three"
	screen:draw()
	pressModified("end")
	pressModified("backspace", { ctrl = true })

	test.equal(value, "one two ", "control and backspace takes the word before the caret away")
	test.equal(layout:getCursorPos(screen.window), 8, "and leaves the caret where that word began")

	-- What is copied is the selection, and what is pasted replaces one.
	value = "one two three"
	screen:draw()
	pressModified("home")
	pressModified("right", { ctrl = true, shift = true })
	pressModified("c", { ctrl = true })

	test.equal(screen.clipboard:getText(), "one", "control and c copies what is selected")

	pressModified("a", { ctrl = true })
	pressModified("v", { ctrl = true })

	test.equal(value, "one", "and a paste lands over the selection rather than beside it")

	pressModified("a", { ctrl = true })
	pressModified("x", { ctrl = true })

	test.equal(screen.clipboard:getText(), "one", "control and x copies the selection as well as control and c")
	test.equal(value, "", "and takes the selection out of the field")

	-- A selection made with the pointer is the same one made with the keyboard: the press is one end
	-- of it and where the pointer is dragged to is the other, and the highlight is drawn between
	-- them, behind the text -- in the blue a selection is drawn in, over text the colour that reads
	-- on that blue.
	value = "hello world"
	screen:draw()

	local origin, ahead = textOrigin()

	--- What the room the word is drawn in comes to: how much of it is the blue of a selection, and
	--- how bright the ink of the text in it is, which is what says the text over a selection is not
	--- drawn in the colour of the field's own text.
	---@return number blue
	---@return number ink
	local function shades()
		local pixels = assert((screen:getPixels()))
		local blue, ink, count = 0, 0, 0

		for y = 0, 59 do
			for x = origin, origin + math.floor(ahead(5)) - 1 do
				local r, g, b = pixelAt(pixels, 200, x, y)

				r, g, b = r or 0, g or 0, b or 0

				if b > r + 30 and b > 100 then
					blue = blue + 1
				elseif r + g + b > 90 then
					ink, count = ink + r, count + 1
				end
			end
		end

		return blue, count > 0 and ink / count or 0
	end

	local blueBefore, inkBefore = shades()

	test.equal(blueBefore, 0, "nothing is highlighted before anything is selected")
	test.less(inkBefore, 170, "and the field draws its text in the grey it was given")

	-- Where the highlight starts is where the selection starts and not where the line does: a
	-- highlight that began a line's height into the text, or at the line's start whatever the
	-- selection is, is a blue box over characters nobody selected.
	pressModified("home")
	pressModified("right")
	pressModified("right")
	pressModified("right")
	pressModified("right", { shift = true })
	pressModified("right", { shift = true })
	pressModified("right", { shift = true })
	pressModified("right", { shift = true })
	screen:draw()

	local pixels = assert((screen:getPixels()))
	local starts = nil

	for x = 0, 199 do
		for y = 0, 59 do
			local r, g, b = pixelAt(pixels, 200, x, y)

			if (b or 0) > (r or 0) + 30 and (b or 0) > 100 then
				starts = starts or x
				break
			end
		end
	end

	--- The pen a byte of a line is drawn at, as the glyphs of that line say: what a highlight and a
	--- caret are both placed from. Measured now rather than from the run the test opened with, since
	--- the value is not the one it was.
	---@param byte number
	---@return number
	local function penOf(byte)
		local measured = assert(fontManager:getDefault()):getRun(value)
		local line = itemAt(measured.lines, 0)

		for at = 0, line.count - 1 do
			local glyph = itemAt(measured.glyphs, line.first + at)

			if glyph.cluster >= byte then
				return glyph.pen
			end
		end

		return line.width
	end

	test.equal(select(1, selected()), 3, "a selection from the fourth byte of the line")
	test.truthy(starts ~= nil and math.abs(starts - (PAD + penOf(3))) <= 2,
		string.format("is highlighted from the byte it starts at and not from the line's start: %s against %d",
			tostring(starts), PAD + penOf(3)))

	pressModified("right")
	screen:draw()

	screen:drag(origin + 1, 10, origin + ahead(5), 10)

	test.equal(select(1, selected()), 0, "a drag from the start of the text selects from the start of it")
	test.equal(select(2, selected()), 5, "to the byte the pointer was dragged to")

	local blue, ink = shades()

	test.greater(blue, 40, "the selection is drawn in the blue one is drawn in")
	test.greater(ink, 200, "and the text over it in the colour that reads on that blue")

	-- A selection that runs off the end of a line is drawn to the ink of the line and not to the room
	-- it takes: what a line takes in advance carries on past its last letter and over the space after
	-- it, and a highlight drawn to there is a blue box with nothing in it.
	value = "hello   \nworld"
	pressModified("right")
	screen:draw()

	--- The rightmost column of a band of rows that has a colour on it.
	---@param bottom number
	---@param pick fun(r: number, g: number, b: number): boolean
	---@return number
	local function rightmost(bottom, pick)
		local pixels = assert((screen:getPixels()))
		local last = -1

		for x = 0, 199 do
			for y = 0, bottom do
				local r, g, b = pixelAt(pixels, 200, x, y)

				if pick(r or 0, g or 0, b or 0) then
					last = x
					break
				end
			end
		end

		return last
	end

	---@param r number
	---@param b number
	---@return boolean
	local function grey(r, _g, b)
		return r > 90 and r < 170 and b < r + 30
	end

	---@param r number
	---@param b number
	---@return boolean
	local function blueish(r, _g, b)
		return b > r + 30 and b > 100
	end

	local inked = rightmost(10, grey)

	test.greater(inked, 20, "the field draws the first line of the value in its own colour")

	pressModified("a", { ctrl = true })
	screen:draw()

	local highlighted = rightmost(10, blueish)

	test.greater(highlighted, 20, "and the whole of it is highlighted")
	test.less(highlighted - inked, 3, "to the end of what it says rather than to the room it takes")

	screen:close()
end)

-- A line of arabic is drawn in the order it reads rather than the order it is typed, so what a line
-- is is the glyphs a shaper made of it. What is checked is that it is drawn at all -- the font an app
-- named has nothing of it -- and that a caret, a key and a backspace in it count characters rather
-- than bytes.
test.skipIf(not canRender or not drawsArabic)("draws a line of arabic, and counts a caret in it by character", function()
	local value = "\u{645}\u{631}\u{62D}\u{628}\u{627}"

	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 200 }, height = { abs = 60 } }):children(
			div():style({ width = { abs = 200 }, height = { abs = 60 },
				bg = { r = 0, g = 0, b = 0, a = 1 }, fg = WHITE })
				:input({ name = "field", value = value, oninput = function(typed)
					return { type = "typed", value = typed }
				end })
				:children(text(value):style({ fg = { r = 0.5, g = 0.5, b = 0.5, a = 1 } }))
		)
	end, { width = 200, height = 60, fontPath = assert(fontPath), onMessage = function(message)
		if message.type == "typed" then
			value = message.value
		end
	end })

	local ui = screen.plugins.ui
	local layout = screen.plugins.layout

	ui.caretBlink = 0
	screen:draw()

	--- The columns of a row that have ink on them, which is where the value is drawn.
	---@param row number
	---@return number first
	---@return number last
	local function ink(row)
		local pixels = assert((screen:getPixels()))
		local first, last = nil, nil

		for x = 0, 199 do
			local r, g, b = pixelAt(pixels, 200, x, row)

			if (r or 0) + (g or 0) + (b or 0) > 30 then
				first = first or x
				last = x
			end
		end

		return first or 0, last or 0
	end

	-- The only white thing in a field whose text is grey.
	---@param row number
	local function caret(row)
		ui:frame(screen.window)

		local pixels = assert((screen:getPixels()))

		for x = 0, 199 do
			local r, g, b = pixelAt(pixels, 200, x, row)

			if r > 200 and g > 200 and b > 200 then
				return x
			end
		end

		return -1
	end

	local first, last = ink(10)
	local fontManager = assert(screen.plugins.render.sharedResources).fontManager
	local run = assert(fontManager:getDefault()):getRun(value)

	test.greater(last - first, 8, "the value is drawn rather than left blank")
	test.less(last - first, run.width + 2,
		string.format("and drawn inside the room the layout measured for it: %d in %d",
			last - first, math.floor(run.width)))
	test.equal(itemAt(run.lines, 0).rtl, 1, "a line of arabic is measured as reading right to left")

	--- A click, and the byte of the value the caret came to be at.
	---@param x number
	local function clickAt(x)
		screen:click(x, 10)

		return layout:getCursorPos(screen.window)
	end

	-- The bytes of a line that reads right to left run from its right: the start of the value is at
	-- the right end of it.
	test.equal(clickAt(last - 1), 0, "a click at the right end of it is the start of the value")
	test.greater(caret(10), last - 6, "and the caret of the first character is drawn at the right of it")

	test.equal(clickAt(first), #value, "a click at its left end is the end of the value")
	test.less(caret(10), first + 6, "and the caret of the last one is drawn at the left of it")

	--- A key, with what the keyboard made of it: a key of an arabic keyboard is named after the latin
	--- letter it sits on and types an arabic one.
	---@param key string
	---@param typed string?
	local function pressArabic(key, typed)
		sendEvent(screen, { name = "keyPress", window = screen.window, key = key, text = typed, modifiers = NO_MODIFIERS })
	end
	---@cast pressArabic fun(key: string, typed: string?)

	clickAt(last - 1)

	pressArabic("b", "\u{628}")

	test.equal(value, "\u{628}" .. "\u{645}\u{631}\u{62D}\u{628}\u{627}",
		"what is typed is the whole character, both its bytes")
	test.equal(layout:getCursorPos(screen.window), 2, "and the caret is past all of it")

	pressArabic("backspace")

	test.equal(value, "\u{645}\u{631}\u{62D}\u{628}\u{627}",
		"and a backspace takes a character away rather than a byte of one")
	test.equal(layout:getCursorPos(screen.window), 0, "with the caret where the character was")

	pressArabic("right")
	test.equal(layout:getCursorPos(screen.window), 2, "a caret walks a character at a time")
	pressArabic("right")
	test.equal(layout:getCursorPos(screen.window), 4)
	pressArabic("left")
	test.equal(layout:getCursorPos(screen.window), 2)

	screen:close()
end)

-- ────────────────────────────────────────────────────────────────
-- pictures
-- ────────────────────────────────────────────────────────────────

--- A picture of four pixels, one colour each in the order a file holds them -- red, green, blue and
--- white, across and then down. Three channels, so what is drawn is a picture the upload had to
--- widen as well as place: a texture holds rgba and nothing else.
---@param path string
local function writePicture(path)
	local picture = image.new(2, 2, 3)

	picture:setPixel(0, 0, 255, 0, 0)
	picture:setPixel(1, 0, 0, 255, 0)
	picture:setPixel(0, 1, 0, 0, 255)
	picture:setPixel(1, 1, 255, 255, 255)

	assert(picture:save(path))
end

-- What an element draws itself, and what a texture it drew itself is shown as: the two ways a
-- screen draws something that is not a box -- the shapes of a canvas, and a picture another
-- renderer or a shader of the app's own made.
--
-- Both are on one screen, because a screen is a gpu device and a machine hands a process a few
-- dozen of them.
test.skipIf(not canRender)("draws the shapes of a canvas, and a texture an app drew itself", function()
	local passes = 0

	-- What the app's own pass drew, and a texture of the app's own: both are made once the screen
	-- they are drawn on exists, and the view of the first frame is built while it is still being
	-- made, so the field the picture is taken from is empty for that one.
	local stage, own = nil, nil

	-- What the canvas draws, which is the app's state and not the screen's: a frame the screen
	-- presents is built again so that a draw of an element's own reads it.
	local drawn = true

	local screen = wonderland.headless.new(function()
		local picture = div():style(sty():size(64, 64))
		local wrapped = div():style(sty():size(64, 64))

		if stage ~= nil then
			picture = div():style(sty():size(64, 64):image(stage))
		end

		if own ~= nil then
			wrapped = div():style(sty():size(64, 64):image(own))
		end

		-- A column rather than whatever the default is: every sample below is of a place on the
		-- screen, and the shape of the screen is what puts the picture there.
		return div():style(sty():size(200, 240):bg("#000000"):column()):children({
			div():style(sty():size(100, 100)):canvas(function(canvas)
				if drawn then
					canvas:rect(4, 36, 8, 8, "#ff00ff")
				end
				canvas:rect(0, 0, 40, 10, "#ff0000")
				canvas:rect(0, 20, 40, 20, "#00ff00", 8)
				canvas:circle(70, 70, 20, "#0000ff")
				canvas:line(0, 50, 40, 90, 4, "#ffffff")
				canvas:polygon({ 60, 0, 100, 0, 80, 30 }, "#ffff00")
			end):children(
				-- A canvas of its own, away from the screen's corner and inside another element's:
				-- a shape of a canvas is drawn where the element is, and one that needs no cutting
				-- is drawn where it is asked for like any other.
				div():style(sty():size(20, 20):margin(10, 0, 0, 10)):canvas(function(inner)
					inner:line(0, 10, 20, 10, 6, "#00ffff")
				end)
			),
			picture,
			wrapped,
		})
	end, { width = 200, height = 240, fontPath = assert(fontPath) })

	local render = screen.plugins.render

	-- What an app's own pass leaves in a target, as the bytes of the picture: what it draws with is
	-- its own pipeline and its own geometry -- see `wonderland.plugin.Render:target` -- and what
	-- this writes is the same picture without either, so that what is checked is the picture
	-- reaching the frame and not the shape an app drew it from.
	local green = ffi.new("uint8_t[?]", 64 * 64 * 4)

	for at = 0, 64 * 64 - 1 do
		green[at * 4], green[at * 4 + 1], green[at * 4 + 2], green[at * 4 + 3] = 20, 200, 60, 255
	end

	stage = render:target(64, 64, { draw = function(encoder)
		passes = passes + 1

		encoder:writeTexture(assert(stage).texture, { width = 64, height = 64 }, green)
	end })

	-- A texture the app made and filled itself, which is the other thing a surface is: what a
	-- renderer built on hood leaves its own output in, drawn by a frame it is not part of.
	local made = render:getDevice():createTexture({
		extents = { dim = "2d", width = 64, height = 64, count = 1 },
		format = "rgba8unorm",
		usages = { "TEXTURE_BINDING", "COPY_DST" },
	})
	local pink = ffi.new("uint8_t[?]", 64 * 64 * 4)

	for at = 0, 64 * 64 - 1 do
		pink[at * 4], pink[at * 4 + 1], pink[at * 4 + 2], pink[at * 4 + 3] = 220, 40, 120, 255
	end

	local uploader = render:getDevice():createCommandEncoder()

	uploader:writeTexture(made, { width = 64, height = 64 }, pink)
	render:getDevice().queue:submit(uploader:finish())
	render:getDevice().queue:waitIdle()

	own = render:texture(made)

	-- What the last frame that was read back holds, which a frame drawn again is read into again.
	local pixels

	-- A frame is built before one is read back: what a screen draws is what its last frame was, and
	-- a screen that has only just been made has not drawn one.
	screen:draw()

	pixels = assert((screen:getPixels()))

	---@param x number
	---@param y number
	---@return number r
	---@return number g
	---@return number b
	local function at(x, y)
		return pixelAt(pixels, 200, x, y)
	end

	local r, g, b = at(20, 5)

	test.equal(r > 200 and g < 60 and b < 60, true, "a rectangle is the colour it was given")
	test.equal(at(2, 2), at(38, 8), "and is the same colour across it")

	local rr, rg, rb = at(20, 30)

	test.equal(rr < 60 and rg > 200 and rb < 60, true, "a rectangle with round corners is drawn")

	local dr, dg, db = at(70, 70)

	test.equal(db > 200 and dr < 60 and dg < 60, true, "a circle is drawn where its middle is")

	local lr, lg, lb = at(20, 70)

	test.equal(lr > 200 and lg > 200 and lb > 200, true, "a line is drawn along the way it goes")

	local yr, yg, yb = at(80, 10)

	test.equal(yr > 200 and yg > 200 and yb < 60, true, "and a shape of an app's own corners is filled")

	-- A canvas inside an element that is not at the screen's corner, drawing a line that nothing
	-- cuts: it is where its element is, which is not where the frame's corner is.
	local cr, cg, cb = at(20, 20)

	test.equal(cr < 60 and cg > 200 and cb > 200, true,
		string.format("a shape of a canvas is drawn where its element is: %d %d %d", cr, cg, cb))

	local br, bg, bb = at(10, 10)

	test.equal(br < 60 and bg < 60 and bb < 60, true,
		string.format("and not at the corner of the frame: %d %d %d", br, bg, bb))

	-- The picture under the shapes is the texture the app's pass filled, which is what a shader of
	-- an app's own, or another renderer built on hood, is shown by.
	local sr, sg, sb = at(20, 110)

	test.greater(passes, 0, "the pass the app records for a target of its own was recorded")
	test.equal(sg > 150 and sr < 60, true,
		string.format("and the frame shows what it drew: %d %d %d", sr, sg, sb))

	-- And under that, a texture of the app's own, wrapped rather than made here.
	local wr, wg, wb = at(20, 174)

	test.equal(wr > 150 and wg < 90 and wb > 60, true,
		string.format("a texture of the app's own is shown as it is: %d %d %d", wr, wg, wb))

	-- A frame the screen presents is built again, so what an element draws reads the app's state:
	-- the screen did not change -- the same elements, the same solve -- and the frame did.
	local mr, mg, mb = at(8, 40)

	test.equal(mr > 200 and mg < 60 and mb > 200, true,
		string.format("what a canvas drew is in the frame: %d %d %d", mr, mg, mb))

	drawn = false
	screen:draw()
	pixels = assert((screen:getPixels()))

	local nr, ng, nb = at(8, 40)

	test.equal(nr < 60 and ng < 60 and nb < 60, true,
		string.format("and a frame drawn again draws it again: %d %d %d", nr, ng, nb))

	-- Given back before the screen is: what a surface holds of the view it was shown through is the
	-- library's, and the texture behind it is the app's, which is what `release` leaves alone.
	render:release(own)
	made:destroy()

	screen:close()
end)

test.skipIf(not canRender)("a frame only the canvases are new in walks nothing", function()
	local level, views, walks = 4, 0, 0
	local screen = wonderland.headless.new(function()
		views = views + 1
		return div():style(sty():size(60, 40):bg("#000000")):canvas(function(canvas)
			canvas:rect(0, 0, level, 40, "#ff0000")
		end)
	end, { width = 60, height = 40, fontPath = assert(fontPath) })
	local ui, window = screen.plugins.ui, screen.window
	local walk = ui.walk

	---@param self wonderland.plugin.UI
	---@param shown wonderland.RenderWindow
	---@param ctx wonderland.plugin.Layout.Context
	ui.walk = function(self, shown, ctx)
		walks = walks + 1
		return walk(self, shown, ctx)
	end

	---@param x number
	---@return number? red
	local function red(x)
		return assert((screen:getPixels())):byte((20 * 60 + x) * 4 + 1)
	end

	ui:present(window)
	ui:frame(window)
	test.equal(walks, 1, "a screen that is presented is walked")
	test.equal(red(30), 0)

	local built = views
	local ctx = assert(screen.plugins.layout.contexts[window])
	level = 50
	ctx.mustDraw = true
	ui:frame(window)
	test.equal(red(30), 255, "the canvas is drawn as it is now")
	test.equal(views, built, "without a view")
	test.equal(walks, 1, "or a walk")

	screen:close()
end)

---@param path string
---@param width number
---@param height number
---@param color number[]
local function writeColor(path, width, height, color)
	local picture = image.new(width, height, 4)

	picture:fill(itemAt(color, 1), itemAt(color, 2), itemAt(color, 3), itemAt(color, 4))
	assert(picture:save(path))
end

test.skipIf(not canRender)("draws pictures of any size, each with the picture it was given", function()
	local wide = os.tmpname() .. ".png"
	local dot = os.tmpname() .. ".png"

	-- One past what the texture array this used to be would have held at its widest, and one that
	-- is nothing: what a screen of pictures costs is what the pictures are.
	writeColor(wide, 640, 360, { 200, 40, 40, 255 })
	writeColor(dot, 8, 8, { 40, 200, 40, 255 })

	local screen = wonderland.headless.new(function(_, assets)
		local big = assets:image(wide)
		local small = assets:image(dot)

		return div():style({ direction = "row", width = { rel = 1.0 }, height = { rel = 1.0 }, bg = BLACK })
			:children({
				div():style({ width = big.width, height = big.height, bgImage = big.texture, bgImageUV = big.uv }),
				div():style({ width = small.width, height = small.height, bgImage = small.texture, bgImageUV = small.uv }),
			})
	end, { width = 660, height = 360, fontPath = assert(fontPath) })

	screen:draw()
	local pixels = assert((screen:getPixels()))
	local ctx = assert(screen.plugins.render:getContext(screen.window))
	screen:close()

	local r, g = pixelAt(pixels, 660, 320, 180)
	test.equal(r, 200, "the large picture is drawn where the layout put it")
	test.equal(g, 40)

	local dr, dg = pixelAt(pixels, 660, 644, 4)
	test.equal(dg, 200, "and the small one is beside it, with a draw call of its own")
	test.equal(dr, 40)

	local er, eg, eb = pixelAt(pixels, 660, 652, 300)
	test.equal(er, 0, "and what neither of them covers is what was behind them")
	test.equal(eg, 0)
	test.equal(eb, 0)

	test.equal(ctx.runCount, 2, "which is two runs of quads, one texture bound for each")

	os.remove(wide)
	os.remove(dot)
end)

test.skipIf(not canRender)("a canvas draws pictures, parts of them and as many as there are now", function()
	local strip, dot = os.tmpname() .. ".png", os.tmpname() .. ".png"
	local picture = image.new(16, 8, 4)

	for at = 0, 16 * 8 - 1 do
		local isLeft = at % 16 < 8
		local pixels = picture.pixels

		pixels[at * 4], pixels[at * 4 + 1] = isLeft and 200 or 0, isLeft and 0 or 200
		pixels[at * 4 + 2], pixels[at * 4 + 3] = 0, 255
	end

	assert(picture:save(strip))
	writeColor(dot, 8, 8, { 0, 0, 200, 255 })

	local dots, right = 1, { u0 = 0.5, v0 = 0, u1 = 1, v1 = 1 }
	local screen = wonderland.headless.new(function(_, assets)
		local wide, small = assets:image(strip), assets:image(dot)

		return div():style(sty():size(100, 40):bg("#000000"):row()):children(
			div():style(sty():size(50, 40)):canvas(function(canvas)
				canvas:image(wide, 0, 0, 32, 8)
				canvas:image(wide, 0, 10, 16, 8, right)
				canvas:image(small, 20, 10, 8, 8, nil, "#000000")
				for at = 0, dots - 1 do canvas:image(small, at * 10, 20, 8, 8) end
				canvas:image(wide, 0, 30, 16, 8, right)
			end),
			div():style({ width = 16, height = 8, bgImage = wide.texture, bgImageUV = wide.uv }))
	end, { width = 100, height = 40, fontPath = assert(fontPath) })

	---@param x number
	---@param y number
	---@param expected string
	---@param label string
	local function expect(x, y, expected, label)
		local r, g, b = pixelAt(assert((screen:getPixels())), 100, x, y)
		test.equal(string.format("%d %d %d", r, g, b), expected, label)
	end

	local function expectRest()
		expect(5, 4, "200 0 0", "the left of the picture is on the left")
		expect(26, 4, "0 200 0", "and the right of it on the right")
		expect(8, 14, "0 200 0", "a part is that part alone")
		expect(24, 14, "0 0 0", "a colour is what the picture is drawn through")
		expect(8, 34, "0 200 0", "a picture after others is drawn with its own")
		expect(53, 4, "200 0 0", "and so is what comes after the canvas")
	end

	local ui, window = screen.plugins.ui, screen.window

	ui:present(window)
	ui:frame(window)
	expectRest()
	expect(4, 24, "0 0 200", "one dot")
	expect(24, 24, "0 0 0", "and no more")

	for _, count in ipairs({ 4, 0, 3 }) do
		dots = count
		assert(screen.plugins.layout.contexts[window]).mustDraw = true
		ui:frame(window)
		expectRest()
		expect(24, 24, count > 2 and "0 0 200" or "0 0 0", count .. " dots")
	end

	screen:close()
	os.remove(strip)
	os.remove(dot)

	local canvas = require("wonderland.canvas").new()
	local ok, err = pcall(canvas.image, canvas, picture --[[@as any]], 0, 0, 8, 8)

	test.equal(ok, false, "pixels that are not uploaded are not something to draw")
	test.truthy(tostring(err):find("uploaded", 1, true))
end)

-- A picture past what one upload holds is uploaded in bands, which are layers of one texture: the
-- pixels have to come back out where they went in, across the seam between two of them.
test.skipIf(not canRender)("draws a picture larger than one upload is, in bands", function()
	local side = 2048
	local path = os.tmpname() .. ".png"

	-- A picture of four million pixels, which is two bands, and a ramp down it so that a row that
	-- came back out at the wrong height reads as the wrong colour.
	local picture = image.new(side, side, 4)

	for row = 0, side - 1 do
		local shade = math.floor(row / 8)
		local pixels = picture.pixels

		for column = 0, side - 1 do
			local at = (row * side + column) * 4

			pixels[at], pixels[at + 1], pixels[at + 2], pixels[at + 3] = shade, shade, shade, 255
		end
	end

	assert(picture:save(path))

	local screen = wonderland.headless.new(function(_, assets)
		local big = assets:image(path)

		return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 }, bg = BLACK }):children({
			div():style({ width = big.width, height = big.height, bgImage = big.texture, bgImageUV = big.uv }),
		})
	end, { width = side, height = side, fontPath = assert(fontPath) })

	screen:draw()
	local pixels = assert((screen:getPixels()))
	screen:close()

	---@param row number
	local function shadeAt(row)
		return (pixelAt(pixels, side, 40, row))
	end

	test.equal(shadeAt(0), 0, "the first row of the picture is the first row of the frame")
	test.equal(shadeAt(1000), 125, "and a row of the first band is where it was")
	test.equal(shadeAt(1024), 128, "the row the second band starts at is where it was as well")
	test.equal(shadeAt(2047), 255, "and so is the last row of the picture")

	os.remove(path)
end)

test.skipIf(not canRender)("draws a picture where the box it was given is, the right way up", function()
	local path = os.tmpname() .. ".png"

	writePicture(path)

	local screen = wonderland.headless.new(function(_, assets)
		local logo = assets:image(path)

		return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 }, bg = BLACK }):children({
			div():style({ width = logo.width, height = logo.height, bgImage = logo.texture, bgImageUV = logo.uv }),
		})
	end, { width = 3, height = 3, fontPath = assert(fontPath) })

	screen:draw()
	local pixels = assert((screen:getPixels()))
	screen:close()

	local r, g, b, a = pixelAt(pixels, 3, 0, 0)
	test.equal(r, 255, "the pixel the file holds first is drawn at the corner the layout put it in")
	test.equal(g, 0)
	test.equal(b, 0)
	test.equal(a, 255, "and is opaque, whatever the file said about alpha")

	local tr, tg, tb = pixelAt(pixels, 3, 1, 0)
	test.equal(tr, 0, "the one the file holds beside it is drawn beside it")
	test.equal(tg, 255)
	test.equal(tb, 0)

	local bl, bg, bb = pixelAt(pixels, 3, 0, 1)
	test.equal(bl, 0, "and the row below it is the row below it, not the one above")
	test.equal(bg, 0)
	test.equal(bb, 255)

	local br, brg, brb = pixelAt(pixels, 3, 1, 1)
	test.equal(br, 255, "the last one the file holds is the bottom right corner")
	test.equal(brg, 255)
	test.equal(brb, 255)

	local er, eg, eb = pixelAt(pixels, 3, 2, 2)
	test.equal(er, 0, "and it is two pixels wide, so the rest is what was behind it")
	test.equal(eg, 0)
	test.equal(eb, 0)

	os.remove(path)
end)

-- A picture is drawn through the colour of the box it is on, so a colour the box names tints it and
-- a brightness tints it further. A box that named no colour of its own is white, which is what makes
-- a brightness reach the picture at all: a multiplier over a colour nobody named would leave the
-- picture exactly as it came.
test.skipIf(not canRender)("draws a picture in the colour of the box it is on", function()
	local path = os.tmpname() .. ".png"

	writePicture(path)

	-- The colour is written as a float and read back as a byte, so allow the one the conversion
	-- can differ by.
	---@param value number?
	local function half(value)
		return value ~= nil and math.abs(value - 128) <= 1
	end

	---@param bright number?
	---@param color wonderland.Color?
	---@param at number
	---@return number r, number g, number b
	local function drawn(bright, color, at)
		---@param _ unknown
		---@param assets wonderland.Assets
		---@return wonderland.Element
		local function view(_, assets)
			local logo = assets:image(path)

			return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 } }):children({
				div():style({ width = logo.width, height = logo.height, bgImage = logo.texture,
					bgImageUV = logo.uv, bright = bright, bg = color }),
			})
		end

		local screen = wonderland.headless.new(view, { width = 2, height = 2, fontPath = assert(fontPath) })

		screen:draw()
		local pixels = assert((screen:getPixels()))
		screen:close()

		return pixelAt(pixels, 2, at, at)
	end

	local r, g, b = drawn(0.5, nil, 0)
	test.truthy(half(r), "a picture with no colour named is drawn as it is, made darker by the brightness")
	test.equal(g, 0, "and only the brightness is over it")
	test.equal(b, 0)

	local wr, wg = drawn(0.5, nil, 1)
	test.truthy(half(wr), "and a pixel of it that was white comes out half as bright")
	test.truthy(half(wg))

	local tr, tg, tb = drawn(nil, BLACK, 0)
	test.equal(tr, 0, "while a colour the box did name is what the picture is drawn through")
	test.equal(tg, 0)
	test.equal(tb, 0)

	os.remove(path)
end)

-- A blur is drawn past the box it was asked for: the edge of it is faded over the blur, and what is
-- drawn in the room that makes is what a blurred box is rather than a box with a soft line on it.
test.skipIf(not canRender)("spreads a blurred box past its own edge", function()
	-- Sixteen pixels of white in the middle of forty, which puts its left edge at twelve.
	---@param blur number?
	---@return string
	local function drawn(blur)
		local inside = { width = { abs = 16 }, height = { abs = 16 }, bg = WHITE }
		inside.blur = blur

		local screen = wonderland.headless.new(function()
			return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 }, direction = "row",
				justify = "center", align = "center" }):children({
				div():style(inside),
			})
		end, { width = 40, height = 16, fontPath = assert(fontPath) })

		screen:draw()
		local pixels = assert((screen:getPixels()))
		screen:close()

		return pixels
	end

	---@param pixels string
	---@param x number
	---@return number r
	local function across(pixels, x)
		return select(1, pixelAt(pixels, 40, x, 8))
	end

	local sharp = drawn(nil)
	test.equal(across(sharp, 20), 255, "a box with no blur is drawn sharp, in the middle of it")
	test.equal(across(sharp, 11), 0, "and where it is not, there is nothing")

	local spread = drawn(4)
	test.truthy((across(spread, 11) or 0) > 0, "a blurred box is drawn a pixel outside its edge")
	test.truthy((across(spread, 6) or 0) > 0, "and further out than that, which is the blur it asked for")
	test.truthy((across(spread, 12) or 0) < 255, "its own edge is no longer the whole of it")
	test.equal(across(spread, 2), 0, "and past the blur there is still nothing")
	test.equal(across(spread, 20), 255, "while the middle of it is drawn as it was")
end)

test.skipIf(not canRender)("spreads a blurred picture past its box", function()
	local path = os.tmpname() .. ".png"

	-- A solid picture, because the sampler is linear: a picture with four colours is blended at
	-- every pixel of a scaling, and this test is about where a picture is drawn, not how its
	-- colours are filtered. A solid one is still itself wherever it lands.
	local solid = image.new(2, 2, 3)
	for y = 0, 1 do
		for x = 0, 1 do solid:setPixel(x, y, 255, 255, 255) end
	end
	assert(solid:save(path))

	-- The picture is a small file drawn over four times its size, in the middle of the window.
	---@param blur number?
	---@return string pixels
	local function drawn(blur)
		---@param _ unknown
		---@param assets wonderland.Assets
		---@return wonderland.Element
		local function view(_, assets)
			local logo = assets:image(path)

			return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 }, direction = "row",
				justify = "center", align = "center" }):children({
				div():style({ width = logo.width * 4, height = logo.height * 4, bgImage = logo.texture,
					bgImageUV = logo.uv, blur = blur }),
			})
		end

		local screen = wonderland.headless.new(view, { width = 40, height = 16, fontPath = assert(fontPath) })

		screen:draw()
		local pixels = assert((screen:getPixels()))
		screen:close()

		return pixels
	end

	---@param pixels string
	---@param x number
	local function across(pixels, x)
		-- The red channel is what says where the white picture is drawn.
		return select(1, pixelAt(pixels, 40, x, 6))
	end

	local sharp = drawn(nil)
	test.equal(across(sharp, 11), 0, "a picture with no blur is drawn where its box is and no further")
	test.equal(across(sharp, 17), 255, "and it is the picture it came from, drawn as it is")

	local spread = drawn(3)
	test.truthy((across(spread, 11) or 0) > 0, "a blurred picture is drawn past the box it is in")
	test.truthy((across(spread, 13) or 0) > 0, "over the whole of the blur it asked for")
	test.truthy((across(spread, 17) or 0) < 255, "and the picture itself is no longer drawn in full")
	test.equal(across(spread, 3), 0, "while nothing at all is drawn past the blur")

	os.remove(path)
end)

-- Text is not one picture but one per glyph, so a blurred line is every glyph of it spread by the
-- blur: the ink of it goes soft and reaches where it did not, rather than staying as it was.
test.skipIf(not canRender)("softens the text inside a blurred box", function()
	local VALUE = "lil"

	---@param blur number?
	local function drawn(blur)
		local style = { width = { abs = 40 }, height = { abs = 16 }, direction = "column",
			justify = "center", align = "center", fg = WHITE, fontSize = 14, blur = blur }

		local screen = wonderland.headless.new(function()
			return div():style(style):children({ text(VALUE) })
		end, { width = 40, height = 16, fontPath = assert(fontPath) })

		screen:draw()
		local pixels = assert((screen:getPixels()))
		screen:close()

		local peak, columns = 0, 0

		for x = 0, 39 do
			local most = 0

			for y = 0, 15 do
				most = math.max(most, select(1, pixelAt(pixels, 40, x, y)) or 0)
			end

			peak = math.max(peak, most)

			if most > 0 then
				columns = columns + 1
			end
		end

		return peak, columns
	end

	local sharpPeak, sharpColumns = drawn(nil)
	local softPeak, softColumns = drawn(2)

	test.truthy(sharpPeak > 0, "the text of a box with no blur is drawn in ink of its own")
	test.truthy(softPeak < sharpPeak, "the text of a blurred box is not as dark as it was")
	test.truthy(softColumns > sharpColumns, "and its ink reaches further across the box than it did")
end)

-- A pen is not always on a pixel: what HarfBuzz and CoreText place a line with are fractions of a
-- pixel, and so is a line set against the right of its box. A reader that draws a glyph at the pixel
-- it sits on leaves the fraction to the sampler, which spreads the glyph over a column it had no ink
-- in and makes it fainter -- one letter crisp, the next soft. Where the reader draws a glyph at the
-- fraction itself, the atlas keeps a copy for each quarter of a pixel and the line picks the one its
-- pen is nearest: the ink never grows a column, and none of it is diluted.
test.skipIf(not canRender)("draws a letter between pixels without spreading it over them", function()
	local reader = require("wonderland.font.reader")
	local real = assert(reader.get())

	---@param shift number # How far every glyph of the line is placed past where the font put it
	---@return string pixels
	---@return number columns # How many columns have ink on them
	---@return number peak # And the most ink any pixel of the line has
	local function drawn(shift)
		---@param face texter.Face
		---@param value string
		---@param pixelHeight number
		---@return texter.Line
		local function shape(face, value, pixelHeight)
			local line = real.shape(face, value, pixelHeight)

			for _, glyph in ipairs(line.glyphs) do
				glyph.x = glyph.x + shift
			end

			return line
		end

		reader.set({
			open = real.open,
			openBytes = real.openBytes,
			shape = shape,
			ink = real.ink,
			metrics = real.metrics,
			subpixel = real.subpixel,
		})

		local ok, pixels, columns, peak = pcall(function()
			local screen = wonderland.headless.new(function()
				return div():style({ width = { abs = 64 }, height = { abs = 24 }, direction = "column",
					bg = BLACK, fg = WHITE, fontSize = 16 }):children({ text("lil") })
			end, { width = 64, height = 24, fontPath = assert(fontPath) })

			screen:draw()
			local drawnPixels = assert((screen:getPixels()))
			screen:close()

			local count, most = 0, 0

			for x = 0, 63 do
				local column = 0

				for y = 0, 23 do
					column = math.max(column, select(1, pixelAt(drawnPixels, 64, x, y)) or 0)
				end

				if column > 30 then
					count = count + 1
				end

				most = math.max(most, column)
			end

			return drawnPixels, count, most
		end)

		reader.set(real)
		assert(ok, pixels)

		local knownPixels = assert(pixels)
		local knownColumns = assert(tonumber(assert(columns)))
		local knownPeak = assert(tonumber(assert(peak)))

		return knownPixels, knownColumns, knownPeak
	end

	local whole, wholeColumns, wholePeak = drawn(0)
	local quarter, quarterColumns, quarterPeak = drawn(0.25)
	local half, halfColumns, halfPeak = drawn(0.5)

	test.equal(wholeColumns, quarterColumns, "a quarter of a pixel along, the line has ink in the same columns")
	test.equal(wholeColumns, halfColumns, "and half a pixel along, in those columns still")
	test.truthy(quarterPeak >= wholePeak * 0.6, string.format("and its ink is not diluted: %d of %d", quarterPeak, wholePeak))
	test.truthy(halfPeak >= wholePeak * 0.6, string.format("nor is it at half a pixel: %d of %d", halfPeak, wholePeak))
	test.truthy(half ~= whole and half ~= drawn(1),
		"and half a pixel along is neither where the pixel is nor where the next one is")
end)

test.skipIf(not canRender)("draws the frame of a gif the clock is on", function()
	---@type wonderland.Stream?
	local dance = nil

	---@param _ unknown
	---@param assets wonderland.Assets
	---@return wonderland.Element
	local function view(_, assets)
		dance = dance or assets:gif(SPINNER)
		local frame = assert(assert(dance):current())

		return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 }, bg = BLACK }):children({
			div():style({ width = frame.width, height = frame.height, bgImage = frame.texture,
				bgImageUV = frame.uv }),
		})
	end

	local screen = wonderland.headless.new(view, { width = 4, height = 4, fontPath = assert(fontPath) })

	--- The colour of the pixel the first frame's picture covers.
	local function drawn()
		screen:draw()

		return pixelAt(assert((screen:getPixels())), 4, 1, 1)
	end

	local r, g = drawn()
	test.equal(r, 255, "the first frame of the gif is red")
	test.equal(g, 0)

	-- The clock is the test's, and the frames are played from the delay each one came with: the
	-- first frame is a tenth of a second, the third two of them. See `wonderland.util.assets`.
	local assets = screen.assets

	assets:advance(0)
	assets:advance(0.1)

	local secondR, secondG = drawn()
	test.equal(secondR, 0, "the second frame is green")
	test.equal(secondG, 255)

	assets:advance(0.2)

	local thirdB = select(3, drawn())
	test.equal(thirdB, 255, "and the third is blue")

	assets:advance(0.4)

	local wrappedR = select(1, drawn())
	test.equal(wrappedR, 255, "and then it is red again")

	test.truthy(dance ~= nil, "the screen is drawn from a gif at all")
	screen:close()
end)

test.skipIf(not canRender)("asks the loop for the time the next frame of a gif is due", function()
	---@type wonderland.Stream?
	local dance = nil

	---@param _ unknown
	---@param assets wonderland.Assets
	---@return wonderland.Element
	local function view(_, assets)
		dance = dance or assets:gif(SPINNER)
		local frame = assert(assert(dance):current())

		return div():style({ width = { rel = 1.0 }, height = { rel = 1.0 }, bg = BLACK }):children({
			div():style({ width = frame.width, height = frame.height, bgImage = frame.texture,
				bgImageUV = frame.uv }),
		})
	end

	local screen = wonderland.headless.new(view, { width = 4, height = 4, fontPath = assert(fontPath) })

	screen:draw()

	---@type number?
	local waited = nil
	local handler = {
		setMode = function() end,
		---@param seconds number
		setTimeout = function(_, seconds)
			---@cast seconds number
			waited = seconds
		end,
		close = function() end,
		exit = function() end,
	}
	---@cast handler wonderland.plugin.TickHost

	-- What the ui reads is the wall clock, and a gif that started before the beginning of it is one
	-- whose next frame is due now: the frame it is on was started a very long time ago.
	---@cast dance wonderland.Stream
	dance.at = 0

	local was = dance.index
	local ctx = assert(screen.plugins.layout.contexts[screen.window])

	screen.plugins.ui:tick(screen.window, handler)

	test.equal(dance.index, was + 1, "the tick moved it on to its next frame")
	test.truthy(ctx.owed, "and left the screen it is on owed a frame")
	test.truthy(waited ~= nil and waited > 0, "and told the loop when to come back")

	-- The frame it owes is drawn as the display's time allows, and once it has been the loop is
	-- woken for the gif's own next frame rather than for a frame that is already there. Drawing
	-- that frame costs what the machine costs, and the wait that comes out of it is what is left of
	-- the gif's own delay -- so the frame's start is set again here, and what is asked for is the
	-- whole of that delay rather than the delay less the time a frame took.
	ctx.owed = false
	waited = nil

	---@cast dance wonderland.Stream
	dance.at = wonderland.time.now()

	screen.plugins.ui:tick(screen.window, handler)

	test.equal(dance.index, was + 1, "which is not due yet")
	test.truthy(waited ~= nil, "so the loop is told when it is")
	test.greater(waited or 0, 0.09, "which is most of the tenth of a second the frame is shown for")
	test.lessEqual(waited or 0, 0.1)

	screen:close()
end)

test.skipIf(not canRender)("routes map and windowClose to the window plugin", function()
	local screen = wonderland.headless.new(function()
		return div()
	end, { width = 8, height = 8, fontPath = assert(fontPath) })

	local seen = {}
	local windowPlugin = screen.plugins.window
	local original = windowPlugin.event

	---@param self wonderland.plugin.Window<unknown>
	---@param event wonderland.Event
	---@param handler winit.EventManager
	local function onEvent(self, event, handler)
		seen[#seen + 1] = event.name
		return original and original(self, event, handler)
	end

	windowPlugin.event = onEvent

	local exits = 0
	screen.handler.exit = function()
		exits = exits + 1
	end

	screen:event({ name = "map", window = screen.window })
	screen:event({ name = "windowClose", window = screen.window })

	test.equal(seen[1], "map", "a map reaches the window plugin")
	test.equal(seen[2], "windowClose", "and so does a close")
	test.equal(exits, 1, "which asks the headless loop to end")

	screen:close()
end)
