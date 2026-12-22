-- Memoized subtrees are the elements of the frame before when the key and version say they
-- are: what a restore puts in the arena must be what a fresh build would have put there,
-- field for field, and what the layout makes of it must be the same bytes.
local test = require("lde-test")
local ffi = require("ffi")
local jit = require("jit")
local layout = require("wonderland.layout")
local wonderland = require("wonderland")
local element = require("wonderland.element")

local div, sty = wonderland.div, wonderland.sty
local memo = wonderland.memo

-- A hit in check mode runs the builder once more to compare with what was restored.
local CHECK_MODE = os.getenv("WL_MEMO_CHECK") == "1"

local NODE_SIZE = assert(ffi.sizeof("wl_node"))
local RECORD_SIZE = assert(ffi.sizeof("wl_record"))
local BAR_SIZE = assert(ffi.sizeof("wl_bar"))
local INDEX_SIZE = assert(ffi.sizeof("uint32_t"))

local ROOT_STYLE = sty():column():size(400, 300)
local ROW_STYLE = sty():row():gap(2)
local COL_STYLE = sty():column():size(120, 80)
local FIXED_STYLE = sty():size(20, 10)
local TEXT_STYLE = sty():size(40, 12)
local SCROLL_STYLE = sty():column():size(100, 60):bar(6, 10, "#334455")
local SLIDER_STYLE = sty():row():size(80, 20)
local NUB_STYLE = sty():size(8, 10)

---@class MemoTestNode
---@field index number
---@field childFirst number
---@field childLast number
---@field childCount number
---@field nextSibling number
---@field baseStyle number
---@field hoverStyle number
---@field activeStyle number
---@field focusStyle number
---@field text string?
---@field name string?
---@field inputValue string?
---@field run number
---@field valueRun number
---@field flags number
---@field scrollOffset number
---@field maxLines number
---@field sliderValue number
---@field min number
---@field max number
---@field resizeEdge number
---@field resizeGrab number
---@field fontId number
---@field handlers table<string, unknown>
---@field hasData boolean
---@field data unknown
---@field children MemoTestNode[]

---@param bytes ffi.ptr<unknown>
---@param length number
---@return string
local function copyBytes(bytes, length)
	if length == 0 then
		return ""
	end

	return ffi.string(ffi.cast("const uint8_t *", bytes), length)
end

---@class MemoTestLayout
---@field count number
---@field nodes string
---@field records string
---@field bars string
---@field childIndices string
---@field runs table<number, number>

---@param root wonderland.Element
---@return MemoTestLayout
local function solveSnapshot(root)
	local screen = layout.new()
	screen:fromElement(root)
	screen:solve(400, 300)

	local runs = {}
	for at, run in pairs(screen.runs) do
		runs[at] = run.id
	end

	return {
		count = screen.count,
		nodes = copyBytes(screen.nodes, screen.count * NODE_SIZE),
		records = copyBytes(screen.records, screen.count * RECORD_SIZE),
		bars = copyBytes(screen.bars, screen.count * BAR_SIZE),
		childIndices = copyBytes(screen.childIndices, screen.childCount * INDEX_SIZE),
		runs = runs,
	}
end

---@param handle number
---@return unknown
local function callbackValue(handle)
	if handle == 0 then
		return nil
	end

	local handler = element.handlers[handle]
	if handler ~= nil then
		return "<function>"
	end

	return element.messages[handle]
end

---@param handle number
---@return unknown
local function dataValue(handle)
	if handle == 0 then
		return nil
	end

	return element.data[handle]
end

