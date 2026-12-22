-- What a pointer and a key do to the text of a field: which of it is selected, and what is told of it.
local test = require("lde-test")
local wonderland = require("wonderland")

local div = wonderland.div

---@type winit.KeyModifiers
local NO_MODIFIERS = { shift = false, lock = false, ctrl = false, alt = false, super = false }

--- Hand a typed event to the screen, the way the window loop would.
---@param screen wonderland.Headless<unknown>
---@param event wonderland.Event
local function sendEvent(screen, event)
	return screen:event(event)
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
		print("selection tests skipped: " .. gpuErr)
	end
end

local canRender = fontPath ~= nil and gpuErr == nil

local WHITE = { r = 1.0, g = 1.0, b = 1.0, a = 1.0 }

-- A double click is two presses of a hand, which moves between them: what is under both is one word,
-- and neither the drift nor the space beside the word is a selection.
test.skipIf(not canRender)("a double click selects the whole word, however the hand drifts", function()
	local value = "hello brave world"
	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 300 }, height = { abs = 40 } }):children(
			div():style({ width = { abs = 300 }, height = { abs = 40 }, fg = WHITE })
				:input({ name = "field", value = value, oninput = function() end }):children(wonderland.text(value))
		)
	end, { width = 300, height = 40, fontPath = assert(fontPath) })
	local window, layout = screen.window, screen.plugins.layout
	screen:draw()

	local ctx = assert(layout.contexts[window])
	local font = assert(assert(screen.plugins.render.sharedResources).fontManager:getDefault())
	local before, whole = font:getRun("hello ").width, font:getRun("hello brave").width

	--- A press that moves a pixel before it is let go of, as a hand's does.
	---@param x number
	---@param y number
	local function driftingClick(x, y)
		sendEvent(screen, { name = "mousePress", window = window, x = x, y = y, button = 1 })
		sendEvent(screen, { name = "mouseMove", window = window, x = x + 1, y = y })
		sendEvent(screen, { name = "mouseRelease", window = window, x = x + 1, y = y, button = 1 })
		screen:draw()
	end

	---@return string
	local function selected()
		local _, _, _, from, to = layout:getCaret(window)
		return value:sub((from or 0) + 1, to or 0)
	end

	-- Every place in the word, its two edges among them.
	for x = math.ceil(before) + 1, math.floor(whole) - 1, 3 do
		driftingClick(x, 8)
		test.equal(selected(), "", "a click that drifted a pixel is a caret and not a selection")

		driftingClick(x + 1, 9)
		test.equal(selected(), "brave")

		ctx.lastPressTime = nil
	end

	-- The keys that walk by words stop where the words do.
	screen:click(290, 8)
	local ctrl = { shift = false, lock = false, ctrl = true, alt = false, super = false }
	sendEvent(screen, { name = "keyPress", window = window, key = "left", modifiers = ctrl })
	test.equal(layout:getCursorPos(window), #"hello brave ")
	sendEvent(screen, { name = "keyPress", window = window, key = "left", modifiers = ctrl })
	test.equal(layout:getCursorPos(window), #"hello ")

	ctx.lastPressTime = nil
	screen:drag(0, 8, 290, 8)
	test.equal(selected(), value, "and a drag still selects what it is dragged over")

	screen:close()
end)

test.skipIf(not canRender)("a key typed is told to the field once", function()
	local told = 0
	local screen = wonderland.headless.new(function()
		return div():style({ direction = "row", width = { abs = 100 }, height = { abs = 30 } }):children(
			div():style({ width = { abs = 100 }, height = { abs = 30 }, fg = WHITE })
				:input({ name = "field", value = "", oninput = function(typed)
					told = told + 1
					return { type = "typed", value = typed }
				end })
		)
	end, { width = 100, height = 30, fontPath = assert(fontPath) })

	screen:click(50, 15)
	sendEvent(screen, { name = "keyPress", window = screen.window, key = "a", modifiers = NO_MODIFIERS })
	test.equal(told, 1)

	screen:close()
end)
