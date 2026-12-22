-- The C layout build and solve, loaded as the optional wonderland-native package.
--
-- wonderland requires this module and uses it only when the JIT is off, where each FFI
-- field access is a call into C from the interpreter. The library is a foreign shared
-- object compiled beside this module by build.lua; nothing here allocates per frame, and
-- the screen owns the stacks and arrays the library is handed.
local ffi = require("ffi")

ffi.cdef [[
	// The structs are declared in wonderland.element, wonderland.style and
	// wonderland.layout's cdefs; these prototypes only have to agree with
	// native/wonderland_native.c. The pointers are void* here because the library takes
	// arrays of the layout's own structs.
	size_t wl_native_fields(const char **names, size_t *values, size_t capacity);
	// The whole numbers first in each of these, so that they are in registers. What does not fit there goes on
	// the stack, where Apple's ARM packs a number of four bytes into four and everything else gives it eight,
	// and a call LuaJIT has compiled gets that wrong: the build was given an element that was not there.
	int wl_native_solve(uint32_t root, uint32_t elementCount, uint32_t capacity, void *nodes,
		const void *childIndices, void *bars, void *const *blocks, void *levels, double width,
		double height);
	int wl_native_build(uint32_t runCount, uint32_t rootElement, uint32_t elementCount,
		uint32_t capacity, void *nodes, void *childIndices, void *bars, void *records,
		const void *styles, void *const *blocks, const void *runInfo, void *buildElement,
		void *buildParent, void *buildSlot, void *out, void *runNodes, void *runHandles);
	int wl_native_mark(uint32_t elementCount, uint32_t index, int32_t pressed,
		uint32_t capacity, void *nodes, const void *childIndices, void *const *blocks,
		void *markIndex, void *markX, void *markY, void *markZ, void *hitElement, void *hitZ,
		void *hitOrder, void *hitStyles, void *pointerHovered, void *out, double x, double y,
		double parentX, double parentY);
	int wl_native_hover(uint32_t elementCount, uint32_t root, uint32_t capacity,
		const void *nodes, const void *childIndices, void *const *blocks, void *stackIndex,
		void *stackX, void *stackY, void *stackZ, void *hitIndex, void *hitX, void *hitY,
		void *hitZ, void *hitOrder, void *out, double x, double y);
	int wl_native_walk(void *walk);
	void wl_native_restore(uint32_t base, uint32_t length, uint32_t frame, int32_t links, int32_t strings,
		int32_t callbacks, int32_t data, void *blocks, const void *kept);
	int wl_native_rect(uint32_t quads, uint32_t colour, void *walk, double x, double y, double width,
		double height, double radius);
	int wl_native_texts(uint32_t root, uint32_t elementCount, const void *styles, void *const *blocks,
		void *stackElement, void *stackFrom, void *entryElement, void *entryFrom);
	int wl_native_cuts(uint32_t root, uint32_t elementCount, uint32_t nodeCount, const void *nodes,
		const void *childIndices, void *const *blocks, void *stackIndex, void *stackX,
		void *stackRight, void *cutNode, void *cutWidth, double right);
]]

