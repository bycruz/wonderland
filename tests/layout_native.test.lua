-- The C layout build and solve against the Lua ones: every tree is built and solved both
-- ways and the nodes, records, child indices, bars and runs mapping must come out
-- byte-for-byte identical.
local test = require("lde-test")
local layout = require("wonderland.layout")
local wonderland = require("wonderland")
local wonderlandElement = require("wonderland.element")
local ffi = require("ffi")
local bit = require("bit")
local LayoutPlugin = require("wonderland.plugin.layout")
local TextPlugin = require("wonderland.plugin.text")

local okNative, nativeModule = pcall(require, "wonderland-native")
local nativeAvailable = okNative and type(nativeModule) == "table" and nativeModule.available == true
	and type(nativeModule.verify) == "function" and type(nativeModule.bind) == "function"

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

local NODE_SIZE = assert(ffi.sizeof("wl_node"))
local RECORD_SIZE = assert(ffi.sizeof("wl_record"))
local BAR_SIZE = assert(ffi.sizeof("wl_bar"))
local INDEX_SIZE = assert(ffi.sizeof("uint32_t"))

---@param left wonderland.Layout.Screen
---@param right wonderland.Layout.Screen
---@param name string
local function checkRuns(left, right, name)
	local leftRuns, rightRuns = left.runs, right.runs

	for at, run in pairs(leftRuns) do
		test.equal(rightRuns[at], run, name .. ": run at node " .. at)
	end

	for at, run in pairs(rightRuns) do
		test.equal(leftRuns[at], run, name .. ": extra run at node " .. at)
	end
end

--- Solves the same element tree with both implementations and compares everything they
--- wrote and mapped.
---@param name string
---@param element wonderland.Element
---@param width number
---@param height number
local function equivalent(name, element, width, height)
	local buildNative = assert(layout.buildNative, "the native build must be loaded for the equivalence test")
	local solveNative = assert(layout.solveNative, "the native solve must be loaded for the equivalence test")
	local lua = layout.new()
	local counted = layout.new()

	local luaRoot = layout.buildLua(lua, element)
	local nativeRoot = buildNative(counted, element)

	test.equal(luaRoot, nativeRoot, name .. ": root")
	test.equal(lua.count, counted.count, name .. ": node count")
	test.equal(lua.childCount, counted.childCount, name .. ": child index count")
	test.equal(lua.root, counted.root, name .. ": screen root")

	if lua.count > 0 then
		test.equal(ffi.C.memcmp(lua.nodes, counted.nodes, lua.count * NODE_SIZE), 0, name .. ": node bytes")
		test.equal(ffi.C.memcmp(lua.records, counted.records, lua.count * RECORD_SIZE), 0, name .. ": record bytes")
		test.equal(ffi.C.memcmp(lua.bars, counted.bars, lua.count * BAR_SIZE), 0, name .. ": bar bytes")
	end

	if lua.childCount > 0 then
		test.equal(ffi.C.memcmp(lua.childIndices, counted.childIndices, lua.childCount * INDEX_SIZE), 0,
			name .. ": child index bytes")
	end

	checkRuns(lua, counted, name .. " built")

	layout.solveLua(lua, lua.root, width, height)
	solveNative(counted, counted.root, width, height)

	if lua.count > 0 then
		test.equal(ffi.C.memcmp(lua.nodes, counted.nodes, lua.count * NODE_SIZE), 0, name .. ": solved node bytes")
		test.equal(ffi.C.memcmp(lua.bars, counted.bars, lua.count * BAR_SIZE), 0, name .. ": solved bar bytes")
	end

	checkRuns(lua, counted, name .. " solved")
end

