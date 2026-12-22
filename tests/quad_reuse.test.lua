-- The walk's cached subtree quads against a walk that builds every quad: every frame builds one
-- screen and walks it twice, once with the cache and once without, and the instances and runs
-- the two batches hold must be byte for byte the same.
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
local Font = require("wonderland.font.font")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

local RUN_NUMBERS = QuadBatch.RUN_NUMBERS
local INSTANCE_SIZE = QuadBatch.INSTANCE_SIZE

---@class QuadReuseLine
---@field first number
---@field count number
---@field rtl number
---@field width number

---@class QuadReuseGlyph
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

---@class QuadReuseRun
---@field width number
---@field height number
---@field lineCount number
---@field lines table<number, QuadReuseLine>
---@field glyphs table<number, QuadReuseGlyph>?
---@field count number
---@field id number
---@field view wl_run_view?

--- The run as a font hands it out: its glyphs and lines in arrays of structs, and the view of both
--- the C walk reads.
---@param run QuadReuseRun
---@return QuadReuseRun
local function asFontRun(run)
	run.lines = ffi.new("wl_line[?]", run.lineCount, run.lines) --[[@as table<number, QuadReuseLine>]]

	if run.glyphs ~= nil then
		run.glyphs = ffi.new("wl_glyph[?]", run.count, run.glyphs) --[[@as table<number, QuadReuseGlyph>]]
	end

	run.view = ffi.new("wl_run_view", run.glyphs, run.lines, run.width, run.height, run.count, run.lineCount)

	return run
end

local nextRunId = 0
---@type table<string, QuadReuseRun>
local runCache = {}

--- A line measured by a fixed font: six pixels a glyph, fourteen a line, textures cycling so
--- runs change between texts, and no ink for a space.
---@param value string
---@param maxWidth number?
---@return QuadReuseRun
local function makeRun(value, maxWidth)
	local key = maxWidth == nil and value or (value .. "\1" .. tostring(maxWidth))
	local cached = runCache[key]

	if cached ~= nil then
		return cached
	end

	---@type table<number, QuadReuseLine>
	local lines = {}
	---@type table<number, QuadReuseGlyph>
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

	---@type QuadReuseRun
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

---@class QuadReuseFont
---@field getRun fun(self: unknown, value: string, maxWidth: number?): QuadReuseRun

---@class QuadReuseFontManager
---@field get fun(self: unknown, id: number): QuadReuseFont
---@field getDefault fun(self: unknown): QuadReuseFont

---@param _ unknown
---@param value string
---@param maxWidth number?
---@return QuadReuseRun
local function fontGetRun(_, value, maxWidth)
	return makeRun(value, maxWidth)
end

---@type QuadReuseFont
local fakeFont = {
	getRun = fontGetRun,
}

---@param _ unknown
---@param _ unknown
---@return QuadReuseFont
local function fontManagerGet(_, _)
	return fakeFont
end

---@return QuadReuseFont
local function fontManagerDefault()
	return fakeFont
end

---@type QuadReuseFontManager
local fakeFontManager = {
	get = fontManagerGet,
	getDefault = fontManagerDefault,
}

---@class QuadReuseState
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

---@class QuadReuseTarget
---@field screen wonderland.Layout.Screen
---@field cachedUI wonderland.plugin.UI
---@field freshUI wonderland.plugin.UI
---@field nativeUI wonderland.plugin.UI? # The C walk, where the library loaded
---@field window wonderland.RenderWindow

---@class QuadReuseHarness: QuadReuseTarget
---@field state QuadReuseState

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

---@param state QuadReuseState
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

---@param state QuadReuseState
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

---@return QuadReuseHarness
local function newHarness()
	---@type QuadReuseState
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

	local cachedUI = UIPlugin.new(layoutPlugin --[[@as wonderland.plugin.UI.Layout]],
		renderPlugin --[[@as wonderland.plugin.UI.Render]])
	local freshUI = UIPlugin.new(layoutPlugin --[[@as wonderland.plugin.UI.Layout]],
		renderPlugin --[[@as wonderland.plugin.UI.Render]])

	freshUI.quadCache.enabled = false
	cachedUI.native, freshUI.native = false, false

	local nativeUI = UIPlugin.new(layoutPlugin --[[@as wonderland.plugin.UI.Layout]],
		renderPlugin --[[@as wonderland.plugin.UI.Render]])

	---@type QuadReuseHarness
	local harness = {
		screen = layout.new(),
		cachedUI = cachedUI --[[@as wonderland.plugin.UI]],
		freshUI = freshUI --[[@as wonderland.plugin.UI]],
		nativeUI = nativeUI.native and nativeUI --[[@as wonderland.plugin.UI]] or nil,
		state = state,
		window = window --[[@as wonderland.RenderWindow]],
	}

	return harness
