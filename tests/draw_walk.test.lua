-- The C draw walk against the Lua one: every frame builds one screen and walks it with both, and the
-- instances and runs the two batches hold must be byte for byte the same.
--
-- The screen has no gpu: it is laid out and walked with the real layout and ui modules, a fake
-- font measures lines into the runs the walk draws, and a fake render plugin supplies only the
-- frame size the walk asks for. What the frames vary is what changes a walk's output: hover,
-- text, a subtree before others growing and shrinking, scrolling, rounded clips, resizing and
-- canvases that draw something new every frame, with the caret moving through fields.
local test = require("lde-test")
local ffi = require("ffi")
local layout = require("wonderland.layout")
local wonderland = require("wonderland")
local element = require("wonderland.element")
local UIPlugin = require("wonderland.plugin.ui")
local QuadBatch = require("wonderland.util.quad_batch")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

local RUN_NUMBERS = QuadBatch.RUN_NUMBERS
local INSTANCE_SIZE = QuadBatch.INSTANCE_SIZE

---@class DrawWalkLine
---@field first number
---@field count number
---@field rtl number
---@field width number

---@class DrawWalkGlyph
---@field x number
---@field y number
---@field width number
---@field height number
---@field pen number
---@field advance number
---@field uv0 number
---@field uv1 number
---@field texture number
---@field cluster number
---@field own number

---@class DrawWalkRun
---@field width number
---@field height number
---@field lineCount number
---@field lines table<number, DrawWalkLine>
---@field glyphs table<number, DrawWalkGlyph>?
---@field count number
---@field id number
---@field view wl_run_view?

--- The run as a font hands it out: its glyphs and lines in arrays of structs, and the view of both
--- the C walk reads.
---@param run DrawWalkRun
---@return DrawWalkRun
local function asFontRun(run)
	run.lines = ffi.new("wl_line[?]", run.lineCount, run.lines) --[[@as table<number, DrawWalkLine>]]

	if run.glyphs ~= nil then
		run.glyphs = ffi.new("wl_glyph[?]", run.count, run.glyphs) --[[@as table<number, DrawWalkGlyph>]]
	end

	run.view = ffi.new("wl_run_view", run.glyphs, run.lines, run.width, run.height, run.count, run.lineCount)

	return run
end

local nextRunId = 0
---@type table<string, DrawWalkRun>
local runCache = {}

--- A line measured by a fixed font: six pixels a glyph, fourteen a line, textures cycling so
--- runs change between texts, and no ink for a space.
---@param value string
---@param maxWidth number?
---@return DrawWalkRun
local function makeRun(value, maxWidth)
	local key = maxWidth == nil and value or (value .. "\1" .. tostring(maxWidth))
	local cached = runCache[key]

	if cached ~= nil then
		return cached
	end

	---@type table<number, DrawWalkLine>
	local lines = {}
	---@type table<number, DrawWalkGlyph>
	local glyphs = {}
	local glyphAt = 0
	local start = 1
	local line = 0
	local widest = 0

	while true do
		local breakAt = value:find("\n", start, true)
		local stop = breakAt ~= nil and breakAt - 1 or #value
		local count = stop - start + 1
		local first = glyphAt

		for at = 0, count - 1 do
			local byte = value:byte(start + at) or 32
			local x = at * 6

			glyphs[glyphAt] = {
				x = x,
				y = 0,
				width = byte == 32 and 0 or 5,
				height = 10,
				pen = x,
				advance = 6,
				uv0 = (byte % 7) * 3000,
				uv1 = (byte % 7) * 3000 + 2999,
				texture = 10 + byte % 4,
				cluster = at,
				own = 2,
			}

			glyphAt = glyphAt + 1
		end

		local width = count * 6
		lines[line] = { first = first, count = count, rtl = 0, width = width }

		if width > widest then
			widest = width
		end

		line = line + 1

		if breakAt == nil then
			break
		end

		start = breakAt + 1
	end

	nextRunId = nextRunId + 1

	---@type DrawWalkRun
	local run = asFontRun({
		width = widest,
		height = line * 14,
		lines = lines,
		lineCount = line,
		glyphs = glyphAt > 0 and glyphs or nil,
		count = glyphAt,
		id = nextRunId,
	})

	runCache[key] = run

	return run
end

---@class DrawWalkFont
---@field getRun fun(self: unknown, value: string, maxWidth: number?): DrawWalkRun

---@class DrawWalkFontManager
---@field get fun(self: unknown, id: number): DrawWalkFont
---@field getDefault fun(self: unknown): DrawWalkFont