test.skipIf(not nativeAvailable)("a mismatched struct offset refuses the library and falls back", function()
	local native = require("wonderland-native")
	test.truthy(layout.buildNative ~= nil, "the loaded library is the build wonderland uses")
	test.truthy(layout.solveNative ~= nil, "and the solve wonderland uses")

	local offsets = assert(native.offsets)
	test.truthy(native.verify(offsets), "the loaded library agrees with the cdef")

	for _, name in ipairs({ "wl_node.x", "wl_node.styleFlags", "wl_style.barWidth", "wl_style.fontSize",
		"wl_element.maxLines", "wl_element.nextSibling", "wl_record.runId", "wl_record.scroll",
		"wl_bar.max", "wl_bar.width", "wl_run_info.height", "wl_walk.top",
		"wl_solver_level.aux" }) do
		local value = offsets[name]
		test.truthy(value ~= nil, "the library reports " .. name)

		local wrong = {}
		for field, offset in pairs(offsets) do
			wrong[field] = offset
		end
		wrong[name] = assert(value) + 1

		local ok, err = native.verify(wrong)
		test.falsy(ok, "a shifted " .. name .. " is refused")
		test.includes(assert(err), name)

		local api, bindError = native.bind(wrong)
		test.equal(api, nil, "a refused layout does not publish build or solve for " .. name)
		test.includes(assert(bindError), name)
	end
end)

test.skipIf(not nativeAvailable)("fixed, relative, auto and mixed sizes solve the same", function()
	for _, rootDirection in ipairs({ "row", "column" }) do
		for _, justify in ipairs({ "start", "center", "end", "space-between", "space-around" }) do
			for _, align in ipairs({ "start", "center", "end" }) do
				local row = rootDirection == "row"
				local baked = sty():size(600, 420):gap(7):pad(11, 3, 5, 13):margin(2, 4, 6, 8)
					:border(2, "#334455"):justify(justify):align(align)
				if row then baked:row() else baked:column() end
				local tree = div():style(baked):children(
					div():style(sty():w(120):h(40):bg("#112233")),
					div():style(sty():wrel(0.5):hrel(0.25):margin(3, 5, 7, 9)),
					div():style(sty():w("auto"):h("auto"):pad(4, 6):border(3, "#885522")),
					div():style(sty():size(0.3333333333, 17.25):offset(7, -3)),
					div():style(sty():w("auto"):h(23):margin(1, 2, 3, 4)),
					div():style(sty():wrel(0.125):h("auto"):gap(9)):children(
						div():style(sty():wrel(0.75)),
						div():style(sty():w("auto"):hrel(0.5))
					)
				)

				equivalent("mixed " .. rootDirection .. " " .. justify .. " " .. align, tree, 600, 420)
				equivalent("odd window " .. rootDirection, tree, 401.5, 299.25)
			end
		end
	end
end)

test.skipIf(not nativeAvailable)("positioned and invisible nodes leave the same boxes", function()
	local offsetBoth = div():style(sty():size(80, 30):offset(12.5, -7.25))
	local reversed = div():style({ position = "relative", right = 21.5, bottom = 9, width = 44.25, height = 18 })

	local hidden = div():style(sty():hidden()):children(
		div():style(sty():w(10):h(10)):children(div():style(sty():size(5, 5)))
	)

	local root = div():style(sty():row():size(400, 300):pad(10, 20):gap(5)):children(
		offsetBoth,
		reversed,
		div():style(sty():w(60):h("auto")),
		hidden,
		div():style(sty():hidden():size(30, 30)),
		div():style(sty():column():w(90):h(120)):children(
			div():style(sty():size(15, 15):offset(-5, 8)),
			div():style({ position = "relative", left = 9, top = 12, width = 33, height = 7 })
		)
	)

	equivalent("positioned and hidden", root, 400, 300)
end)

test.skipIf(not nativeAvailable)("scrolling boxes clamp offsets and report the same bars", function()
	for _, offset in ipairs({ -50, 0, 25, 120, 1000, 37.5 }) do
		for _, column in ipairs({ false, true }) do
			local boxStyle = sty():w(180):h(100):pad(4, 6, 3, 7):bar(8, 20, "#445566")
			if column then boxStyle:column() else boxStyle:row() end

			local content = sty():w(90):h(90):margin(2, 3, 4, 5)
			if column then content:size(80, 90) else content:size(90, 70) end

			local box = div():style(boxStyle):scroll(offset):children(
				div():style(content),
				div():style(content),
				div():style(content),
				div():style(sty():size(40, 50)):children(div():style(sty():size(20, 20)))
			)

			local root = div():style(sty():size(300, 200):gap(9)):children(box,
				div():style(sty():size(50, 50)):clip():children(div():style(sty():size(100, 100))))

			equivalent("scroll " .. tostring(offset) .. " " .. tostring(column), root, 300, 200)
		end
	end
end)