---@alias wonderland.Native.Solve fun(nodes: ffi.ptr<unknown>, childIndices: ffi.ptr<unknown>, bars: ffi.ptr<unknown>, blocks: ffi.ptr<unknown>, elementCount: number, levels: ffi.ptr<unknown>, root: number, width: number, height: number, capacity: number)
---@alias wonderland.Native.Build fun(nodes: ffi.ptr<unknown>, childIndices: ffi.ptr<unknown>, bars: ffi.ptr<unknown>, records: ffi.ptr<unknown>, styles: ffi.ptr<unknown>, blocks: ffi.ptr<unknown>, runInfo: ffi.ptr<unknown>, runCount: number, rootElement: number, elementCount: number, buildElement: ffi.ptr<unknown>, buildParent: ffi.ptr<unknown>, buildSlot: ffi.ptr<unknown>, out: ffi.ptr<unknown>, runNodes: ffi.ptr<unknown>, runHandles: ffi.ptr<unknown>, capacity: number)
---@alias wonderland.Native.Mark fun(nodes: ffi.ptr<unknown>, childIndices: ffi.ptr<unknown>, blocks: ffi.ptr<unknown>, elementCount: number, markIndex: ffi.ptr<unknown>, markX: ffi.ptr<unknown>, markY: ffi.ptr<unknown>, markZ: ffi.ptr<unknown>, hitElement: ffi.ptr<unknown>, hitZ: ffi.ptr<unknown>, hitOrder: ffi.ptr<unknown>, hitStyles: ffi.ptr<unknown>, pointerHovered: ffi.ptr<unknown>, out: ffi.ptr<unknown>, index: number, x: number, y: number, parentX: number, parentY: number, pressed: number, capacity: number)
---@alias wonderland.Native.Hover fun(nodes: ffi.ptr<unknown>, childIndices: ffi.ptr<unknown>, blocks: ffi.ptr<unknown>, elementCount: number, stackIndex: ffi.ptr<unknown>, stackX: ffi.ptr<unknown>, stackY: ffi.ptr<unknown>, stackZ: ffi.ptr<unknown>, hitIndex: ffi.ptr<unknown>, hitX: ffi.ptr<unknown>, hitY: ffi.ptr<unknown>, hitZ: ffi.ptr<unknown>, hitOrder: ffi.ptr<unknown>, out: ffi.ptr<unknown>, root: number, x: number, y: number, capacity: number)
---@alias wonderland.Native.Rect fun(quads: number, colour: number, walk: ffi.ptr<unknown>, x: number, y: number, width: number, height: number, radius: number): number
---@alias wonderland.Native.Restore fun(base: number, length: number, frame: number, links: number, strings: number, callbacks: number, data: number, blocks: ffi.ptr<unknown>, kept: ffi.ptr<unknown>)
---@alias wonderland.Native.Texts fun(root: number, elementCount: number, styles: ffi.ptr<unknown>, blocks: ffi.ptr<unknown>, stackElement: ffi.ptr<unknown>, stackFrom: ffi.ptr<unknown>, entryElement: ffi.ptr<unknown>, entryFrom: ffi.ptr<unknown>): number
---@alias wonderland.Native.Cuts fun(root: number, elementCount: number, nodeCount: number, nodes: ffi.ptr<unknown>, childIndices: ffi.ptr<unknown>, blocks: ffi.ptr<unknown>, stackIndex: ffi.ptr<unknown>, stackX: ffi.ptr<unknown>, stackRight: ffi.ptr<unknown>, cutNode: ffi.ptr<unknown>, cutWidth: ffi.ptr<unknown>, right: number): number

---@class wonderland.Native.Bind
---@field solve wonderland.Native.Solve
---@field build wonderland.Native.Build
---@field mark wonderland.Native.Mark
---@field hover wonderland.Native.Hover
---@field walk fun(walk: ffi.ptr<unknown>): number
---@field rect wonderland.Native.Rect
---@field restore wonderland.Native.Restore
---@field texts wonderland.Native.Texts
---@field cuts wonderland.Native.Cuts

---@class wonderland.Native
---@field available boolean
---@field error string?
---@field offsets table<string, number>?
---@field solve wonderland.Native.Solve?
---@field build wonderland.Native.Build?
---@field mark wonderland.Native.Mark?
---@field hover wonderland.Native.Hover?
---@field walk (fun(walk: ffi.ptr<unknown>): number)?
---@field rect wonderland.Native.Rect?
---@field restore wonderland.Native.Restore?
---@field texts wonderland.Native.Texts?
---@field cuts wonderland.Native.Cuts?
---@field verify fun(offsets: table<string, number>): boolean, string?
---@field bind fun(offsets: table<string, number>): wonderland.Native.Bind?, string?
local native = { available = false }