---@param item wonderland.Element
---@return MemoTestNode
local function snapshotNode(item)
	local node = {
		index = item.index,
		childFirst = item.childFirst,
		childLast = item.childLast,
		childCount = item.childCount,
		nextSibling = item.nextSibling,
		baseStyle = item.baseStyle,
		hoverStyle = item.hoverStyle,
		activeStyle = item.activeStyle,
		focusStyle = item.focusStyle,
		text = item.text ~= 0 and element.strings[item.text] or nil,
		name = item.name ~= 0 and element.strings[item.name] or nil,
		inputValue = item.inputValue ~= 0 and element.strings[item.inputValue] or nil,
		run = item.run,
		valueRun = item.valueRun,
		flags = item.flags,
		scrollOffset = item.scrollOffset,
		maxLines = item.maxLines,
		sliderValue = item.sliderValue,
		min = item.min,
		max = item.max,
		resizeEdge = item.resizeEdge,
		resizeGrab = item.resizeGrab,
		fontId = item.fontId,
		handlers = {
			onclick = callbackValue(item.onclick),
			onmousemove = callbackValue(item.onmousemove),
			onmousedown = callbackValue(item.onmousedown),
			onmouseup = callbackValue(item.onmouseup),
			ondblclick = callbackValue(item.ondblclick),
			oninput = callbackValue(item.oninput),
			onsubmit = callbackValue(item.onsubmit),
			onchange = callbackValue(item.onchange),
			onpress = callbackValue(item.onpress),
			onpressend = callbackValue(item.onpressend),
			onscroll = callbackValue(item.onscroll),
			oncontextmenu = callbackValue(item.oncontextmenu),
			ondrop = callbackValue(item.ondrop),
			oncanvas = callbackValue(item.oncanvas),
		},
		hasData = item.userdata ~= 0,
		data = dataValue(item.userdata),
		children = {},
	}

	local child = item.childFirst
	local at = 1
	while child ~= 0 do
		local childElement = element.at(child)
		node.children[at] = snapshotNode(childElement)
		at = at + 1
		child = childElement.nextSibling
	end

	return node
end

---@type wonderland.font.Run[]
local FAKE_RUNS = {
	{ width = 40, height = 12, lines = nil, lineCount = 1, glyphs = nil, count = 0, id = 1 },
	{ width = 55, height = 15, lines = nil, lineCount = 2, glyphs = nil, count = 0, id = 2 },
}