test.skipIf(not nativeAvailable)("sliders place their nubs identically, including doubles", function()
	---@param value number
	---@param min number
	---@param max number
	---@param column boolean
	---@param thumbSize number
	---@param childCount number
	---@return wonderland.Element
	local function slider(value, min, max, column, thumbSize, childCount)
		local trackStyle = sty():size(200, 30):bar(0, 20, "#000000")
		if column then trackStyle:column() else trackStyle:row() end

		local track = div():style(trackStyle):slider({
			value = value,
			min = min,
			max = max,
			onchange = function() end,
		})

		local children = {}
		for at = 1, childCount do
			local child = div():style(sty():size(thumbSize, thumbSize))
			if at == 2 then child:thumb() end
			children[at] = child
		end

		track:children(children)
		return div():style(sty():column():size(300, 200):justify("center"):align("center")):children(track)
	end

	equivalent("slider 0.7", slider(0.7000000000000001, 0.10000000000000003, 0.8999999999999999,
		false, 24.333, 3), 300, 200)
	equivalent("slider column", slider(0.3, -4, 12, true, 17.5, 3), 300, 200)
	equivalent("slider below range", slider(-5, 0, 1, false, 20, 2), 300, 200)
	equivalent("slider above range", slider(5, 0, 1, false, 20, 2), 300, 200)
	equivalent("slider empty range", slider(0.5, 3, 3, false, 20, 2), 300, 200)
	equivalent("slider with no children", slider(0.5, 0, 1, false, 20, 0), 300, 200)

	-- The fields are read from the live element at solve time, not from the record copy,
	-- so changing the value after the screens are built still agrees.
	local track = div():style(sty():size(180, 24)):slider({
		value = 0.1,
		min = 0,
		max = 1,
		onchange = function() end,
	}):children(div():style(sty():size(20, 24)):thumb())
	local root = div():style(sty():size(300, 200)):children(track)
	local buildNative = assert(layout.buildNative)
	local solveNative = assert(layout.solveNative)
	local lua = layout.new()
	local counted = layout.new()
	layout.buildLua(lua, root)
	buildNative(counted, root)
	track.sliderValue = 0.8123456789
	layout.solveLua(lua, lua.root, 300, 200)
	solveNative(counted, counted.root, 300, 200)
	for at = 1, lua.count do
		test.equal(lua:node(at).x, counted:node(at).x, "live slider x at node " .. at)
		test.equal(lua:node(at).y, counted:node(at).y, "live slider y at node " .. at)
	end
end)

test.skipIf(not nativeAvailable)("run sizes, growing fields, hover and active styles build the same", function()
	local line = text("hello"):style(sty():w(120):h(30):fg("#ffffff"))
	line.fontId = 2
	wonderlandElement.setRun(line, { width = 84.25, height = 18.5, lines = nil, lineCount = 1, glyphs = nil, count = 0, id = 101 })

	local autoLine = text("auto"):style(sty())
	wonderlandElement.setRun(autoLine, { width = 47.75, height = 21, lines = nil, lineCount = 1, glyphs = nil, count = 0, id = 102 })

	local field = div():style(sty():w(150):pad(3, 4, 5, 6):border(2, "#445566"):fg("#aabbcc"))
	field.valueRun = wonderlandElement.pushRun({ width = 100, height = 16, lines = nil, lineCount = 3, glyphs = nil, count = 0, id = 103 })
	field.maxLines = 2
	field.flags = bit.bor(field.flags, wonderlandElement.GROWS)

	local unclamped = div():style(sty():w(120))
	unclamped.valueRun = wonderlandElement.pushRun({ width = 80, height = 14, lines = nil, lineCount = 2, glyphs = nil, count = 0, id = 104 })
	unclamped.flags = bit.bor(unclamped.flags, wonderlandElement.GROWS)

	local hovered = div():style(sty():size(90, 40):bg("#404040"):pad(2):margin(1))
		:hover(sty():bg("#ff0000"):bright(1.5):pad(5, 6, 7, 8):offset(3, -2):radius(4))
		:active(sty():bg("#00ff00"):bright(0.5):blur(3):shadow(2, 1, 5, "#112233"))
	local pressed = div():style(sty():size(70, 30):bg("#202020"))
		:hover(sty():bg("#0000ff"))
		:active(sty():fg("#ffff00"):border(2, "#ff0000"))
	wonderlandElement.hovering(hovered, true)
	wonderlandElement.pressing(pressed, true)

	local inherited = div():style(sty():row():size(260, 80):pad(4):gap(3)):children(
		line, autoLine, field, unclamped, hovered, pressed
	)
	inherited.fontId = 3

	local root = div():style(sty():column():size(400, 300):pad(10):gap(6):fg("#123456")):children(
		inherited,
		div():style(sty():size(100, 20):font(4)):children(text("named")),
		div():style(sty():size(100, 20):font("Inter", { weight = "semiBold", italic = true }):text(18):ellipsis())
	)
	root.fontId = 5

	equivalent("runs, growth, hover, active and fonts", root, 400, 300)
end)