-- The names the C library must report, mapped to the layout LuaJIT's cdef actually has.
-- Every field the C build or solve reads or writes is here, as are the sizes of the
-- structs it walks, because a mismatched struct is a screen drawn from memory that is not
-- the nodes.
---@return table<string, number>
local function expectedFields()
	---@type table<string, number>
	local fields = {}

	---@param name string
	---@param value number
	local function put(name, value)
		fields[name] = value
	end

	---@param kind string
	---@param names string[]
	local function offsets(kind, names)
		for _, field in ipairs(names) do
			put(kind .. "." .. field, ffi.offsetof(kind, field))
		end
	end

	put("sizeof wl_node", ffi.sizeof("wl_node"))
	offsets("wl_node", { "wantWidth", "wantHeight",
		"bgR", "bgG", "bgB", "bgA",
		"borderR", "borderG", "borderB", "borderA",
		"u0", "v0", "u1", "v1",
		"gap", "zIndex",
		"paddingTop", "paddingRight", "paddingBottom", "paddingLeft",
		"marginTop", "marginRight", "marginBottom", "marginLeft",
		"top", "left", "right", "bottom",
		"borderTop", "borderRight", "borderBottom", "borderLeft",
		"fgR", "fgG", "fgB", "fgA",
		"texture", "font", "bright", "radius", "blur",
		"shadowX", "shadowY", "shadowBlur",
		"shadowR", "shadowG", "shadowB", "shadowA",
		"styleFlags",
		"widthUnit", "heightUnit", "direction", "align", "justify", "position", "visible", "paint",
		"fontFamily", "fontSize", "fontWeight", "fontItalic", "ellipsis",
		"style", "scrolls", "scroll", "run", "runId", "element", "thumb",
		"x", "y", "width", "height", "firstChild", "childCount" })

	put("sizeof wl_style", ffi.sizeof("wl_style"))
	offsets("wl_style", { "wantWidth", "wantHeight",
		"bgR", "bgG", "bgB", "bgA",
		"borderR", "borderG", "borderB", "borderA",
		"u0", "v0", "u1", "v1",
		"gap", "zIndex",
		"paddingTop", "paddingRight", "paddingBottom", "paddingLeft",
		"marginTop", "marginRight", "marginBottom", "marginLeft",
		"top", "left", "right", "bottom",
		"borderTop", "borderRight", "borderBottom", "borderLeft",
		"fgR", "fgG", "fgB", "fgA",
		"texture", "font", "bright", "radius", "blur",
		"shadowX", "shadowY", "shadowBlur",
		"shadowR", "shadowG", "shadowB", "shadowA",
		"flags",
		"widthUnit", "heightUnit", "direction", "align", "justify", "position", "visible", "paint",
		"fontFamily", "fontSize", "fontWeight", "fontItalic", "ellipsis",
		"barWidth", "barLeast", "barR", "barG", "barB", "barA" })

	put("sizeof wl_element", ffi.sizeof("wl_element"))
	offsets("wl_element", { "baseStyle", "hoverStyle", "activeStyle", "focusStyle",
		"text", "name", "inputValue", "run", "valueRun",
		"childFirst", "childLast", "childCount", "nextSibling",
		"onclick", "onmousemove", "onmousedown", "onmouseup", "ondblclick", "oninput", "onsubmit", "onchange",
		"onpress", "onpressend", "onscroll", "oncontextmenu", "ondrop", "oncanvas", "userdata",
		"scrollOffset", "maxLines", "sliderValue", "min", "max",
		"resizeEdge", "resizeGrab", "fontId", "flags", "index", "frame" })

	put("sizeof wl_record", ffi.sizeof("wl_record"))
	offsets("wl_record", { "style", "over", "flags", "runId", "valueRunId", "font",
		"maxLines", "scroll", "sliderValue", "min", "max" })

	put("sizeof wl_bar", ffi.sizeof("wl_bar"))
	offsets("wl_bar", { "max", "width", "least", "r", "g", "b", "a" })

	put("sizeof wl_run_info", ffi.sizeof("wl_run_info"))
	offsets("wl_run_info", { "width", "height", "id", "lineCount" })

	put("sizeof wl_solver_level", ffi.sizeof("wl_solver_level"))
	offsets("wl_solver_level", { "index", "cursor", "visible", "autoCount", "placed", "phase",
		"mainSet", "mainRow", "row", "parentWidth", "parentHeight", "main", "width", "height",
		"contentWidth", "contentHeight", "containerMain", "containerCross", "autoMain", "totalMain",
		"offset", "spacing", "aux" })

	put("sizeof wl_glyph", ffi.sizeof("wl_glyph"))
	offsets("wl_glyph", { "x", "y", "width", "height", "uv0", "uv1", "texture", "own" })

	put("sizeof wl_line", ffi.sizeof("wl_line"))
	offsets("wl_line", { "first", "count", "width" })

	put("sizeof wl_run_view", ffi.sizeof("wl_run_view"))
	offsets("wl_run_view", { "glyphs", "lines", "width", "height", "count", "lineCount" })

	put("sizeof wl_instance", ffi.sizeof("wl_instance"))
	offsets("wl_instance", { "c0x", "c0y", "c1x", "c1y", "c2x", "c2y", "c3x", "c3y", "centreX", "centreY", "innerX",
		"innerY", "texture", "z", "rgba", "u0", "v0", "u1", "v1", "radius", "band", "blur", "own",
		"border", "clipLeft", "clipTop", "clipRight", "clipBottom" })

	put("sizeof wl_walk_clip", ffi.sizeof("wl_walk_clip"))
	offsets("wl_walk_clip", { "left", "top", "right", "bottom", "radius", "boxLeft", "boxTop", "boxRight", "boxBottom" })

	put("sizeof wl_walk_level", ffi.sizeof("wl_walk_level"))
	offsets("wl_walk_level", { "node", "cursor", "phase", "clip", "x", "y", "z", "own" })

	put("sizeof wl_walk", ffi.sizeof("wl_walk"))
	offsets("wl_walk", { "nodes", "childIndices", "bars", "runViews", "blocks", "instances", "batchRuns", "levels",
		"width", "height", "texture", "x", "y", "z", "clip", "nodeCount", "elementCount",
		"caretElement", "capacity", "quads", "runCount", "levelCapacity", "top", "node", "needed" })

	return fields