---@param _ unknown
---@param value string
---@param maxWidth number?
---@return DrawWalkRun
local function fontGetRun(_, value, maxWidth)
	return makeRun(value, maxWidth)
end

---@type DrawWalkFont
local fakeFont = {
	getRun = fontGetRun,
}

---@param _ unknown
---@param _ unknown
---@return DrawWalkFont
local function fontManagerGet(_, _)
	return fakeFont
end

---@return DrawWalkFont
local function fontManagerDefault()
	return fakeFont
end

---@type DrawWalkFontManager
local fakeFontManager = {
	get = fontManagerGet,
	getDefault = fontManagerDefault,
}

---@class DrawWalkState
---@field width number
---@field height number
---@field hover number
---@field texts string[]
---@field extraFixed boolean
---@field extraRow boolean
---@field scroll number
---@field clipRadius number
---@field canvasMode number
---@field canvasTick number
---@field focusName string?
---@field cursor number
---@field anchor number?
---@field values table<string, string>
---@field fields table<string, wonderland.Element>
---@field hoverables wonderland.Element[]

---@class DrawWalkTarget
---@field screen wonderland.Layout.Screen
---@field luaUI wonderland.plugin.UI
---@field nativeUI wonderland.plugin.UI? # The C walk, where the library loaded
---@field window wonderland.RenderWindow

---@class DrawWalkHarness: DrawWalkTarget
---@field state DrawWalkState

local COLORS = { "#1b1e28", "#222838", "#26324a", "#2c3350", "#426bd9" }

local rootStyle = sty():column():wrel(1):hrel(1):pad(4):gap(4):bg("#12141c")
local topStyle = sty():row():wrel(1):h(36):gap(4):pad(2):bg("#181b25")
local contentStyle = sty():row():wrel(1):h(250):gap(4)
local sidebarStyle = sty():column():w(120):h(244):gap(2):pad(2):bg("#171a22")
local rowStyle = sty():row():w(112):h(30):gap(2):pad(2):align("center"):bg("#1d2130"):radius(4)
local rowHover = sty():bg("#2b3550")
local mainRadiusStyles = {
	[0] = sty():column():w(330):h(244):gap(2):pad(4):bar(8, 20, "#556077"):bg("#151821"),
	[10] = sty():column():w(330):h(244):gap(2):pad(4):bar(8, 20, "#556077"):bg("#151821"):radius(10),
}
local cardRowStyle = sty():row():wrel(1):h(64):gap(2)
local cardStyle = sty():column():w(150):h(64):pad(3):gap(2):radius(4):bg("#1b1e28")
local cardHover = sty():bg("#26324a")
local imageStyle = sty():wrel(1):h(16):radius(2):bg("#2c3350")
local titleStyle = sty():w(130):h(12):fg("#e6e9f2")
local subtitleStyle = sty():w(130):h(10):fg("#8b93a7")
local buttonStyle = sty():row():justify("center"):align("center"):size(26, 14):radius(4):bg("#426bd9")
local buttonHover = sty():bg("#6f8df0")
local buttonLineStyle = sty():w(12):h(10):fg("#ffffff")
local fieldStyle = sty():w(110):h(20):pad(2):bg("#0d0f14"):radius(3):fg("#ffffff")
local iconStyle = sty():size(10, 10):radius(2):bg("#3a4a70")
local avatarStyle = sty():size(12, 12):radius(6):bg("#4f5f88")
local badgeStyle = sty():size(8, 8):radius(2):bg("#8a6a2a")
local fixedStyle = sty():column():w(20):h(28):gap(1):pad(1):bg("#202534")
local extraBoxStyle = sty():w(16):h(4):bg("#426bd9")
local footerStyle = sty():row():wrel(1):h(30):gap(4):pad(2):align("center"):bg("#181b25")
local footerTextStyle = sty():w(60):h(12):fg("#8b93a7")
local bannerStyle = sty():row():wrel(1):h(14):pad(2):bg("#403040")
local bannerLineStyle = sty():w(100):h(8):fg("#d0c0d0")
local sidebarLineStyle = sty():w(44):h(12):fg("#ffffff")
local sidebarSubStyle = sty():w(44):h(8):fg("#667092")
local plusStyle = sty():w(6):h(10):fg("#ffffff")
local footerButtonStyle = sty():row():justify("center"):align("center"):size(30, 18):radius(3):bg("#232a3b")
local footerButtonLineStyle = sty():w(8):h(10):fg("#96a0b8")

local function noop() end