---@class RandomTree.State
---@field state number
---@field run number

---@param rng RandomTree.State
---@return number
local function random(rng)
	rng.state = (rng.state * 1103515245 + 12345) % 2147483648
	return rng.state / 2147483648
end

---@param rng RandomTree.State
---@return number
local function randomInt(rng)
	return math.floor(random(rng) * 1000)
end

---@param rng RandomTree.State
---@return wonderland.font.Run
local function randomRun(rng)
	rng.run = rng.run + 1
	return {
		width = (randomInt(rng) % 320) / 4 + 2.5,
		height = (randomInt(rng) % 64) / 2 + 6.5,
		lines = nil,
		lineCount = 1 + randomInt(rng) % 4,
		glyphs = nil,
		count = 0,
		id = rng.run,
	}
end

---@param rng RandomTree.State
---@param styleBuilder wonderland.StyleBuilder
local function randomSize(rng, styleBuilder)
	local pick = math.floor(random(rng) * 7)

	if pick == 0 then
		styleBuilder:w("auto")
	elseif pick == 1 then
		styleBuilder:wrel(randomInt(rng) % 150 / 100)
	elseif pick == 2 then
		styleBuilder:w((randomInt(rng) % 260) / 4)
	elseif pick == 3 then
		styleBuilder:h("auto")
	elseif pick == 4 then
		styleBuilder:hrel(randomInt(rng) % 150 / 100)
	elseif pick == 5 then
		styleBuilder:h((randomInt(rng) % 180) / 3)
	else
		styleBuilder:size(randomInt(rng) % 200 / 2, randomInt(rng) % 140 / 2)
	end
end

---@param rng RandomTree.State
---@param styleBuilder wonderland.StyleBuilder
local function randomLook(rng, styleBuilder)
	if random(rng) < 0.4 then
		styleBuilder:bg(random(rng) < 0.5 and "#334455" or "#cc8844")
	end
	if random(rng) < 0.3 then
		styleBuilder:fg(random(rng) < 0.5 and "#ddccbb" or "#112233")
	end
	if random(rng) < 0.25 then
		styleBuilder:bright(0.25 + random(rng) * 1.75)
	elseif random(rng) < 0.08 then
		styleBuilder:bright(0)
	end
	if random(rng) < 0.2 then
		styleBuilder:radius(random(rng) * 12)
	end
	if random(rng) < 0.2 then
		styleBuilder:blur(random(rng) * 8)
	end
	if random(rng) < 0.15 then
		styleBuilder:shadow(randomInt(rng) % 7 - 3, randomInt(rng) % 6 - 2, randomInt(rng) % 10, "#223344")
	end
	if random(rng) < 0.2 then
		styleBuilder:font(1 + randomInt(rng) % 4)
	end
	if random(rng) < 0.15 then
		styleBuilder:font("Inter", { weight = "semiBold", italic = true })
	end
	if random(rng) < 0.12 then
		styleBuilder:text(10 + randomInt(rng) % 18)
	end
	if random(rng) < 0.12 then
		styleBuilder:ellipsis()
	end
end