end

--- Builds the frame's element tree and one laid out screen for it.
---@param harness QuadReuseHarness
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
---@param fresh wonderland.QuadBatch
---@param label string
local function checkBatch(walked, fresh, label)
	test.equal(walked.quads, fresh.quads, label .. ": quad count")
	test.equal(walked.runCount, fresh.runCount, label .. ": run count")

	if walked.quads > 0 then
		local bytes = walked.quads * INSTANCE_SIZE
		test.equal(ffi.C.memcmp(walked.instances, fresh.instances, bytes), 0, label .. ": instance bytes")
	end

	if walked.runCount > 0 then
		local bytes = walked.runCount * RUN_NUMBERS * ffi.sizeof("uint32_t")
		test.equal(ffi.C.memcmp(walked.runs, fresh.runs, bytes), 0, label .. ": run bytes")
	end
end

--- Walks the same solved screen with and without reuse, and with the C walk.
---@param harness QuadReuseTarget
---@param root number
---@param label string
local function checkFrame(harness, root, label)
	local cachedCtx = { screen = harness.screen, root = root }
	local freshCtx = { screen = harness.screen, root = root }

	harness.cachedUI:walk(harness.window, cachedCtx --[[@as wonderland.plugin.Layout.Context]])
	harness.freshUI:walk(harness.window, freshCtx --[[@as wonderland.plugin.Layout.Context]])
	checkBatch(harness.cachedUI.batch, harness.freshUI.batch, label)

	local nativeUI = harness.nativeUI

	if nativeUI ~= nil then
		local nativeCtx = { screen = harness.screen, root = root }

		nativeUI:walk(harness.window, nativeCtx --[[@as wonderland.plugin.Layout.Context]])
		checkBatch(nativeUI.batch, harness.freshUI.batch, label .. " in C")
	end
end

local resourceTextStyle = sty():w(80):h(14):fg("#ffffff")
local resourceBoxStyle = sty():size(10, 10):bg("#334455")
local resourceImageStyle = sty():size(10, 10):image(20)
local resourceRootStyle = sty():column():w(100):h(100):bg("#12141c")

--- A line measured from varying glyphs: the texture and the part of it each glyph draws change
--- with the generation a font was released into, while the id can be handed out again.
---@param value string
---@param id number
---@param generation number
---@return QuadReuseRun
local function makeResourceRun(value, id, generation)
	---@type table<number, QuadReuseGlyph>
	local glyphs = {}
	local count = #value

	for at = 0, count - 1 do
		local byte = value:byte(at + 1) or 32

		glyphs[at] = {
			x = at * 6,
			y = 0,
			width = 5,
			height = 10,
			pen = at * 6,
			advance = 6,
			uv0 = (byte % 7) * 3000 + generation * 1000,
			uv1 = (byte % 7) * 3000 + generation * 1000 + 2999,
			texture = 10 + byte % 4 + generation * 100,
			cluster = at,
			own = 2,
		}
	end

	return asFontRun({
		width = count * 6,
		height = 14,
		lines = { [0] = { first = 0, count = count, rtl = 0, width = count * 6 } },
		lineCount = 1,
		glyphs = count > 0 and glyphs or nil,
		count = count,
		id = id,
	})
end

---@class QuadReuseResourceTextureManager
---@field generation number
---@field picture number
---@field size number
---@field releaseAndUpload fun(self: QuadReuseResourceTextureManager, size: number)

---@class QuadReuseResourceFont
---@field generation number
---@field getRun fun(self: QuadReuseResourceFont, value: string, maxWidth: number?): QuadReuseRun
---@field releaseAtlases fun(self: QuadReuseResourceFont)
---@field flush fun(self: QuadReuseResourceFont, frame: number?, unusedFor: number?): boolean

---@class QuadReuseResourceFontManager
---@field generation number
---@field get fun(self: QuadReuseResourceFontManager, id: number): QuadReuseResourceFont
---@field getDefault fun(self: QuadReuseResourceFontManager): QuadReuseResourceFont

---@class QuadReuseResourceHarness: QuadReuseTarget
---@field fontManager QuadReuseResourceFontManager
---@field font QuadReuseResourceFont
---@field textureManager QuadReuseResourceTextureManager