end

local EXPECTED = expectedFields()

--- Whether the library's reported layout is the layout wonderland's cdef describes.
--- @param offsets table<string, number> # Field name to size or offset, from the library
--- @return boolean, string?
function native.verify(offsets)
	for name, want in pairs(EXPECTED) do
		local got = offsets[name]

		if got == nil then
			return false, "wonderland-native: the library does not report " .. name
		end

		if got ~= want then
			return false, string.format("wonderland-native: %s is %d in C but %d in Lua", name, got, want)
		end
	end

	for name in pairs(offsets) do
		if EXPECTED[name] == nil then
			return false, "wonderland-native: the library reported an unknown field " .. name
		end
	end

	return true
end

---@return string
local function findLibrary()
	local searchpath = package.searchpath

	if searchpath then
		local found = searchpath("wonderland-native/wonderland_native", package.cpath)
		if found then return found end
	end

	local source = debug.getinfo(1, "S").source
	local file = source:sub(1, 1) == "@" and source:sub(2) or source
	local name = jit.os == "Windows" and "wonderland_native.dll"
		or (jit.os == "OSX" and "wonderland_native.dylib" or "wonderland_native.so")

	return (file:match("^(.*[/\\])") or "") .. name
end

---@param lib ffi.namespace*
---@return table<string, number>?, string?
local function readOffsets(lib)
	local capacity = 512
	local names = ffi.new("const char*[?]", capacity)
	local values = ffi.new("size_t[?]", capacity)
	local count = tonumber(lib.wl_native_fields(names, values, capacity))

	if count == nil or count > capacity then
		return nil, "wonderland-native: the library reported too many fields"
	end

	local offsets = {}

	for at = 0, count - 1 do
		local name = ffi.string(names[at])
		offsets[name] = tonumber(values[at])
	end

	return offsets