---@param rng RandomTree.State
---@return wonderland.StyleBuilder
local function randomOver(rng)
	local s = sty()

	if random(rng) < 0.35 then s:bg("#ff5500") end
	if random(rng) < 0.25 then s:fg("#00ffaa") end
	if random(rng) < 0.3 then s:bright(0.4 + random(rng) * 1.8) end
	if random(rng) < 0.2 then s:blur(random(rng) * 6) end
	if random(rng) < 0.25 then s:pad(randomInt(rng) % 8, randomInt(rng) % 6, randomInt(rng) % 7, randomInt(rng) % 5) end
	if random(rng) < 0.2 then s:margin(randomInt(rng) % 5, randomInt(rng) % 4, randomInt(rng) % 4, randomInt(rng) % 5) end
	if random(rng) < 0.2 then s:offset(randomInt(rng) % 41 - 20, randomInt(rng) % 31 - 15) end
	if random(rng) < 0.15 then s:border(randomInt(rng) % 3, "#998877") end
	if random(rng) < 0.15 then s:radius(random(rng) * 10) end
	if random(rng) < 0.15 then s:shadow(2, -1, 4, "#102030") end
	if random(rng) < 0.15 then s:gap(randomInt(rng) % 9) end
	if random(rng) < 0.15 then
		if random(rng) < 0.5 then s:row() else s:column() end
	end
	if random(rng) < 0.12 then s:w((randomInt(rng) % 100) / 2) end
	if random(rng) < 0.12 then s:h("auto") end
	if random(rng) < 0.1 then s:align("center") end
	if random(rng) < 0.1 then s:justify("space-between") end
	if random(rng) < 0.1 then s:hidden() end
	if random(rng) < 0.1 then s:bar(4 + randomInt(rng) % 6, 8 + randomInt(rng) % 16, "#556677", randomInt(rng) % 3 * 9) end

	return s
end

---@param rng RandomTree.State
---@param depth number
---@return wonderland.Element
local function randomTree(rng, depth)
	local hidden = random(rng) < 0.06
	local positioned = not hidden and random(rng) < 0.15
	local scrolls = not hidden and random(rng) < 0.12
	local clips = not hidden and not scrolls and random(rng) < 0.08
	local slider = not hidden and random(rng) < 0.12
	local markThumb = random(rng) < 0.1

	local s = sty()
	if random(rng) < 0.5 then s:row() else s:column() end
	randomSize(rng, s)
	if random(rng) < 0.35 then randomSize(rng, s) end
	if random(rng) < 0.5 then s:gap(randomInt(rng) % 14) end
	if random(rng) < 0.45 then
		s:pad(randomInt(rng) % 10, randomInt(rng) % 8, randomInt(rng) % 9, randomInt(rng) % 7)
	end
	if random(rng) < 0.4 then
		s:margin(randomInt(rng) % 7, randomInt(rng) % 6, randomInt(rng) % 5, randomInt(rng) % 8)
	end
	if random(rng) < 0.25 then s:border(randomInt(rng) % 4, "#334455") end
	randomLook(rng, s)

	local justify = random(rng)
	if justify < 0.25 then
		s:justify("center")
	elseif justify < 0.45 then
		s:justify("end")
	elseif justify < 0.65 then
		s:justify("space-between")
	elseif justify < 0.8 then
		s:justify("space-around")
	end

	local align = random(rng)
	if align < 0.25 then
		s:align("center")
	elseif align < 0.45 then
		s:align("end")
	end

	if positioned then s:offset((randomInt(rng) % 61) - 30, (randomInt(rng) % 41) - 20) end
	if hidden then s:hidden() end
	if scrolls then s:bar(4 + randomInt(rng) % 8, 8 + randomInt(rng) % 24, "#445566") end
	if random(rng) < 0.2 then s:z((randomInt(rng) % 9) - 4) end

	local element = div():style(s)

	if random(rng) < 0.15 then element:blockPointer() end
	if random(rng) < 0.35 then element:hover(randomOver(rng)) end
	if random(rng) < 0.25 then element:active(randomOver(rng)) end
	if random(rng) < 0.35 then wonderlandElement.hovering(element, true) end
	if random(rng) < 0.2 then wonderlandElement.pressing(element, true) end

	if random(rng) < 0.35 then
		wonderlandElement.setRun(element, randomRun(rng))
	end

	if random(rng) < 0.25 then
		element.valueRun = wonderlandElement.pushRun(randomRun(rng))
		if random(rng) < 0.75 then
			element.flags = bit.bor(element.flags, wonderlandElement.GROWS)
		end
		element.maxLines = random(rng) < 0.35 and 0 or (randomInt(rng) % 5)
	end

	if random(rng) < 0.25 then
		element.fontId = randomInt(rng) % 6
	end

	if scrolls then
		element:scroll((randomInt(rng) % 400) - 100)
	elseif clips then
		element:clip()
	end

	if slider then
		local min = (randomInt(rng) % 20) - 10
		local max = min + (randomInt(rng) % 30) + 1
		local value = min + random(rng) * (max - min) * 1.4 - (max - min) * 0.2
		element:slider({
			value = value,
			min = min,
			max = max,
			onchange = function() end,
		})
	end

	if markThumb then element:thumb() end

	if depth > 0 and random(rng) < 0.7 then
		local count = randomInt(rng) % 5
		if slider and count == 0 then count = 1 end
		local children = {}
		for at = 1, count do
			local child = randomTree(rng, depth - 1)
			if slider and at == 1 + (randomInt(rng) % count) and random(rng) < 0.8 then
				child:thumb()
			end
			children[at] = child
		end
		if count > 0 then element:children(children) end
	end

	return element