---@return QuadReuseResourceHarness
local function newResourceHarness()
	---@type QuadReuseResourceTextureManager
	local textureManager = {
		generation = 0,
		picture = 20,
		size = 64,
		releaseAndUpload = function(self, size)
			-- The slot keeps its number and becomes a different picture at another size.
			self.generation = self.generation + 1
			self.size = size
			self.picture = 20
		end,
	}

	local fontManager
	local font
	local cachedText, cachedRun, cachedMax = nil, nil, nil
	local nextId = 1
	local lastRunId = 0
	local used = false
	local lastUsed = 0

	---@param self QuadReuseResourceFont
	---@param value string
	---@param maxWidth number?
	---@return QuadReuseRun
	local function resourceGetRun(self, value, maxWidth)
		used = true

		if cachedRun ~= nil and cachedText == value and cachedMax == maxWidth then
			return cachedRun
		end

		local id = nextId

		nextId = nextId + 1
		lastRunId = id
		local run = makeResourceRun(value, id, self.generation)

		cachedText, cachedRun, cachedMax = value, run, maxWidth

		return run
	end

	---@param self QuadReuseResourceFont
	local function resourceRelease(self)
		self.generation = self.generation + 1

		local manager = assert(fontManager)

		manager.generation = manager.generation + 1
		textureManager.generation = textureManager.generation + 1
		cachedText, cachedRun, cachedMax = nil, nil, nil

		-- The id is handed out again, as a run measured after a release can be taken for the one
		-- before it.
		if lastRunId > 0 then
			nextId = lastRunId
		end
	end

	---@param self QuadReuseResourceFont
	---@param frame number?
	---@param unusedFor number?
	---@return boolean
	local function resourceFlush(self, frame, unusedFor)
		local released = false

		if frame ~= nil then
			if used then
				used = false
				lastUsed = frame
			elseif frame - lastUsed > assert(unusedFor) then
				self:releaseAtlases()
				lastUsed = frame
				released = true
			end
		end

		return released
	end

	font = {
		generation = 0,
		getRun = resourceGetRun,
		releaseAtlases = resourceRelease,
		flush = resourceFlush,
	}

	---@param _ unknown
	---@param _ unknown
	---@return QuadReuseResourceFont
	local function resourceManagerGet(_, _)
		return assert(font)
	end

	---@return QuadReuseResourceFont
	local function resourceManagerDefault()
		return assert(font)
	end

	fontManager = {
		generation = 0,
		get = resourceManagerGet,
		getDefault = resourceManagerDefault,
	}

	local layoutPlugin = {
		getCaret = function()
			return nil
		end,
	}

	local renderPlugin = {
		sharedResources = {
			fontManager = fontManager,
			textureManager = textureManager,
		},
		size = function() return 320, 200 end,
		setRenderData = function() end,
	}

	local window = {}
	local cachedUI = UIPlugin.new(layoutPlugin --[[@as wonderland.plugin.UI.Layout]],
		renderPlugin --[[@as wonderland.plugin.UI.Render]])
	local freshUI = UIPlugin.new(layoutPlugin --[[@as wonderland.plugin.UI.Layout]],
		renderPlugin --[[@as wonderland.plugin.UI.Render]])

	freshUI.quadCache.enabled = false
	cachedUI.native, freshUI.native = false, false

	local nativeUI = UIPlugin.new(layoutPlugin --[[@as wonderland.plugin.UI.Layout]],
		renderPlugin --[[@as wonderland.plugin.UI.Render]])

	---@type QuadReuseResourceHarness
	local harness = {
		screen = layout.new(),
		cachedUI = cachedUI --[[@as wonderland.plugin.UI]],
		freshUI = freshUI --[[@as wonderland.plugin.UI]],
		nativeUI = nativeUI.native and nativeUI --[[@as wonderland.plugin.UI]] or nil,
		window = window --[[@as wonderland.RenderWindow]],
		fontManager = fontManager,
		font = assert(font),
		textureManager = textureManager,
	}

	return harness
end