---@param root wonderland.Element
local function measureFakeRuns(root)
	---@type wonderland.Element[]
	local stack = { root }
	local top = 1

	while top > 0 do
		local item = stack[top]
		if item == nil then error("the fake measure lost an element") end
		top = top - 1

		local text = item.text ~= 0 and element.strings[item.text] or nil
		if text ~= nil then
			element.setRun(item, assert(FAKE_RUNS[(#text % 2) + 1]))
		end

		local sibling = item.nextSibling
		if sibling ~= 0 then
			top = top + 1
			stack[top] = element.at(sibling)
		end

		local child = item.childFirst
		if child ~= 0 then
			top = top + 1
			stack[top] = element.at(child)
		end
	end
end

---@class MemoTestState
---@field leading number
---@field outerVersion number
---@field innerVersion number
---@field leafVersion number
---@field outerName string
---@field label string
---@field innerName string
---@field innerLabel string
---@field innerNumber number
---@field leafName string
---@field leafNumber number
---@field scroll number
---@field slider number
---@field message unknown
---@field handlerSeed number
---@field innerHandlerSeed number
---@field innerData unknown

local LEADING = { 2, 25, 4, 13, 500, 495, 3, 0, 260, 505 }
local OUTER_VERSION = { 1, 2, 3, 4, 4, 4, 5, 6, 6, 6 }
local INNER_VERSION = { 1, 1, 2, 2, 2, 2, 3, 3, 3, 3 }
local LEAF_VERSION = { 1, 1, 1, 2, 2, 2, 2, 3, 3, 3 }

---@param version number
---@param salt number
---@return number
local function mix(version, salt)
	return (version * 7919 + salt * 104729) % 997
end

---@param at number
---@return MemoTestState
local function stateAt(at)
	local outerVersion = assert(OUTER_VERSION[at])
	local innerVersion = assert(INNER_VERSION[at])
	local leafVersion = assert(LEAF_VERSION[at])

	return {
		leading = assert(LEADING[at]),
		outerVersion = outerVersion,
		innerVersion = innerVersion,
		leafVersion = leafVersion,
		outerName = "outer-" .. outerVersion .. "-" .. mix(outerVersion, 1),
		label = "label " .. outerVersion .. " " .. mix(outerVersion, 2),
		innerName = "inner-" .. innerVersion .. "-" .. mix(innerVersion, 3),
		innerLabel = "inner label " .. innerVersion .. " " .. mix(innerVersion, 4),
		innerNumber = innerVersion + (mix(innerVersion, 5) % 9) / 8,
		leafName = "leaf-" .. leafVersion .. "-" .. mix(leafVersion, 6),
		leafNumber = leafVersion * 3 + (mix(leafVersion, 7) % 5) / 4,
		scroll = (mix(outerVersion, 8) % 5) * 11.5,
		slider = (mix(outerVersion, 9) % 11) / 8 - 0.5,
		message = { type = "context", seed = mix(outerVersion, 10) },
		handlerSeed = mix(outerVersion, 11),
		innerHandlerSeed = mix(innerVersion, 12),
		innerData = { tag = "data", seed = mix(innerVersion, 13) },
	}
end

---@param state MemoTestState
---@return wonderland.Element
local function buildInner(state)
	return div():style(COL_STYLE):named(state.innerName):children(
		div():style(TEXT_STYLE):children(state.innerLabel),
		div():style(FIXED_STYLE):data(state.innerData)
			:onClick({ type = "click", seed = state.innerHandlerSeed })
			:onMouseDown(function()
				return state.innerNumber
			end):onScroll(function(by)
				return { type = "scroll", by = by, seed = state.innerHandlerSeed }
			end)
	)
end

---@param state MemoTestState
---@return wonderland.Element
local function buildLeaf(state)
	return div():style(ROW_STYLE):named(state.leafName):children(
		div():style(TEXT_STYLE):children("leaf " .. state.leafNumber),
		div():style(FIXED_STYLE):onDoubleClick(state.leafNumber):onDrop(function()
			return { drop = true, seed = state.leafNumber }
		end):data(nil)
	)
end

---@class MemoTestKeys
---@field outer string
---@field inner string
---@field leaf string

---@param state MemoTestState
---@param keys MemoTestKeys
---@param useMemo boolean
---@return wonderland.Element
local function buildOuter(state, keys, useMemo)
	local inner
	local leaf

	if useMemo then
		inner = memo(keys.inner, state.innerVersion, function()
			return buildInner(state)
		end)
		leaf = memo(keys.leaf, state.leafVersion, function()
			return buildLeaf(state)
		end)
	else
		inner = buildInner(state)
		leaf = buildLeaf(state)
	end

	return div():style(COL_STYLE):named(state.outerName):children(
		div():style(TEXT_STYLE):children(state.label),
		inner,
		div():style(SCROLL_STYLE):scroll(state.scroll):onScroll(function(by)
			return { type = "page", by = by, seed = state.handlerSeed }
		end):children(div():style(FIXED_STYLE):children(state.label)),
		leaf,
		div():style(SLIDER_STYLE):slider({
			value = state.slider,
			min = -1,
			max = 2,
			onchange = function(value)
				return { type = "slide", value = value, seed = state.handlerSeed }
			end,
		}):children(div():style(NUB_STYLE):thumb()),
		div():style(FIXED_STYLE):canvas(function() end):onContextMenu(state.message):onPress(function() end)
	)
end

---@param state MemoTestState
---@param keys MemoTestKeys
---@param useMemo boolean
---@return wonderland.Element
local function buildFrame(state, keys, useMemo)
	local root = div():style(ROOT_STYLE)
	local children = {}
	local count = 0

	for index = 1, state.leading do
		children[count + 1] = div():style(FIXED_STYLE):named("lead-" .. index)
		count = count + 1
	end

	local outer
	if useMemo then
		outer = memo(keys.outer, state.outerVersion, function()
			return buildOuter(state, keys, true)
		end)
	else
		outer = buildOuter(state, keys, false)
	end

	children[count + 1] = outer
	children[count + 2] = div():style(FIXED_STYLE):named("trail")

	return root:children(children)
end

---@class MemoTestFrameSnapshot
---@field count number
---@field semantic MemoTestNode
---@field layout MemoTestLayout

---@param keys MemoTestKeys
---@param state MemoTestState
---@param useMemo boolean
---@return MemoTestFrameSnapshot
local function snapshotFrame(keys, state, useMemo)
	element.beginFrame()
	local root = buildFrame(state, keys, useMemo)
	measureFakeRuns(root)

	return {
		count = element.count(),
		semantic = snapshotNode(root),
		layout = solveSnapshot(root),
	}
end

---@param prefix string
local function runRandomized(prefix)
	---@type MemoTestKeys
	local keys = {
		outer = prefix .. "-outer",
		inner = prefix .. "-inner",
		leaf = prefix .. "-leaf",
	}

	local frameCount = #LEADING
	local memoSnapshots = {}
	for at = 1, frameCount do
		memoSnapshots[at] = snapshotFrame(keys, stateAt(at), true)
	end

	-- The fresh build runs after the memo one is done with the cache, and builds the same
	-- shapes every frame so the element indices and layout bytes are the same.
	for at = 1, frameCount do
		local fresh = snapshotFrame(keys, stateAt(at), false)
		test.deepEqual(memoSnapshots[at], fresh, prefix .. ": frame " .. at)
	end
end

test.it("restores the same without the C library", function()
	local restore = element.restore
	element.restore = nil
	local ok, message = pcall(runRandomized, "lua")
	element.restore = restore
	if not ok then error(message, 0) end
end)

test.it("restores randomized subtrees exactly like a fresh build", function()
	runRandomized("jit-on")

	local wasOn = jit.status()
	if wasOn then
		jit.off()
		local ok, err = pcall(runRandomized, "jit-off")
		jit.on()

		if not ok then
			error(err, 0)
		end
	end
end)

test.it("rebuilds on a version change and fires the new handler", function()
	local calls = 0
	local version = 1
	local leading = 1
	local fired = nil

	---@return wonderland.Element
	local function frame()
		element.beginFrame()

		local root = div():style(ROOT_STYLE)
		for _ = 1, leading do
			root:children(div():style(FIXED_STYLE):named("lead"))
		end

		local built = memo("action", version, function()
			calls = calls + 1
			local current = version

			return div():style(FIXED_STYLE):named("name-" .. current):onClick(function()
				fired = "v" .. current
				return "v" .. current
			end)
		end)

		root:children(built)

		return root
	end

	local root = frame()
	local restored = element.at(3)
	test.equal(calls, 1, "the first frame builds the subtree")
	test.equal(element.nameOf(restored), "name-1")
	test.equal(assert(element.handlers[restored.onclick])(), "v1", "the first handler fires")
	test.equal(fired, "v1")

	leading = 3
	root = frame()
	restored = element.at(5)
	test.equal(calls, CHECK_MODE and 2 or 1, "the same version restores the subtree")
	test.equal(restored.index, 5, "at the shifted slot")
	test.equal(element.nameOf(restored), "name-1", "with its strings rebound")
	test.equal(assert(element.handlers[restored.onclick])(), "v1", "and its handler rebound")
	restored:named("still current")

	version = 2
	leading = 0
	root = frame()
	restored = element.at(2)
	test.equal(calls, CHECK_MODE and 3 or 2, "a new version reruns the builder")
	test.equal(element.nameOf(restored), "name-2")
	test.equal(assert(element.handlers[restored.onclick])(), "v2", "and the new handler fires")
	test.equal(fired, "v2")
end)

test.it("does not cache a subtree with a text input", function()
	local calls = 0
	local value = "one"

	local function frame()
		element.beginFrame()

		return div():style(ROOT_STYLE):children(
			memo("field", 1, function()
				calls = calls + 1

				return div():style(FIXED_STYLE):children(
					div():style(FIXED_STYLE):input({
						name = "field",
						value = value,
						oninput = function()
							return value
						end,
					})
				)
			end)
		)
	end

	local root = frame()
	test.equal(calls, 1)
	test.equal(element.inputOf(element.at(3)), "one")

	root = frame()
	test.equal(calls, 2, "a field is built again even with the same version")
	test.equal(element.inputOf(element.at(3)), "one")

	value = "two"
	root = frame()
	test.equal(calls, 3)
	test.equal(element.inputOf(element.at(3)), "two", "and reads what the app holds now")
end)

test.it("does not cache a subtree that attached an element made outside the builder", function()
	local calls = 0

	local function frame()
		element.beginFrame()
		local outside = div():style(FIXED_STYLE):named("outside")

		return div():style(ROOT_STYLE):children(
			memo("borrowed", 1, function()
				calls = calls + 1

				return div():style(FIXED_STYLE):children(outside)
			end)
		)
	end

	frame()
	frame()
	test.equal(calls, 2, "an outside element makes the subtree uncacheable")
end)

test.it("does not cache a subtree that used a handle made outside the builder", function()
	local calls = 0

	local function frame()
		element.beginFrame()
		local outside = div():style(FIXED_STYLE):named("outside")

		return div():style(ROOT_STYLE):children(
			memo("borrowed-handle", 1, function()
				calls = calls + 1
				local built = div():style(FIXED_STYLE)
				built.name = outside.name

				return built
			end)
		)
	end

	frame()
	frame()
	test.equal(calls, 2, "a handle from outside the new range makes the subtree uncacheable")
end)

test.it("evicts a key that is not used for a frame", function()
	local callsA, callsB = 0, 0

	---@param key "a" | "b"
	---@return wonderland.Element
	local function frame(key)
		element.beginFrame()

		return div():style(ROOT_STYLE):children(
			memo(key, 1, function()
				if key == "a" then
					callsA = callsA + 1
				else
					callsB = callsB + 1
				end

				return div():style(FIXED_STYLE):named(key)
			end)
		)
	end

	frame("a")
	frame("a")
	test.equal(callsA, CHECK_MODE and 2 or 1, "the same key hits")

	frame("b")
	frame("b")
	test.equal(callsB, CHECK_MODE and 2 or 1, "another key hits too")

	frame("a")
	test.equal(callsA, CHECK_MODE and 3 or 2, "a key that sat out a frame is built again")
end)

test.it("still refuses an element kept from an earlier frame", function()
	element.beginFrame()
	for _ = 1, 9 do
		div():style(FIXED_STYLE)
	end

	local kept = div():style(FIXED_STYLE):named("kept")
	test.equal(kept.index, 10)

	element.beginFrame()
	local root = div():style(ROOT_STYLE):children(
		memo("current", 1, function()
			return div():style(FIXED_STYLE):named("current")
		end)
	)

	local ok, err = pcall(function()
		root:children(kept)
	end)
	test.falsy(ok, "an element of an earlier frame cannot be linked again")
	test.truthy(tostring(err):find("earlier frame") ~= nil, "and says so")

	local restored = element.at(2)
	restored:named("restored is current")

	element.beginFrame()
	root = div():style(ROOT_STYLE):children(
		memo("current", 1, function()
			return div():style(FIXED_STYLE):named("current")
		end)
	)
	local hit = element.at(2)
	test.equal(element.nameOf(hit), "current")
	hit:named("restored after hit")
end)

test.it("leaves runs to be measured again after a restore", function()
	local calls = 0

	local function frame()
		element.beginFrame()

		return div():style(ROOT_STYLE):children(
			memo("text", 1, function()
				calls = calls + 1

				return div():style(FIXED_STYLE):children(div():style(TEXT_STYLE):children("hello"))
			end)
		)
	end

	local root = frame()
	local textElement = element.at(3)
	element.setRun(textElement, assert(FAKE_RUNS[1]))

	root = frame()
	test.equal(calls, CHECK_MODE and 2 or 1, "the text subtree is restored")
	textElement = element.at(3)
	test.equal(textElement.run, 0, "a restored line has no run from the frame before")
	test.equal(textElement.valueRun, 0)
	element.setRun(textElement, assert(FAKE_RUNS[2]))
	textElement = element.at(3)
	test.equal(textElement.run, 1)
	test.equal(element.runOf(textElement), FAKE_RUNS[2])
end)

local isWindows = package.config:sub(1, 1) == "\\"

test.skipIf(isWindows)("check mode catches a stale version", function()
	local script = os.tmpname() .. ".lua"
	local output = os.tmpname()

	local file = assert(io.open(script, "w"))
	file:write([[
local wonderland = require("wonderland")
local element = require("wonderland.element")
local div, sty = wonderland.div, wonderland.sty
local style = sty():size(10, 10)
local label = "one"
local function frame()
	element.beginFrame()
	return div():style(style):children(wonderland.memo("box", 1, function()
		return div():style(style):children(label)
	end))
end
frame()
frame()
print("valid hit ok")
label = "two"
local ok, err = pcall(frame)
print("stale", tostring(ok), tostring(err))
]])
	file:close()

	---@type boolean|integer
	local ok = os.execute('WL_MEMO_CHECK=1 lde run "' .. script .. '" > "' .. output .. '" 2>&1')
	local read = assert(io.open(output, "r"))
	local text = read:read("*a")
	read:close()
	os.remove(script)
	os.remove(output)

	test.truthy(ok == true or ok == 0, "the check process ran: " .. text)
	test.includes(text, "valid hit ok", "an unchanged hit passes the check")
	test.includes(text, "stale\tfalse", "a stale hit fails the check")
	test.includes(text, "memo(box)", "naming the key")
	test.includes(text, "text", "and the first differing field")
end)