end

test.skipIf(not nativeAvailable)("deep and wide trees solve the same", function()
	local deep = div():style(sty():size(300, 240))
	local cursor = deep
	for at = 1, 300 do
		local child = div():style(sty():size(at % 3 == 0 and "auto" or (at % 3 == 1 and 0.5 or 10),
			at % 4 == 0 and "auto" or 12):pad(at % 5, 1, 2, at % 3):gap(at % 7))
		if at % 2 == 0 then child:style(sty():column()) else child:style(sty():row()) end
		cursor:children(child)
		cursor = child
	end
	cursor:children(div():style(sty():size(4, 4)))
	equivalent("deep 300", deep, 300, 240)

	local children = {}
	for at = 1, 220 do
		local child = div():style(sty():size(at % 5 == 0 and "auto" or (at % 5 + 1) * 3.25,
			at % 4 == 0 and "auto" or (at % 4 + 1) * 2.5):margin(at % 3, 0, at % 2, 1))
		if at % 3 == 0 then child:children(div():style(sty():size(7.5, 8.125))) end
		children[at] = child
	end
	local wide = div():style(sty():column():size(700, 400):justify("space-between"):align("center"))
		:children(children)
	equivalent("wide 220", wide, 700, 400)
end)

test.skipIf(not nativeAvailable)("randomized trees build and solve the same", function()
	local rng = { state = 0x5eed1234, run = 5000 }
	local widths = { 320, 401.5, 1280, 97.25 }
	local heights = { 240, 299.75, 720, 61 }

	for case = 1, 80 do
		local tree = randomTree(rng, 5)
		local width = widths[(case - 1) % #widths + 1]
		local height = heights[(case * 3 - 1) % #heights + 1]
		equivalent("random " .. case, tree, width, height)
	end
end)

---@param rng RandomTree.State
---@return wonderland.Element
local function randomPointerTree(rng)
	return div():style(sty():fill()):children(randomTree(rng, 5))
end

--- A pointer position in and around the root box of a solved screen, so some probes land in
--- boxes and some land outside them.
---@param rng RandomTree.State
---@param screen wonderland.Layout.Screen
---@return number, number
local function randomPointer(rng, screen)
	local root = screen:node(screen.root)

	return root.x + (random(rng) * 1.2 - 0.1) * root.width,
		root.y + (random(rng) * 1.2 - 0.1) * root.height
end

test.skipIf(not nativeAvailable)("randomized pointer walks mark the same boxes", function()
	local rng = { state = 0x51de0000, run = 9000 }
	local widths = { 320, 401.5, 1280, 97.25 }
	local heights = { 240, 299.75, 720, 61 }

	for case = 1, 30 do
		wonderlandElement.beginFrame()

		local tree = randomPointerTree(rng)
		local width = widths[(case - 1) % #widths + 1]
		local height = heights[(case * 3 - 1) % #heights + 1]
		local screen = layout.new()

		layout.buildLua(screen, tree)
		layout.solveLua(screen, screen.root, width, height)

		local elementCount = wonderlandElement.count()
		local pointers = wonderlandElement.pointers
		local initialFlags = {}

		for at = 1, elementCount do
			local element = assert(pointers[at])
			initialFlags[at] = element.flags
		end

		for probe = 1, 4 do
			local x, y = randomPointer(rng, screen)
			local pressed = probe % 2 == 0

			for at = 1, elementCount do
				local element = assert(pointers[at])
				element.flags = assert(initialFlags[at])
			end

			local luaMarked, luaKey, luaTag = layout.markLua(screen, screen.root, x, y, 0, 0, pressed)
			local luaCount = screen.hoverCount
			local luaHovered = {}
			local luaFlags = {}

			for at = 1, luaCount do
				luaHovered[at] = screen.pointerHovered[at]
			end

			for at = 1, elementCount do
				local element = assert(pointers[at])
				luaFlags[at] = element.flags
			end

			for at = 1, elementCount do
				local element = assert(pointers[at])
				element.flags = assert(initialFlags[at])
			end

			local nativeMarked, nativeKey, nativeTag =
				layout.markNative(screen, screen.root, x, y, 0, 0, pressed)

			test.equal(nativeMarked, luaMarked, "marked at case " .. case .. " probe " .. probe)
			test.equal(nativeKey, luaKey, "hover key at case " .. case .. " probe " .. probe)
			test.equal(nativeTag, luaTag, "hover tag at case " .. case .. " probe " .. probe)
			test.equal(screen.hoverCount, luaCount, "hover count at case " .. case .. " probe " .. probe)

			for at = 1, luaCount do
				test.equal(screen.pointerHovered[at], luaHovered[at],
					"hovered box " .. at .. " at case " .. case .. " probe " .. probe)
			end

			for at = 1, elementCount do
				local element = assert(pointers[at])
				test.equal(element.flags, assert(luaFlags[at]),
					"element flags " .. at .. " at case " .. case .. " probe " .. probe)
			end
		end
	end
end)

test.skipIf(not nativeAvailable)("randomized hover walks return the same boxes", function()
	local rng = { state = 0x40be0000, run = 9500 }
	local widths = { 320, 401.5, 1280, 97.25 }
	local heights = { 240, 299.75, 720, 61 }

	for case = 1, 30 do
		wonderlandElement.beginFrame()

		local tree = randomPointerTree(rng)
		local width = widths[(case - 1) % #widths + 1]
		local height = heights[(case * 3 - 1) % #heights + 1]
		local screen = layout.new()

		layout.buildLua(screen, tree)
		layout.solveLua(screen, screen.root, width, height)

		for probe = 1, 4 do
			local x, y = randomPointer(rng, screen)
			local lua = LayoutPlugin.collectHoverLua(screen, screen.root, x, y)
			local native = LayoutPlugin.collectHoverNative(screen, screen.root, x, y)
			local name = "case " .. case .. " probe " .. probe

			test.equal(native.hits, lua.hits, name .. ": hits")
			test.equal(native.blockZ, lua.blockZ, name .. ": block z")
			test.equal(native.blockOrder, lua.blockOrder, name .. ": block order")

			for at = 1, lua.hits do
				test.equal(native.indexes[at], lua.indexes[at], name .. ": index " .. at)
				test.equal(native.xs[at], lua.xs[at], name .. ": x " .. at)
				test.equal(native.ys[at], lua.ys[at], name .. ": y " .. at)
				test.equal(native.zs[at], lua.zs[at], name .. ": z " .. at)
				test.equal(native.orders[at], lua.orders[at], name .. ": order " .. at)
			end
		end
	end
end)

test.skipIf(not nativeAvailable)("JIT-off dispatch builds and solves with the native library", function()
	local line = text("dispatch"):style(sty():w(100))
	wonderlandElement.setRun(line, { width = 61.5, height = 17.25, lines = nil, lineCount = 1, glyphs = nil, count = 0, id = 6000 })

	local root = div():style(sty():size(300, 200):row():gap(5)):children(
		div():style(sty():w(70)),
		div():style(sty():wrel(0.4)),
		line,
		div():style(sty():w("auto"))
	)

	local reference = layout.new()
	layout.buildLua(reference, root)
	layout.solveLua(reference, reference.root, 300, 200)

	local wasOn = jit.status()
	if wasOn then jit.off() end

	local ok, err = pcall(function()
		local screen = layout.new()
		test.equal(screen:fromElement(root), reference.root, "dispatch root")
		screen:solve(300, 200)

		test.equal(screen.count, reference.count, "dispatch count")
		test.equal(screen.childCount, reference.childCount, "dispatch child count")
		test.equal(ffi.C.memcmp(screen.nodes, reference.nodes, reference.count * NODE_SIZE), 0,
			"dispatch solved node bytes")
		test.equal(ffi.C.memcmp(screen.bars, reference.bars, reference.count * BAR_SIZE), 0,
			"dispatch solved bar bytes")
		checkRuns(screen, reference, "dispatch")
	end)

	if wasOn then jit.on() end
	if not ok then error(err) end
end)

--- A tree of rows and columns, some of whose lines are cut to the room they have, some of whose
--- boxes name a font and some of which are fields as tall as what is in them.
---@param seed { at: number }
---@param depth number
---@return wonderland.Element
local function textTree(seed, depth)
	---@param limit number
	---@return number
	local function pick(limit)
		seed.at = (seed.at * 1103515245 + 12345) % 2147483648

		return math.floor(seed.at / 2147483648 * limit)
	end

	local style = sty():w(40 + pick(200)):h(20 + pick(60)):pad(pick(5), pick(9)):gap(pick(4))
	style = pick(2) == 0 and style:row() or style:column()
	if pick(4) == 0 then style:text(10 + pick(6)) end
	if pick(5) == 0 then style:font(2) end

	local children = {}

	for at = 1, depth > 0 and 1 + pick(4) or 0 do
		if pick(2) == 0 then
			children[at] = textTree(seed, depth - 1)
		else
			local line = text(pick(6) == 0 and "" or "a line " .. pick(9)):style(pick(3) == 0 and sty() or sty():ellipsis())
			local run = { width = 30 + pick(300), height = 14, lineCount = 1, glyphs = nil, count = 0, id = 1 + pick(99) }

			wonderlandElement.setRun(line, run)
			line.fontId = pick(5)
			children[at] = line
		end
	end

	local box = div():style(style):children(children)

	if pick(5) == 0 then
		box:input({ name = "field", value = "one\ntwo", oninput = function() end, multiline = true })
	end

	return box
end

test.skipIf(not nativeAvailable or os.getenv("WL_NATIVE") == "0")("the lines to measure and the lines to cut are the same found in C", function()
	local seed = { at = 7 }
	local texts, cuts = 0, 0

	for frame = 1, 60 do
		wonderlandElement.beginFrame()

		local tree = textTree(seed, 4)
		local screen = layout.new()

		screen:fromElement(tree)
		screen:solve(300, 200)

		---@param collect fun(native: boolean): number, ffi.ptr<ffi.uint32_t>, ffi.ptr<ffi.uint32_t> | ffi.ptr<ffi.double>
		---@return number
		local function same(collect)
			local count, first, second = collect(false)
			local boxes, values = {}, {}

			for at = 0, count - 1 do boxes[at], values[at] = first[at], second[at] end

			local nativeCount, nativeFirst, nativeSecond = collect(true)

			test.equal(nativeCount, count, "how many in frame " .. frame)

			for at = 0, count - 1 do
				test.equal(nativeFirst[at], boxes[at], "the box of entry " .. at .. " in frame " .. frame)
				test.equal(nativeSecond[at], values[at], "and what goes with it")
			end

			return count
		end

		texts = texts + same(function(native) return TextPlugin.collect(tree, native) end)
		cuts = cuts + same(function(native) return LayoutPlugin.collectCuts(screen, screen.root, 300, native) end)
	end

	test.truthy(texts > 100 and cuts > 50, "the trees had lines in them")
end)

test.skipIf(not nativeAvailable)("a tree that holds itself is named by the C build", function()
	wonderlandElement.beginFrame()

	local inner = div()
	local outer = div():children(inner)

	inner.childFirst, inner.childCount = outer.index, 1

	local ok, err = pcall(function() layout.new():fromElement(outer) end)

	test.falsy(ok)
	test.includes(tostring(err), "holds itself")
end)