end

---@type ffi.namespace*?
local currentLib = nil

--- Binds to the loaded library when its layout agrees with the cdef, and decides whether
--- the module publishes build and solve at all: a refused layout leaves both nil so
--- wonderland falls back to its Lua build and solve. Exposed so the tests can bind a wrong
--- offset table.
--- @param offsets table<string, number>
--- @return wonderland.Native.Bind?, string?
function native.bind(offsets)
	local lib = currentLib

	if lib == nil then
		return nil, "wonderland-native: the library did not load"
	end

	local ok, err = native.verify(offsets)

	if not ok then
		return nil, err
	end

	local solveNative = lib.wl_native_solve
	local buildNative = lib.wl_native_build
	local markNative = lib.wl_native_mark
	local hoverNative = lib.wl_native_hover

	---@param nodes ffi.ptr<unknown>
	---@param childIndices ffi.ptr<unknown>
	---@param bars ffi.ptr<unknown>
	---@param blocks ffi.ptr<unknown>
	---@param elementCount number
	---@param levels ffi.ptr<unknown>
	---@param root number
	---@param width number
	---@param height number
	---@param capacity number
	local function runSolve(nodes, childIndices, bars, blocks, elementCount, levels, root, width, height, capacity)
		local status = solveNative(root, elementCount, capacity, nodes, childIndices, bars, blocks, levels,
			width, height)

		if status ~= 0 then
			if status == 1 then
				error("a node on the solve stack is missing")
			end

			if status == 2 then
				error("a child node is missing")
			end

			error("wonderland-native: solve failed with status " .. tostring(status))
		end
	end

	---@param nodes ffi.ptr<unknown>
	---@param childIndices ffi.ptr<unknown>
	---@param bars ffi.ptr<unknown>
	---@param records ffi.ptr<unknown>
	---@param styles ffi.ptr<unknown>
	---@param blocks ffi.ptr<unknown>
	---@param runInfo ffi.ptr<unknown>
	---@param runCount number
	---@param rootElement number
	---@param elementCount number
	---@param buildElement ffi.ptr<unknown>
	---@param buildParent ffi.ptr<unknown>
	---@param buildSlot ffi.ptr<unknown>
	---@param out ffi.ptr<unknown>
	---@param runNodes ffi.ptr<unknown>
	---@param runHandles ffi.ptr<unknown>
	---@param capacity number
	local function runBuild(nodes, childIndices, bars, records, styles, blocks, runInfo, runCount,
		rootElement, elementCount, buildElement, buildParent, buildSlot, out, runNodes,
		runHandles, capacity)
		local status = buildNative(runCount, rootElement, elementCount, capacity, nodes, childIndices, bars,
			records, styles, blocks, runInfo, buildElement, buildParent, buildSlot, out, runNodes,
			runHandles)

		if status ~= 0 then
			if status == 2 then
				error("The element tree holds itself: an element was laid out in a frame later than the one "
					.. "it was made in. An element is built by the view and used in the repaint it was built "
					.. "for -- one kept from an earlier frame points at whatever the slot it is in holds now",
					0)
			end

			error("wonderland-native: build failed with status " .. tostring(status))
		end
	end

	---@type wonderland.Native.Mark
	---@param nodes ffi.ptr<unknown>
	---@param childIndices ffi.ptr<unknown>
	---@param blocks ffi.ptr<unknown>
	---@param elementCount number
	---@param markIndex ffi.ptr<unknown>
	---@param markX ffi.ptr<unknown>
	---@param markY ffi.ptr<unknown>
	---@param markZ ffi.ptr<unknown>
	---@param hitElement ffi.ptr<unknown>
	---@param hitZ ffi.ptr<unknown>
	---@param hitOrder ffi.ptr<unknown>
	---@param hitStyles ffi.ptr<unknown>
	---@param pointerHovered ffi.ptr<unknown>
	---@param out ffi.ptr<unknown>
	---@param index number
	---@param x number
	---@param y number
	---@param parentX number
	---@param parentY number
	---@param pressed number
	---@param capacity number
	local function runMark(nodes, childIndices, blocks, elementCount, markIndex, markX, markY,
		markZ, hitElement, hitZ, hitOrder, hitStyles, pointerHovered, out, index, x, y,
		parentX, parentY, pressed, capacity)
		local status = markNative(elementCount, index, pressed, capacity, nodes, childIndices, blocks, markIndex,
			markX, markY, markZ, hitElement, hitZ, hitOrder, hitStyles, pointerHovered, out, x, y,
			parentX, parentY)

		if status ~= 0 then
			if status == 1 then
				error("a node in the pointer walk is missing")
			end

			if status == 2 then
				error("the element of a node is missing")
			end

			error("wonderland-native: mark failed with status " .. tostring(status))
		end
	end

	---@type wonderland.Native.Hover
	---@param nodes ffi.ptr<unknown>
	---@param childIndices ffi.ptr<unknown>
	---@param blocks ffi.ptr<unknown>
	---@param elementCount number
	---@param stackIndex ffi.ptr<unknown>
	---@param stackX ffi.ptr<unknown>
	---@param stackY ffi.ptr<unknown>
	---@param stackZ ffi.ptr<unknown>
	---@param hitIndex ffi.ptr<unknown>
	---@param hitX ffi.ptr<unknown>
	---@param hitY ffi.ptr<unknown>
	---@param hitZ ffi.ptr<unknown>
	---@param hitOrder ffi.ptr<unknown>
	---@param out ffi.ptr<unknown>
	---@param root number
	---@param x number
	---@param y number
	---@param capacity number
	local function runHover(nodes, childIndices, blocks, elementCount, stackIndex, stackX,
		stackY, stackZ, hitIndex, hitX, hitY, hitZ, hitOrder, out, root, x, y, capacity)
		local status = hoverNative(elementCount, root, capacity, nodes, childIndices, blocks, stackIndex, stackX,
			stackY, stackZ, hitIndex, hitX, hitY, hitZ, hitOrder, out, x, y)

		if status ~= 0 then
			if status == 1 then
				error("a node in the hover walk is missing")
			end

			if status == 2 then
				error("the element of a node is missing")
			end

			error("wonderland-native: hover failed with status " .. tostring(status))
		end
	end

	return {
		solve = runSolve,
		build = runBuild,
		mark = runMark,
		hover = runHover,
		walk = lib.wl_native_walk,
		rect = lib.wl_native_rect,
		restore = lib.wl_native_restore,
		texts = lib.wl_native_texts,
		cuts = lib.wl_native_cuts,
	}
end

local okLoad, lib = pcall(function()
	return ffi.load(findLibrary())
end)

if okLoad then
	currentLib = lib
	local okOffsets, offsets, offsetsError = pcall(readOffsets, lib)

	if okOffsets and offsets ~= nil then
		native.offsets = offsets

		local api, bindError = native.bind(offsets)

		if api ~= nil then
			native.available = true
			native.solve = api.solve
			native.build = api.build
			native.mark = api.mark
			native.hover = api.hover
			native.walk = api.walk
			native.rect = api.rect
			native.restore = api.restore
			native.texts = api.texts
			native.cuts = api.cuts
		else
			native.error = bindError
		end
	else
		native.error = offsetsError or tostring(offsets)
	end
else
	native.error = tostring(lib)
end

return native