--- A small cacheable screen whose one line is the run handed in, so what changes between two
--- frames is the run's glyphs and not the bytes of any node.
---@param harness QuadReuseResourceHarness
---@param run QuadReuseRun
---@return number
local function buildResourceFrame(harness, run)
	element.beginFrame()

	local label = text("Label")

	label:style(resourceTextStyle)
	element.setRun(label, run)

	local children = { label }

	for _ = 1, 7 do
		children[#children + 1] = div():style(resourceBoxStyle)
	end

	children[#children + 1] = div():style(resourceImageStyle)

	local tree = div():style(resourceRootStyle):children(children)
	local root = harness.screen:fromElement(tree)

	harness.screen:solve(320, 200)

	return root
end

--- The one cached subtree root from the last frame walked.
---@param harness QuadReuseTarget
---@return wonderland.plugin.UI.QuadCache.Entry
local function lastEntry(harness)
	local cache = harness.cachedUI.quadCache

	for _, entry in ipairs(cache.entries) do
		if entry.state == 2 and entry.used == cache.frame then
			return entry
		end
	end

	error("no subtree was stored")
end

test.it("a font release that recycles run ids never reuses the old text quads", function()
	local harness = newResourceHarness()
	local first = harness.font:getRun("AAAA")

	for frame = 1, 2 do
		local root = buildResourceFrame(harness, first)

		checkFrame(harness, root, "before release " .. frame)
	end

	local old = lastEntry(harness)

	harness.font:releaseAtlases()

	local second = harness.font:getRun("BBBB")

	test.equal(second.id, first.id, "the release recycled the run id")

	local root = buildResourceFrame(harness, second)

	checkFrame(harness, root, "after release")
	test.equal(old.state, 0, "the cached subtree is not reused across a release")
end)

test.it("a font flushed after its unused frames never reuses the old text quads", function()
	local harness = newResourceHarness()
	local first = harness.font:getRun("AAAA")

	for frame = 1, 2 do
		local root = buildResourceFrame(harness, first)

		checkFrame(harness, root, "before flush " .. frame)
	end

	local old = lastEntry(harness)

	harness.font:flush(1, 5)
	harness.font:flush(7, 5)

	local second = harness.font:getRun("CCCC")

	test.equal(second.id, first.id, "the flush recycled the run id")

	local root = buildResourceFrame(harness, second)

	checkFrame(harness, root, "after flush")
	test.equal(old.state, 0, "the cached subtree is not reused across an idle flush")
end)

test.it("a texture slot released and reused is not taken from the old cache", function()
	local harness = newResourceHarness()
	local run = harness.font:getRun("AAAA")
	local root = buildResourceFrame(harness, run)

	for frame = 1, 2 do
		root = buildResourceFrame(harness, run)
		checkFrame(harness, root, "before slot reuse " .. frame)
	end

	local old = lastEntry(harness)

	harness.textureManager:releaseAndUpload(128)

	root = buildResourceFrame(harness, run)
	checkFrame(harness, root, "after slot reuse")
	test.equal(old.state, 0, "the cached subtree is not reused across a texture slot release")
end)

test.it("releasing or flushing a font advances the atlas generation", function()
	local before = Font.atlasGeneration()
	local face = {
		metrics = function()
			return 12, -4, 0
		end,
	}
	local primary = {
		face = face,
		pixelHeight = 16,
		ascent = 12,
		descent = -4,
		lineHeight = 16,
		pictures = nil,
		baseSize = 64,
		sheets = {},
		release = function() end,
	}
	local font = Font.new(primary --[[@as wonderland.font.Atlas]], {
		spec = { pixelHeight = 16 },
		load = function(_, _)
			return nil
		end,
	})

	font.runCount = 1
	font:releaseAtlases()
	test.equal(Font.atlasGeneration(), before + 1, "a direct release advances the generation")

	font.runCount = 1
	font.used = true
	font:flush(1, 5)
	font:flush(7, 5)
	test.equal(Font.atlasGeneration(), before + 2, "a flush that releases advances it too")
end)

---@class QuadReuseRandom
---@field state number

---@param rng QuadReuseRandom
---@param limit number
---@return number
local function random(rng, limit)
	rng.state = (rng.state * 1103515245 + 12345) % 2147483648

	return math.floor(rng.state / 2147483648 * limit)
end

---@param state QuadReuseState
---@param rng QuadReuseRandom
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

test.it("reused quads match a fresh walk across a seeded random sequence", function()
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

test.it("a subtree behind one that grew still hits its content", function()
	local harness = newHarness()
	local state = harness.state
	state.extraFixed = false

	for frame = 1, 3 do
		local root = buildFrame(harness)
		checkFrame(harness, root, "steady frame " .. frame)
	end

	local cache = harness.cachedUI.quadCache
	local before = {}

	for index, entry in ipairs(cache.entries) do
		if entry.state == 2 and entry.used == cache.frame then
			before[index] = entry
		end
	end

	test.truthy(next(before) ~= nil, "some subtrees were stored")

	state.extraFixed = true
	local root = buildFrame(harness)
	checkFrame(harness, root, "after growth")

	local reused = 0

	for _, entry in pairs(before) do
		if entry.state == 2 and entry.used == cache.frame then
			reused = reused + 1
		end
	end

	test.truthy(reused > 0, "a subtree shifted by an earlier one reuses its quads")
end)

test.it("a canvas changing every frame is never taken from the cache", function()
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

test.it("inherited brightness, clip, z and the caret all change what is reused", function()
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
---@param rng QuadReuseRandom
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
	if random(rng, 6) == 0 then style:bar(8, 20, "#556077") end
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
	elseif kind == 1 then
		box:canvas(function(canvas) canvas:rect(-3, 2, canvas.width, 9, "#ff8800", 3) end)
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
	test.equal(harness.freshUI.batch.quads, 3)
end)