---@param value string
---@param style wonderland.StyleBuilder | wonderland.Style | nil
---@return wonderland.Element
local function line(value, style)
	local made = text(value)

	if style ~= nil then
		made:style(style)
	end

	element.setRun(made, makeRun(value))

	return made
end

---@param kind string
---@param value string
---@return wonderland.Element
local function field(kind, value)
	local made = div():style(fieldStyle):input({
		name = kind,
		value = value,
		oninput = noop,
	})

	element.setRun(made, makeRun(value))

	return made
end

---@param state DrawWalkState
---@return wonderland.Element
local function buildView(state)
	local hoverables = state.hoverables

	for index = 1, #hoverables do
		hoverables[index] = nil
	end

	state.fields = {}

	local hoverAt = state.hover
	local at = 0

	---@param item wonderland.Element
	---@return wonderland.Element
	local function hoverable(item)
		at = at + 1
		hoverables[at] = item

		if hoverAt == at then
			element.hovering(item, true)
		end

		return item
	end

	local fixed = div():style(fixedStyle):children(
		div():style(extraBoxStyle),
		div():style(extraBoxStyle)
	)

	if state.extraFixed then
		fixed:children(div():style(extraBoxStyle))
	end

	local search = field("search", state.values.search or "")
	local note = field("note", state.values.note or "")
	state.fields.search = search
	state.fields.note = note

	local toolbar = div():style(topStyle):children(
		line("Library", sty():w(64):h(14):fg("#ffffff")),
		search,
		hoverable(div():style(buttonStyle):children(line("Go", buttonLineStyle)):hover(buttonHover)),
		fixed
	)

	local rows = {}
	local sidebarAt = 0

	for index = 1, 7 do
		sidebarAt = sidebarAt + 1
		local title = state.texts[sidebarAt] or "Row"
		local subtitle = state.texts[sidebarAt + 8] or "Sub"

		rows[index] = hoverable(div():style(rowStyle):children(
			div():style(avatarStyle),
			div():style(iconStyle),
			line(title, sidebarLineStyle),
			line(subtitle, sidebarSubStyle),
			div():style(badgeStyle),
			div():style(sty():row():justify("center"):align("center"):size(16, 16):radius(4):bg("#31415f")):children(
				line("+", plusStyle))
		):hover(rowHover))
	end

	local sidebar = div():style(sidebarStyle):children(rows)
	local contentChildren = { sidebar }

	local mainChildren = {}
	local cardAt = 0

	if state.extraRow then
		mainChildren[#mainChildren + 1] = div():style(bannerStyle):children(
			line("Featured", bannerLineStyle))
	end

	for _ = 1, 6 do
		local cards = {}

		for column = 1, 2 do
			cardAt = cardAt + 1
			local image = div():style(imageStyle)

			if state.canvasMode > 0 and cardAt == 2 then
				local mode = state.canvasMode
				local tick = state.canvasTick

				image:canvas(function(draw)
					if mode == 1 then
						draw:rect(1, 1, 8, 8, "#ff8800")
					else
						draw:rect(1, 1, 2 + tick % 12, 6, assert(COLORS[1 + tick % #COLORS]))
					end
				end)
			end

			local titleText = state.texts[cardAt] or ("Album " .. cardAt)
			local subText = state.texts[cardAt + 16] or ("Artist " .. cardAt)
			local button = hoverable(div():style(buttonStyle):children(
				line("+", buttonLineStyle)):hover(buttonHover))

			cards[column] = hoverable(div():style(cardStyle):children(
				image,
				line(titleText, titleStyle),
				line(subText, subtitleStyle),
				button
			):hover(cardHover))
		end

		mainChildren[#mainChildren + 1] = div():style(cardRowStyle):children(cards)
	end

	local main = div():style(mainRadiusStyles[state.clipRadius] or mainRadiusStyles[0]):scroll(state.scroll)
		:children(mainChildren)
	contentChildren[2] = main

	local content = div():style(contentStyle):children(contentChildren)

	local footerChildren = { line("Footer", footerTextStyle), note }

	for index = 1, 5 do
		footerChildren[#footerChildren + 1] = hoverable(div():style(footerButtonStyle)
			:children(line("F" .. index, footerButtonLineStyle)))
	end

	local footer = div():style(footerStyle):children(footerChildren)

	return div():style(rootStyle):children(toolbar, content, footer)
end

---@param state DrawWalkState
---@return wonderland.Element?, number?, number?, number?, number?
local function stateCaret(state)
	local name = state.focusName

	if name == nil then
		return nil, nil, nil
	end

	local target = state.fields[name]

	if target == nil then
		return nil, nil, nil
	end

	local value = state.values[name] or ""
	local cursor = math.min(math.max(state.cursor, 0), #value)
	local start = 1

	for index = cursor, 1, -1 do
		if value:byte(index) == 10 then
			start = index + 1
			break
		end
	end

	local line = 0
	local pos = 1

	while true do
		local breakAt = value:find("\n", pos, true)

		if breakAt ~= nil and breakAt < start then
			line = line + 1
			pos = breakAt + 1
		else
			break
		end
	end

	local column = cursor - (start - 1)
	local anchor = math.min(math.max(state.anchor or cursor, 0), #value)

	if anchor == cursor then
		return target, line, column
	end

	return target, line, column, math.min(anchor, cursor), math.max(anchor, cursor)
end

---@return DrawWalkHarness
local function newHarness()
	---@type DrawWalkState
	local state = {
		width = 640,
		height = 400,
		hover = 0,
		texts = {},
		extraFixed = false,
		extraRow = false,
		scroll = 0,
		clipRadius = 0,
		canvasMode = 0,
		canvasTick = 0,
		focusName = nil,
		cursor = 0,
		anchor = nil,
		values = { search = "search", note = "hello" },
		fields = {},
		hoverables = {},
	}

	for index = 1, 32 do
		state.texts[index] = "Text " .. index
	end

	local layoutPlugin = {
		getCaret = function()
			return stateCaret(state)
		end,
	}

	local renderPlugin = {
		sharedResources = {
			fontManager = fakeFontManager,
		},
		size = function() return state.width, state.height end,
		setRenderData = function() end,
	}

	local window = {}

	local luaUI = UIPlugin.new(layoutPlugin --[[@as wonderland.plugin.UI.Layout]],
		renderPlugin --[[@as wonderland.plugin.UI.Render]])
	luaUI.native = false

	local nativeUI = UIPlugin.new(layoutPlugin --[[@as wonderland.plugin.UI.Layout]],
		renderPlugin --[[@as wonderland.plugin.UI.Render]])

	---@type DrawWalkHarness
	local harness = {
		screen = layout.new(),
		luaUI = luaUI --[[@as wonderland.plugin.UI]],
		nativeUI = nativeUI.native and nativeUI --[[@as wonderland.plugin.UI]] or nil,
		state = state,
		window = window --[[@as wonderland.RenderWindow]],
	}

	return harness
end

--- Builds the frame's element tree and one laid out screen for it.
---@param harness DrawWalkHarness
---@return number root
local function buildFrame(harness)
	local state = harness.state
	element.beginFrame()

	local tree = buildView(state)
	local screen = harness.screen

	local root = screen:fromElement(tree)
	screen:solve(state.width, state.height)

	return root
end

---@param walked wonderland.QuadBatch
---@param expected wonderland.QuadBatch
---@param label string
local function checkBatch(walked, expected, label)
	test.equal(walked.quads, expected.quads, label .. ": quad count")
	test.equal(walked.runCount, expected.runCount, label .. ": run count")

	if walked.quads > 0 then
		local bytes = walked.quads * INSTANCE_SIZE
		test.equal(ffi.C.memcmp(walked.instances, expected.instances, bytes), 0, label .. ": instance bytes")
	end

	if walked.runCount > 0 then
		local bytes = walked.runCount * RUN_NUMBERS * ffi.sizeof("uint32_t")
		test.equal(ffi.C.memcmp(walked.runs, expected.runs, bytes), 0, label .. ": run bytes")
	end
end

--- Walks the same solved screen in Lua and in C.
---@param harness DrawWalkTarget
---@param root number
---@param label string
local function checkFrame(harness, root, label)
	local ctx = { screen = harness.screen, root = root }

	harness.luaUI:walk(harness.window, ctx --[[@as wonderland.plugin.Layout.Context]])

	local nativeUI = harness.nativeUI

	if nativeUI ~= nil then
		local nativeCtx = { screen = harness.screen, root = root }

		nativeUI:walk(harness.window, nativeCtx --[[@as wonderland.plugin.Layout.Context]])
		checkBatch(nativeUI.batch, harness.luaUI.batch, label)
	end
end

---@class DrawWalkRandom
---@field state number

---@param rng DrawWalkRandom
---@param limit number
---@return number
local function random(rng, limit)
	rng.state = (rng.state * 1103515245 + 12345) % 2147483648

	return math.floor(rng.state / 2147483648 * limit)
end

---@param state DrawWalkState
---@param rng DrawWalkRandom
---@param frame number
local function mutate(state, rng, frame)
	if random(rng, 3) == 0 then
		state.hover = random(rng, 40) - 1
	end

	if random(rng, 2) == 0 then
		local at = 1 + random(rng, 20)
		state.texts[at] = string.format("Text %d-%d", at, frame + random(rng, 9))
	end

	if random(rng, 5) == 0 then
		state.extraFixed = not state.extraFixed
	end

	if random(rng, 6) == 0 then
		state.extraRow = not state.extraRow
	end

	if random(rng, 4) == 0 then
		state.scroll = random(rng, 120)
	end

	if random(rng, 7) == 0 then
		state.clipRadius = state.clipRadius == 0 and 10 or 0
	end

	if random(rng, 8) == 0 then
		state.canvasMode = random(rng, 3)
	end

	if state.canvasMode > 0 then
		state.canvasTick = state.canvasTick + 1
	end

	if random(rng, 5) == 0 then
		local names = { false, "search", "note" }

		state.focusName = names[1 + random(rng, 3)] or nil
		state.cursor = random(rng, 10)
		state.anchor = random(rng, 3) == 0 and random(rng, 10) or nil
	end

	if state.focusName ~= nil then
		if random(rng, 3) == 0 then
			state.cursor = (state.cursor + 1 + random(rng, 4)) % 12
			state.anchor = random(rng, 3) == 0 and random(rng, 12) or nil
		end

		if random(rng, 9) == 0 then
			state.values.search = frame % 2 == 0 and "searching" or "search"
		end
	end

	if random(rng, 30) == 0 then
		local sizes = { { 640, 400 }, { 520, 360 }, { 720, 460 } }
		local pick = assert(sizes[1 + random(rng, #sizes)])
		state.width, state.height = pick[1], pick[2]
	end
end

test.it("the two walks match across a seeded random sequence", function()
	local harness = newHarness()
	local rng = { state = 0x0badf00d }
	local state = harness.state

	for frame = 1, 90 do
		if frame > 1 then
			mutate(state, rng, frame)
		end

		local root = buildFrame(harness)
		checkFrame(harness, root, "frame " .. frame)
	end
end)

test.it("a canvas is drawn by both walks as it is this frame", function()
	local harness = newHarness()
	local state = harness.state
	state.canvasMode = 2

	local firstRoot = buildFrame(harness)
	checkFrame(harness, firstRoot, "canvas frame 1")

	for frame = 2, 8 do
		state.canvasTick = frame
		local root = buildFrame(harness)
		checkFrame(harness, root, "canvas frame " .. frame)
	end
end)

test.it("clips, sizes and the caret are drawn the same by both walks", function()
	local harness = newHarness()
	local state = harness.state
	local baseRoot = buildFrame(harness)
	checkFrame(harness, baseRoot, "base")

	for frame = 1, 12 do
		state.focusName = frame % 3 == 0 and "search" or nil
		state.cursor = frame % 5
		state.anchor = frame % 4 == 0 and 0 or nil
		state.clipRadius = frame % 2 == 0 and 10 or 0
		state.scroll = (frame * 17) % 90
		state.width = frame % 2 == 0 and 400 or 520
		state.height = 400 - frame % 3 * 20

		local root = buildFrame(harness)
		checkFrame(harness, root, "variant " .. frame)
	end
end)

--- A box with a random selection of everything a node can draw or cut its children by.
---@param rng DrawWalkRandom
---@param depth number
---@return wonderland.Element
local function randomBox(rng, depth)
	local style = sty():w(20 + random(rng, 200)):h(10 + random(rng, 120)):pad(random(rng, 6)):gap(random(rng, 4))
	style = random(rng, 2) == 0 and style:row() or style:column()

	if random(rng, 2) == 0 then style:bg(assert(COLORS[1 + random(rng, #COLORS)])) end
	if random(rng, 3) == 0 then style:radius(random(rng, 40)) end
	if random(rng, 5) == 0 then style:blur(1 + random(rng, 6)) end
	if random(rng, 4) == 0 then style:z(random(rng, 9)) end
	if random(rng, 6) == 0 then style:bright(0.5 + random(rng, 10) / 10) end
	if random(rng, 6) == 0 then style:bar(8, 20, random(rng, 3) == 0 and "#55607700" or "#556077", random(rng, 3) * 12) end
	if random(rng, 4) == 0 then style:image(20 + random(rng, 3)) end

	local border = random(rng, 6)
	if border == 0 then style:border(2, "#ff0000") end

	if random(rng, 4) == 0 then
		style:shadow(random(rng, 5) - 2, random(rng, 5), random(rng, 9), "#000000")
	end

	if random(rng, 4) == 0 then
		style:offset(random(rng, 60) - 30, random(rng, 60) - 30)
	end

	local box = div():style(style)
	local kind = random(rng, 8)

	if kind == 0 then
		box:scroll(random(rng, 50))
		-- One that draws its own bar, from where it is told that is.
		if random(rng, 2) == 0 then
			box:canvas(function(canvas)
				canvas:rect(canvas.boxX + canvas.boxWidth - canvas.barWidth, canvas.barTop, canvas.barWidth, canvas.barThumb, "red")
			end)
		end
	elseif kind == 1 then
		box:canvas(function(canvas)
			canvas:rect(-3, 2, canvas.width, 9, "#ff8800", 3)
			canvas:rect(1.5, 0.25, 5, canvas.height + 4, { r = 0.2, g = 1, b = 0.4, a = 0.5 })
			canvas:rect(0, 0, 0, 5, "white")
			canvas:rect(4, 4, 30, 3, "red", 90):line(0, 0, 20, 9, 2, "blue"):rect(canvas.width, 1, 9, 9, "nothing")
		end)
	end

	local children = {}

	for at = 1, depth > 0 and random(rng, 4) or 0 do
		children[at] = randomBox(rng, depth - 1)
	end

	if random(rng, 2) == 0 then
		---@type Justify[]
		local ways = { "start", "center", "end" }
		local justify = assert(ways[1 + random(rng, 3)])

		children[#children + 1] = line("Some text\nof two lines " .. random(rng, 20),
			sty():w(40 + random(rng, 120)):justify(justify):fg("#e6e9f2"):blur(random(rng, 6) == 0 and 2 or 0))
	end

	return box:children(children)
end

test.it("every kind of box is drawn the same by the C walk", function()
	local harness = newHarness()
	local rng = { state = 0x5eed }

	for frame = 1, 60 do
		element.beginFrame()

		local tree = div():style(sty():column():wrel(1):hrel(1)):children(randomBox(rng, 4), randomBox(rng, 4))
		local root = harness.screen:fromElement(tree)

		harness.screen:solve(harness.state.width, harness.state.height)
		checkFrame(harness, root, "random tree " .. frame)
	end
end)

test.it("a screen deeper and fuller than the C walk has room for is drawn whole", function()
	local harness = newHarness()
	local value = ("abcdefgh"):rep(12)

	element.beginFrame()

	local tree = line(value, sty():w(600):h(14):fg("#ffffff"))

	-- A clip that is kept a hundred levels above what is cut by it, and text at every level.
	for level = 1, 150 do
		local box = div():style(sty():w(600 - level):h(390 - level):bg("#1b1e28"):radius(level == 100 and 30 or 0))

		if level == 100 then box:scroll(3) end
		tree = box:children(tree, line(value, sty():w(600):h(14):fg("#ffffff")))
	end

	local root = harness.screen:fromElement(tree)

	harness.screen:solve(harness.state.width, harness.state.height)
	checkFrame(harness, root, "deep tree")
end)

test.it("a space is no quad", function()
	local harness = newHarness()

	element.beginFrame()

	local root = harness.screen:fromElement(line("a b  c", sty():w(60):h(14):fg("#ffffff")))

	harness.screen:solve(harness.state.width, harness.state.height)
	checkFrame(harness, root, "spaced line")
	test.equal(harness.luaUI.batch.quads, 3)
end)

test.it("a plain colour is drawn in the run of the picture before it", function()
	local harness = newHarness()
	local plain, picture = sty():size(9, 9):bg("#ff0000"), sty():size(9, 9):image(20)

	element.beginFrame()

	local tree = div():style(sty():row():size(200, 20)):children(
		div():style(plain), div():style(picture), div():style(plain), div():style(picture),
		div():style(plain):children(div():style(sty():size(4, 4):bg("#00ff00"):radius(2))),
		div():style(sty():size(9, 9):image(21)), div():style(plain))
	local root = harness.screen:fromElement(tree)

	harness.screen:solve(harness.state.width, harness.state.height)
	checkFrame(harness, root, "colours and pictures")

	local batch = harness.luaUI.batch

	test.equal(batch.quads, 8)
	test.equal(batch.runCount, 2, "one run a picture, and none for the colours between them")
	test.equal(batch.runs[QuadBatch.RUN_FIRST], 0, "the colours before the first picture are in its run")
	test.equal(batch.runs[QuadBatch.RUN_TEXTURE], 20)
	test.equal(batch.runs[RUN_NUMBERS + QuadBatch.RUN_FIRST], 6)

	-- A caret that goes out takes its quad with it, and the runs only it was in.
	batch:truncate(6)
	test.equal(batch.runCount, 1)
	test.equal(batch.texture, 20, "what is written next joins the run that is left")
	batch:truncate(0)
	test.equal(batch.runCount, 1, "a batch always has the run its next plain colour is in")
end)

test.it("a canvas of more shapes than the batch has room for is drawn whole", function()
	local harness = newHarness()

	element.beginFrame()

	local canvas = div():style(sty():size(500, 300)):canvas(function(canvas)
		for at = 0, 2999 do canvas:rect(at % 600, at / 10, 2, 2, "#ff8800", at % 2) end
	end)
	local root = harness.screen:fromElement(div():style(sty():size(620, 390)):children(canvas,
		line("after it", sty():w(90):h(14):fg("#ffffff"))))

	harness.screen:solve(harness.state.width, harness.state.height)
	checkFrame(harness, root, "crowded canvas")
	test.equal(harness.luaUI.batch.quads, 3007)
end)

--- A walk of the frame a harness has laid out, by a ui and a context of its own.
---@param harness DrawWalkHarness
---@param ui wonderland.plugin.UI
---@param root number
---@return wonderland.plugin.Layout.Context
local function walkedBy(harness, ui, root)
	local ctx = { screen = harness.screen, root = root } --[[@as wonderland.plugin.Layout.Context]]

	ui:walk(harness.window, ctx)

	return ctx
end

test.it("canvases drawn again are drawn as a walk of the whole screen draws them", function()
	-- How many shapes each canvas draws, which is what moves the quads after it.
	local shapes = { 0, 3, 1 }
	local rng = { state = 0xca17a5 }

	---@param which number
	local function canvasOf(which)
		return div():style(sty():size(90, 40):bg("#222838")):canvas(function(canvas)
			for at = 1, assert(shapes[which]) do
				canvas:rect(at * 7 - 9, random(rng, 30), 5, 9, assert(COLORS[1 + at % #COLORS]), at % 3)
			end
			if shapes[which] == 4 then canvas:line(0, 0, 60, 30, 2, "blue") end
		end)
	end

	for _, native in ipairs({ false, true }) do
		local harness = newHarness()
		local ui = native and harness.nativeUI or harness.luaUI
		if ui == nil then return end
		local again = newHarness()
		local fresh = native and assert(again.nativeUI) or again.luaUI

		harness.state.focusName, again.state.focusName = "search", "search"
		element.beginFrame()

		local search = field("search", "typed")
		harness.state.fields.search, again.state.fields.search = search, search

		-- One canvas before anything has named a picture, one that has a picture, a cut and a canvas of
		-- its own under it, and one the pane it is in cuts.
		local tree = div():style(sty():column():size(600, 380)):children(canvasOf(1), line("between", sty():w(90):h(14):fg("#ffffff")), canvasOf(2):children(div():style(sty():size(9, 9):image(20)), canvasOf(3)), div():style(sty():size(60, 20)):scroll(5):children(canvasOf(2)), search, line("after\nthem all", sty():w(90):h(30):fg("#ffffff")))
		local root = harness.screen:fromElement(tree)

		harness.screen:solve(harness.state.width, harness.state.height)
		again.screen = harness.screen

		local ctx = walkedBy(harness, ui, root)

		for frame = 1, 40 do
			for which = 1, #shapes do
				if random(rng, 3) == 0 then shapes[which] = random(rng, 9) end
			end

			local seed = rng.state

			test.equal(ui:redrawCanvases(harness.window, ctx), true, "the walk's frame is still there")
			rng.state = seed
			local whole = walkedBy(again, fresh, root)

			checkBatch(ui.batch, fresh.batch, "frame " .. frame)
			test.equal(ctx.caretBase, whole.caretBase, "and the caret is still the last quad")
		end
	end
end)

test.it("the pictures of canvases drawn again are each drawn with their own", function()
	local rng = { state = 0x1a6e5 }
	local drawn = { 2, 0, 5 }
	local assets = {
		{ width = 12, height = 12, texture = 30, uv = { u0 = 0, v0 = 0, u1 = 1, v1 = 1 } },
		{ width = 12, height = 12, texture = 31, uv = { u0 = 0.25, v0 = 0.5, u1 = 0.5, v1 = 1 } },
		{ width = 12, height = 12, texture = 20, uv = { u0 = 0, v0 = 0, u1 = 1, v1 = 1 } },
	} --[[@as wonderland.Asset[] ]]
	local corner = { u0 = 0, v0 = 0, u1 = 0.5, v1 = 0.5 }

	---@param which number
	local function canvasOf(which)
		return div():style(sty():size(90, 40):bg("#222838")):canvas(function(canvas)
			for at = 1, assert(drawn[which]) do
				local kind = random(rng, 5)

				if kind < 3 then
					canvas:image(assert(assets[kind + 1]), at * 11 - 14, random(rng, 34), 12, 12,
						at % 2 == 0 and corner or nil, at % 3 == 0 and "#ff8800" or nil)
				elseif kind == 3 then
					canvas:rect(at * 7, 4, 5, 9, "#00ff00", at % 3)
				else
					canvas:line(0, 0, 60, 30, 2, "blue")
				end
			end
		end)
	end

	for _, native in ipairs({ false, true }) do
		local harness, again = newHarness(), newHarness()
		local ui = native and harness.nativeUI or harness.luaUI
		if ui == nil then return end
		local fresh = native and assert(again.nativeUI) or again.luaUI

		element.beginFrame()

		local tree = div():style(sty():column():size(600, 380)):children(canvasOf(1),
			line("between", sty():w(90):h(14):fg("#ffffff")),
			canvasOf(2):children(div():style(sty():size(9, 9):image(20)), canvasOf(3)),
			div():style(sty():size(60, 20)):scroll(5):children(canvasOf(1)),
			div():style(sty():size(9, 9):image(31)))
		local root = harness.screen:fromElement(tree)

		harness.screen:solve(harness.state.width, harness.state.height)
		again.screen = harness.screen

		local ctx = walkedBy(harness, ui, root)

		for frame = 1, 60 do
			-- Now and then none of them draws anything, which leaves no run of theirs behind.
			for which = 1, #drawn do
				drawn[which] = frame % 10 == 0 and 0 or random(rng, 9)
			end

			local seed = rng.state

			test.equal(ui:redrawCanvases(harness.window, ctx), true)
			rng.state = seed
			walkedBy(again, fresh, root)
			checkBatch(ui.batch, fresh.batch, "frame " .. frame)
		end
	end
end)

test.it("canvases are not drawn over a frame that is another one", function()
	local harness = newHarness()
	local ui, state = harness.luaUI, harness.state
	state.canvasMode = 1

	local ctx = walkedBy(harness, ui, buildFrame(harness))
	test.equal(ui:redrawCanvases(harness.window, ctx), true)

	state.width = state.width - 20
	test.equal(ui:redrawCanvases(harness.window, ctx), false, "the frame is another size")
	state.width = state.width + 20

	local other = walkedBy(harness, ui, assert(ctx.root))
	test.equal(ui:redrawCanvases(harness.window, ctx), false, "the batch holds another window's frame")
	test.equal(ui:redrawCanvases(harness.window, other), true)

	element.beginFrame()
	test.equal(ui:redrawCanvases(harness.window, other), false, "the elements were let go of")
end)

test.it("rectangles after a shape that made the batch grow are drawn", function()
	-- A line is written by Lua, which makes the room itself, and the rectangles after it by C: how
	-- many lines there are goes past each size the batch grows from, in a walk and in a frame drawn
	-- again.
	local lines = 0

	---@param canvas wonderland.Canvas
	local function shapes(canvas)
		canvas:rect(0, 0, 9, 9, "#ff8800")
		for at = 1, lines do canvas:line(0, at % 90, 40, at % 80 + 3, 2, "blue") end
		for at = 1, 6 do canvas:rect(at * 9, 20, 5, 5, "#00ff00", at % 2) end
	end

	local harness, again = newHarness(), newHarness()
	local ui = harness.nativeUI

	if ui == nil then
		return
	end

	element.beginFrame()

	local canvas = div():style(sty():size(200, 90))
	local root = harness.screen:fromElement(div():style(sty():column():size(300, 300)):children(
		canvas:canvas(shapes), div():style(sty():size(200, 90)):canvas(shapes)))

	harness.screen:solve(harness.state.width, harness.state.height)

	local ctx = walkedBy(harness, ui, root)

	for _, count in ipairs({ 0, 125, 260, 700, 3000, 20 }) do
		lines = count

		local whole = { screen = harness.screen, root = root } --[[@as wonderland.plugin.Layout.Context]]

		again.luaUI:walk(harness.window, whole)
		test.equal(ui:redrawCanvases(harness.window, ctx), true)
		checkBatch(ui.batch, again.luaUI.batch, count .. " lines drawn again")

		-- A batch of its own for the C walk each time, so that it is one that has to grow.
		local fresh = assert(newHarness().nativeUI)

		fresh:walk(harness.window, whole)
		checkBatch(fresh.batch, again.luaUI.batch, count .. " lines walked")
	end
end)
