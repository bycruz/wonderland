-- Solving a screen's geometry.
--
-- Every repaint lays the screen out again, so the nodes it is laid out into live in one
-- array that is filled in place rather than a table per node per repaint. The array is
-- grown to the largest screen seen and then reused, which is what makes a repaint cost
-- its arithmetic and nothing else.
--
-- Two arrays, in step:
--
--   nodes         one struct per element, in the order the elements were walked
--   childIndices  each node's children, one contiguous run per node
--
-- The second exists because a tree written into one array cannot have its children next
-- to it: a child's own subtree sits between it and its next sibling.
local bit = require("bit")
local ffi = require("ffi")
local style = require("wonderland.style")
local wonderlandElement = require("wonderland.element")

-- The walk's struct below points at the structs these two declare.
require("wonderland.font.font")
require("wonderland.util.quad_batch")

-- The element arena and the style arena are what the solver reads, so their arrays are
-- taken once: what the frame has written into them changes, which of them it is does not.
local pointers = wonderlandElement.pointers
local runs = wonderlandElement.runs
local HOVERED, PRESSED = wonderlandElement.HOVERED, wonderlandElement.PRESSED
local BLOCKS = wonderlandElement.BLOCKS
local ABS, REL, AUTO = style.ABS, style.REL, style.AUTO
local PRESENT = style.PRESENT
local SCROLLS = wonderlandElement.SCROLLS
local CLIPS = wonderlandElement.CLIPS
local SLIDE, THUMB = wonderlandElement.SLIDE, wonderlandElement.THUMB
local GROWS = wonderlandElement.GROWS
local WIDTH, HEIGHT = PRESENT.width, PRESENT.height

-- Which style array the nodes are read out of. It is replaced when the arena grows, and
-- the arena only grows while a screen is being *built* from a tree -- never while the
-- nodes are made from one -- so it is taken again at the start of each frame.
local styleArena = style.arena

-- And the same styles as references, which is what a slot is read as: reading one out of the
-- array is a reference made for the reading, and a build reads a few per element. See `refs` in
-- `wonderland.style`.
---@type table<number, wonderland.StyleSlot>
local styleRefs = style.refs

ffi.cdef [[
	// Under ffi.C because LuaJIT only knows the symbols it has been told about: this is
	// how a whole frame is compared at once.
	int memcmp(const void *a, const void *b, size_t n);

	typedef struct {
		// The style this node was made with, in the same order and the same types as `wl_style`,
		// so that the whole of it is one ffi.copy: see the check below, which refuses to load if
		// the two ever disagree. Every field of a node being written one at a time is what made
		// the build long, and a build the recorder gives up on runs in the interpreter.
		//
		// A colour and the part of a texture are what the gpu is given, so they are the narrow
		// numbers it is given them as: a byte a channel and a 65535th a corner. A share of the
		// space is a fraction, and a fraction in a float32 is not the fraction: 0.7 becomes
		// 0.69999999, which is 1.4e-5 of a 1200 pixel screen and enough to round a position the
		// wrong way. So the numbers the solver works in are doubles.
		double wantWidth, wantHeight;
		uint8_t bgR, bgG, bgB, bgA;    // what it is painted with, if anything
		uint8_t borderR, borderG, borderB, borderA;
		uint16_t u0, v0, u1, v1;       // and the part of its texture to use, of 65535
		int32_t gap, zIndex;
		int32_t paddingTop, paddingRight, paddingBottom, paddingLeft;
		int32_t marginTop, marginRight, marginBottom, marginLeft;
		int32_t top, left, right, bottom;
		int32_t borderTop, borderRight, borderBottom, borderLeft;
		uint8_t fgR, fgG, fgB, fgA;    // text colour as bytes, 0 for nothing
		uint32_t texture, font;        // the texture it paints, and the font it is drawn in
		float bright;                  // a multiplier on the colours, 1.0 for not one
		float radius;                  // how round its corners are, in pixels, 0 for square
		float blur;                    // how far what it draws is spread, in pixels, 0 for not at all
		int32_t shadowX, shadowY;      // where its shadow sits, how far it fades out, and
		int32_t shadowBlur;
		uint8_t shadowR, shadowG, shadowB, shadowA;  // what colour it is, 0 alpha for none
		uint32_t styleFlags;           // and which of that style's fields were set
		uint8_t widthUnit, heightUnit, direction, align, justify, position, visible, paint;

		// Text inside it is drawn in the family, at the size, at the weight and on the slant the
		// nearest element above it that named them says: nought is one the element above says.
		uint32_t fontFamily;
		float fontSize;
		uint32_t fontWeight;
		uint8_t fontItalic, ellipsis;

		// -- nothing above this line is the node's own: it is the style it was built from.

		uint32_t style;                // the slot it was styled with
		uint32_t scrolls;              // whether it clips its content to its own box
		double scroll;                 // and how far its content is moved up
		uint32_t run;                  // which run of the screen's runs to draw
		uint32_t runId;                // and which measured line that was
		uint32_t element;              // the element this came from, 1 based, 0 for none
		uint32_t thumb;                // whether it is the nub of the slider above it

		// how it came out
		double x, y;
		double width, height;
		uint32_t firstChild, childCount;
	} wl_node;
]]

-- The build is one long function by nature: every field of every node is written from the style
-- it was made with, and that is what makes a repaint a copy of a struct rather than a walk of a
-- tree of tables. It is long enough that the recorder gives up on it -- "trace too long" -- and a
-- loop it gives up on is a loop that runs in the interpreter, which measured ten times slower
-- than the same work compiled. So it is allowed to record more before it gives up, and this is
-- the only thing in the library that asks for that. The proper fix is a shorter function -- the
-- style of a node copied into it with one ffi.copy rather than a write per field -- and until
-- then this is the number that keeps the loop compiled.
-- A LuaJIT built without the compiler (iOS) has no `jit.opt`.
if jit.opt ~= nil then jit.opt.start("maxrecord=12000") end

--- What a node was built from, which is what a frame is compared against the last one through: a
--- node is mostly a copy of a style that a slot already names, so what is kept of it is only what
--- nothing else holds. Every field of an element that the layout or the solver reads is here --
--- which is what makes two frames that agree on every record and on the window they were solved in
--- the same frame. An element field added to what the layout reads and not to this is a frame that
--- draws what the one before it drew.
---
--- What is written in an element is not among them, because the handle of a string says nothing
--- across two frames: they are handed out per frame, so "12" and "21" are the same number. What a
--- line was measured into does say something -- a run is cached by the text and the font it was
--- measured in, so two frames that draw the same text read the same run -- and it is the id the
--- font gave it that is kept, not the handle this frame put it at.
ffi.cdef [[
	typedef struct {
		uint32_t style, over;          // what it was styled with, and the style standing in for it
		uint32_t flags;                // the element's own: hovered, pressed, scrolls, grows, ...
		uint32_t runId;                // which measured line it draws, and which one a field's
		uint32_t valueRunId;           // value did: what the font measured them into
		uint32_t font;                 // the font it was measured in
		float maxLines;                // the most lines it holds, and how far it is scrolled
		float scroll;
		float sliderValue, min, max;   // and where a slider of it is, between its ends
	} wl_record;
]]

-- What a scroll bar is told: how far there is to scroll, and how it is drawn. It lives beside the
-- nodes rather than in them because only a box that scrolls has one, and every field of a node is
-- written for every node of every frame -- which is what makes the build one long function, and a
-- function the recorder gives up on is a build that runs in the interpreter, ten times slower.
--
-- What it is drawn in is bytes for the same reason a box's own colour is: the frame is given the
-- colour as bytes either way.
ffi.cdef [[
	typedef struct {
		float max;                     // how far the content goes past what the box shows
		int32_t width, least;          // the strip it takes, and the least a thumb of it is
		uint8_t r, g, b, a;
	} wl_bar;
]]

-- The C solve's inputs and stack, kept beside the layout's own structs because the solver
-- checks every field's offset against the library before it is used.
ffi.cdef [[
	// What one node contributes to the slider phase, read from the live element before each
	// solve: the element's SLIDE flag and the doubles its arithmetic reads. The record array
	// only keeps them as float32, which is not what the Lua walk reads.
	typedef struct {
		double value, min, max;
		uint32_t slide;
	} wl_solver_slider;

	// One slot of the solve's explicit stack, one slot per level of the tree: what the Lua
	// walk keeps in its separate solve* arrays, in one struct.
	typedef struct {
		uint32_t index;
		int32_t cursor;
		int32_t visible, autoCount, placed;
		uint8_t phase, mainSet, mainRow, row;
		double parentWidth, parentHeight;
		double main;
		double width, height;
		double contentWidth, contentHeight;
		double containerMain, containerCross;
		double autoMain;
		double totalMain;
		double offset, spacing;
		double aux;
	} wl_solver_level;
]]

-- What the C draw walk is handed and hands back: see `wonderland.plugin.UI:walkNative`. Declared
-- here because the library is loaded here, and checks every struct it shares when it is.
ffi.cdef [[
	typedef struct {
		double left, top, right, bottom;
		double radius;                 // nought for a clip with square corners
		double boxLeft, boxTop, boxRight, boxBottom;
	} wl_walk_clip;

	// One slot of the walk's stack, one a level of the tree.
	typedef struct {
		uint32_t node, cursor, phase, clip;
		double x, y, z;
		wl_walk_clip own;
	} wl_walk_level;

	typedef struct {
		const void *nodes;             // the screen, as the layout solved it
		const uint32_t *childIndices;
		const wl_bar *bars;
		const void *runViews;
		void *const *blocks;           // and the elements it was built from
		void *instances;               // the batch, and how far into it the walk has written
		uint32_t *batchRuns;
		wl_walk_level *levels;
		double width, height;          // the size of the frame
		double texture;                // the picture the batch's last run samples
		double x, y, z;                // where the node the walk stopped at is, and its clip
		wl_walk_clip clip;
		uint32_t nodeCount, elementCount, caretElement;
		uint32_t capacity, quads, runCount;
		uint32_t levelCapacity, top;
		uint32_t node, needed;         // the node it stopped at, or how many quads it wants room for
	} wl_walk;
]]

-- The two structs have to agree, field for field and type for type, for as many bytes as a node
-- copies: a field added to one and not the other would have every node reading a style's worth of
-- memory that does not line up, which shows up as a screen that draws nonsense. Checked once, at
-- load, so it is the library that refuses rather than a frame that comes out wrong.
for _, field in ipairs({ "wantWidth", "wantHeight", "bgR", "borderR", "u0", "gap", "zIndex", "paddingTop",
	"marginTop", "top", "left", "borderTop", "fgR", "texture", "font", "bright", "radius", "blur", "shadowX",
	"shadowBlur", "shadowA", "widthUnit", "paint", "fontFamily", "fontSize", "fontWeight", "fontItalic",
	"ellipsis"}) do
		assert(ffi.offsetof("wl_node", field) == ffi.offsetof("wl_style", field),
		"wl_node and wl_style disagree about " .. field .. ": the build copies one into the other")
	end

assert(ffi.offsetof("wl_node", "styleFlags") == ffi.offsetof("wl_style", "flags"),
"wl_node and wl_style disagree about their flags")

--- How many bytes of a style a node takes: all of it but the scroll bar's, which a box that
--- scrolls keeps beside its nodes.
local STYLE_COPY = ffi.offsetof("wl_style", "barWidth")

local nodeArray = ffi.typeof("wl_node[?]") --[[@as fun(capacity: number): ffi.array<wonderland.Node>]]
local barArray = ffi.typeof("wl_bar[?]")
local recordArray = ffi.typeof("wl_record[?]")
local runViewArray = ffi.typeof("const wl_run_view *[?]")
-- Whether every solve is written to the log, which is a question asked of the environment once
-- rather than once a frame: a repaint asks nothing of a process that is not being debugged.
local DIFF_DEBUG = os.getenv("WL_DIFF_DEBUG") ~= nil
local NODE_SIZE = assert(ffi.sizeof("wl_node"))
local RECORD_SIZE = assert(ffi.sizeof("wl_record"))

-- The C build and solve are optional: wonderland works without the package, without a C
-- compiler, or with a library whose struct layout this file's cdef does not agree with, and
-- any of those leaves the build and solve in Lua. The package loads itself behind the
-- `native` feature in lde.json; see native/src/init.lua for the layout check that can
-- refuse it.
local okNative, nativeModule = pcall(require, "wonderland-native")
---@type fun(nodes: ffi.ptr<wonderland.Node>, childIndices: ffi.ptr<ffi.uint32_t>, bars: ffi.ptr<wl_bar>, sliders: ffi.ptr<wl_solver_slider>, levels: ffi.ptr<wl_solver_level>, root: number, width: number, height: number, capacity: number)?
local nativeSolve = nil
---@type fun(nodes: ffi.ptr<wonderland.Node>, childIndices: ffi.ptr<ffi.uint32_t>, bars: ffi.ptr<wl_bar>, records: ffi.ptr<wl_record>, styles: ffi.ptr<unknown>, blocks: ffi.ptr<unknown>, runInfo: ffi.ptr<unknown>, runCount: number, rootElement: number, elementCount: number, buildElement: ffi.ptr<ffi.uint32_t>, buildParent: ffi.ptr<ffi.uint32_t>, buildSlot: ffi.ptr<ffi.uint32_t>, out: ffi.ptr<ffi.uint32_t>, runNodes: ffi.ptr<ffi.uint32_t>, runHandles: ffi.ptr<ffi.uint32_t>, capacity: number)?
local nativeBuild = nil
---@type (fun(nodes: ffi.ptr<wonderland.Node>, childIndices: ffi.ptr<ffi.uint32_t>, blocks: ffi.ptr<unknown>, elementCount: number, markIndex: ffi.ptr<ffi.uint32_t>, markX: ffi.ptr<ffi.double>, markY: ffi.ptr<ffi.double>, markZ: ffi.ptr<ffi.int32_t>, hitElement: ffi.ptr<ffi.uint32_t>, hitZ: ffi.ptr<ffi.int32_t>, hitOrder: ffi.ptr<ffi.uint32_t>, hitStyles: ffi.ptr<ffi.uint8_t>, pointerHovered: ffi.ptr<ffi.uint32_t>, out: ffi.ptr<ffi.double>, index: number, x: number, y: number, parentX: number, parentY: number, pressed: number, capacity: number))?
local nativeMark = nil
if okNative and type(nativeModule) == "table" then
	if type(nativeModule.solve) == "function" then
		nativeSolve = nativeModule.solve
	end

	if type(nativeModule.build) == "function" then
		nativeBuild = nativeModule.build
	end

	if type(nativeModule.mark) == "function" then
		nativeMark = nativeModule.mark
	end
end

local NATIVE_ENV = os.getenv("WL_NATIVE")
-- WL_NATIVE=1 forces the C build and solve when the library is loaded, for tests and
-- measurement; WL_NATIVE=0 keeps the Lua build and solve even with the JIT off. Unset is
-- the frame path: a C stage that was measured faster than the JIT-compiled Lua walk runs
-- in both modes, and one that was not stays with the JIT's Lua walk.
local FORCE_NATIVE = NATIVE_ENV == "1"
local DISABLE_NATIVE = NATIVE_ENV == "0"

-- With the JIT on, the C build and solve are still faster than the compiled Lua walks in
-- bench/scroll.lua (six alternating runs): the layout build 0.52 against 0.75 ms
-- (STAGE=layout), the build and solve 0.82 against 1.63 ms (STAGE=solve), and the whole
-- draw 1.51 against 2.36 ms (STAGE=draw). Both stages are therefore chosen with the JIT on
-- as well; the two flags stay separate in case one is measured slower.
local NATIVE_BUILD_UNDER_JIT = true
local NATIVE_SOLVE_UNDER_JIT = true
local NATIVE_MARK_UNDER_JIT = true

--- A position is put on a whole pixel. Glyph quads are exactly as wide as their ink, so
--- one that starts halfway across a pixel loses its last column, and a background edge
--- that lands between pixels is uneven. Sizes are left alone: they are shares of the
--- space, and rounding them would take the rounding error out of the layout.
---@param value number
local function snap(value)
	return math.floor(value + 0.5)
end

local layout = {}

--- One node of a laid out screen, as the struct it is. The language server cannot see
--- an ffi.cdef, so the fields are spelled out here: it is the only way to get them checked.
---@class wonderland.Node: wl_node
---@field wantWidth number
---@field wantHeight number
---@field widthUnit number
---@field heightUnit number
---@field gap number
---@field paddingTop number
---@field paddingRight number
---@field paddingBottom number
---@field paddingLeft number
---@field marginTop number
---@field marginRight number
---@field marginBottom number
---@field marginLeft number
---@field top number
---@field left number
---@field right number
---@field bottom number
---@field zIndex number
---@field borderTop number
---@field borderRight number
---@field borderBottom number
---@field borderLeft number
---@field bgR number
---@field bgG number
---@field bgB number
---@field bgA number
---@field borderR number
---@field borderG number
---@field borderB number
---@field borderA number
---@field texture number
---@field u0 number
---@field v0 number
---@field u1 number
---@field v1 number
---@field style number
---@field styleFlags number
---@field bright number
---@field radius number
---@field blur number
---@field shadowX number
---@field shadowY number
---@field shadowBlur number
---@field shadowR number
---@field shadowG number
---@field shadowB number
---@field shadowA number
---@field scrolls number
---@field scroll number
---@field fgR number
---@field fgG number
---@field fgB number
---@field fgA number
---@field font number
---@field run number
---@field runId number
---@field element number
---@field thumb number # Whether it is the nub of the slider above it
---@field x number
---@field y number
---@field width number # Solved
---@field height number # Solved
---@field firstChild number
---@field childCount number
---@field direction number
---@field align number
---@field justify number
---@field position number
---@field visible number
---@field paint number
---@field fontFamily number
---@field fontSize number
---@field fontWeight number
---@field fontItalic number
---@field ellipsis number
--- What a screen is laid out against. A real window has more than this and a headless
--- screen has less; both are laid out by their size, the redraw flag is how the ui asks for
--- another frame, the cursor is there to be pointed with when there is one, and `visible` says
--- whether the window is on screen at all -- false while it is hidden or minimized, and nil on a
--- window that does not track it, which is one that is shown. A frame is not drawn for a window
--- that is not on screen; see `wonderland.plugin.UI:frame`.
---@interface wonderland.RenderWindow
---@field width number
---@field height number
---@field shouldRedraw boolean? # Set when the screen asks for another frame
---@field frameAsked boolean? # The frame the ui asked for is still due
---@field visible boolean? # False while hidden or minimized; nil when the window does not track it
---@field setCursor (fun(self: wonderland.RenderWindow, shape: string))?
---@field resetCursor (fun(self: wonderland.RenderWindow))?
---@field cursors table<string, boolean>?
---@field captureTouch (fun(self: wonderland.RenderWindow, hold: number?, id: number?): boolean?)?
---@field setTextInput (fun(self: wonderland.RenderWindow, enabled: boolean))?
---@field refreshRate (fun(self: wonderland.RenderWindow): number?)?
---@field displayRate number|false|nil

---@class wonderland.layout
---@field new fun(capacity: number?): wonderland.Layout.Screen
---@field screen fun(element: wonderland.Element, width: number, height: number): wonderland.Layout.Screen
---@field buildLua fun(screen: wonderland.Layout.Screen, element: wonderland.Element): number # The Lua build, for the equivalence test
---@field buildNative (fun(screen: wonderland.Layout.Screen, element: wonderland.Element): number)? # The C build, when the package loaded
---@field solveLua fun(screen: wonderland.Layout.Screen, root: number, width: number, height: number) # The Lua solve, for the equivalence test
---@field solveNative (fun(screen: wonderland.Layout.Screen, root: number, width: number, height: number))? # The C solve, when the package loaded
---@field markLua fun(screen: wonderland.Layout.Screen, index: number, x: number, y: number, parentX: number, parentY: number, pressed: boolean): boolean, number, number # The Lua pointer walk, for the equivalence test
---@field markNative (fun(screen: wonderland.Layout.Screen, index: number, x: number, y: number, parentX: number, parentY: number, pressed: boolean): boolean, number, number)? # The C pointer walk, when the package loaded
---@field native fun(): wonderland.Layout.NativeStages # Which stages run in C right now

---@class wonderland.Layout.Screen
---@field nodes ffi.ptr<wonderland.Node> # The node array itself
---@field childIndices ffi.ptr<ffi.uint32_t> # One run per node
---@field bars ffi.ptr<wl_bar> # Per node, for the ones that scroll
---@field barNone wl_bar # The bar a node with no scroll bar reads
---@field records ffi.ptr<wl_record> # Per node: what each was built from
---@field count number # Nodes in use
---@field childCount number # Child indices in use
---@field capacity number
---@field runs wonderland.font.Run[] # And the measured line each text node draws
---@field runViews ffi.ptr<ffi.ptr<wl_run_view>> # The same lines as the C walk reads them, by the same index less one
---@field changed boolean # Whether this frame is different from the one the gpu has
---@field lastRecords ffi.ptr<wl_record> # What the frame the gpu was last given was built from
---@field lastCount number
---@field lastChildren number
---@field lastWidth number # And the window it was solved in, which every box follows
---@field lastHeight number
---@field refs wonderland.Node[] # The nodes as references, by the same index: see `fillRefs`
---@field recordRefs wl_record[] # And the records, the same way
---@field solveIndex ffi.ptr<ffi.uint32_t> # The stack a solve is worked on: one slot a level of the tree
---@field solvePhase ffi.ptr<ffi.uint8_t>
---@field solveCursor ffi.ptr<ffi.int32_t>
---@field solveParentWidth ffi.ptr<ffi.double>
---@field solveParentHeight ffi.ptr<ffi.double>
---@field solveMain ffi.ptr<ffi.double>
---@field solveMainSet ffi.ptr<ffi.uint8_t>
---@field solveMainRow ffi.ptr<ffi.uint8_t>
---@field solveRow ffi.ptr<ffi.uint8_t>
---@field solveWidth ffi.ptr<ffi.double>
---@field solveHeight ffi.ptr<ffi.double>
---@field solveContentWidth ffi.ptr<ffi.double>
---@field solveContentHeight ffi.ptr<ffi.double>
---@field solveContainerMain ffi.ptr<ffi.double>
---@field solveContainerCross ffi.ptr<ffi.double>
---@field solveAuto ffi.ptr<ffi.double>
---@field solveTotalMain ffi.ptr<ffi.double>
---@field solveVisible ffi.ptr<ffi.int32_t>
---@field solveAutoCount ffi.ptr<ffi.int32_t>
---@field solveOffset ffi.ptr<ffi.double>
---@field solveSpacing ffi.ptr<ffi.double>
---@field solvePlaced ffi.ptr<ffi.int32_t>
---@field solveAux ffi.ptr<ffi.double>
---@field solveSliders ffi.ptr<wl_solver_slider> # The C solve's per-node slider inputs, grown with the nodes
---@field solveSliderRefs wl_solver_slider[] # Those as references, read once per node like `refs`
---@field solveLevels ffi.ptr<wl_solver_level> # And its stack, one slot a level of the tree
---@field buildOut ffi.ptr<ffi.uint32_t> # The C build's results: node count, child count, root, run node count
---@field markOut ffi.ptr<ffi.double> # And the C pointer walk's results: marked, count, key, tag
---@field runNodes ffi.ptr<ffi.uint32_t> # The nodes the C build gave a run, and the handles of those runs
---@field runHandles ffi.ptr<ffi.uint32_t>
---@field markIndex ffi.ptr<ffi.uint32_t> # And the stack the pointer is marked down: a node and its place
---@field markX ffi.ptr<ffi.double>
---@field markY ffi.ptr<ffi.double>
---@field markZ ffi.ptr<ffi.int32_t> # And the z its boxes are painted in, as the pointer walk goes down
---@field markHitElement ffi.ptr<ffi.uint32_t> # The boxes the pointer is inside, held until the whole walk says
---@field markHitZ ffi.ptr<ffi.int32_t> # which of them a box that takes the pointer does not cover
---@field markHitOrder ffi.ptr<ffi.uint32_t>
---@field markHitStyles ffi.ptr<ffi.uint8_t>
---@field pointerHovered ffi.ptr<ffi.uint32_t> # The elements the pointer walk marked, in paint order
---@field hoverCount number # How many of them the last walk marked
---@field buildElement ffi.ptr<ffi.uint32_t> # And the stack a screen is built on: an element, its parent, its child slot
---@field buildParent ffi.ptr<ffi.uint32_t>
---@field buildSlot ffi.ptr<ffi.uint32_t>
---@field root number # 1 based index of the root
local Screen = {}
Screen.__index = Screen

--- The node and record arrays as references, which is what a build and a solve read: an index into
--- the array is a reference made for the reading, and a frame reads one per element several times.
--- Kept, a read is a table index. Refreshed whenever the arrays are copied to bigger ones.
---@param screen wonderland.Layout.Screen
local function fillRefs(screen)
	local nodes, records = screen.nodes, screen.records
	local refs, recordRefs = screen.refs, screen.recordRefs

	for at = 1, screen.capacity do
		refs[at] = nodes[at - 1]
		recordRefs[at] = records[at - 1]
	end
end

--- The stacks the per-frame walks keep, one slot a level of the tree. They live here rather than
--- in the walks because a walk is called every frame and an array made every frame is garbage:
--- they are grown with the node arrays, since a tree is no deeper than the nodes it makes.
---@param screen wonderland.Layout.Screen
---@param capacity number
local function allocateStacks(screen, capacity)
	screen.solveIndex = ffi.new("uint32_t[?]", capacity)
	screen.solvePhase = ffi.new("uint8_t[?]", capacity)
	screen.solveCursor = ffi.new("int32_t[?]", capacity)
	screen.solveParentWidth = ffi.new("double[?]", capacity)
	screen.solveParentHeight = ffi.new("double[?]", capacity)
	screen.solveMain = ffi.new("double[?]", capacity)
	screen.solveMainSet = ffi.new("uint8_t[?]", capacity)
	screen.solveMainRow = ffi.new("uint8_t[?]", capacity)
	screen.solveRow = ffi.new("uint8_t[?]", capacity)
	screen.solveWidth = ffi.new("double[?]", capacity)
	screen.solveHeight = ffi.new("double[?]", capacity)
	screen.solveContentWidth = ffi.new("double[?]", capacity)
	screen.solveContentHeight = ffi.new("double[?]", capacity)
	screen.solveContainerMain = ffi.new("double[?]", capacity)
	screen.solveContainerCross = ffi.new("double[?]", capacity)
	screen.solveAuto = ffi.new("double[?]", capacity)
	screen.solveTotalMain = ffi.new("double[?]", capacity)
	screen.solveVisible = ffi.new("int32_t[?]", capacity)
	screen.solveAutoCount = ffi.new("int32_t[?]", capacity)
	screen.solveOffset = ffi.new("double[?]", capacity)
	screen.solveSpacing = ffi.new("double[?]", capacity)
	screen.solvePlaced = ffi.new("int32_t[?]", capacity)
	screen.solveAux = ffi.new("double[?]", capacity)

	if nativeSolve ~= nil then
		local sliders = ffi.new("wl_solver_slider[?]", capacity)
		local sliderRefs = {}

		screen.solveSliders = sliders
		screen.solveSliderRefs = sliderRefs
		screen.solveLevels = ffi.new("wl_solver_level[?]", capacity)

		for at = 1, capacity do
			sliderRefs[at] = sliders[at - 1]
		end
	end

	screen.markIndex = ffi.new("uint32_t[?]", capacity)
	screen.markX = ffi.new("double[?]", capacity)
	screen.markY = ffi.new("double[?]", capacity)
	screen.markZ = ffi.new("int32_t[?]", capacity)
	screen.markHitElement = ffi.new("uint32_t[?]", capacity)
	screen.markHitZ = ffi.new("int32_t[?]", capacity)
	screen.markHitOrder = ffi.new("uint32_t[?]", capacity)
	screen.markHitStyles = ffi.new("uint8_t[?]", capacity)
	screen.pointerHovered = ffi.new("uint32_t[?]", capacity)

	screen.buildElement = ffi.new("uint32_t[?]", capacity)
	screen.buildParent = ffi.new("uint32_t[?]", capacity)
	screen.buildSlot = ffi.new("uint32_t[?]", capacity)
	screen.buildOut = ffi.new("uint32_t[?]", 4)
	screen.markOut = ffi.new("double[?]", 4)
	screen.runNodes = ffi.new("uint32_t[?]", capacity)
	screen.runHandles = ffi.new("uint32_t[?]", capacity)
end

--- A screen's storage, kept between repaints and grown when a bigger screen arrives.
---@param capacity number? # Roughly how many nodes to start with
---@return wonderland.Layout.Screen
function layout.new(capacity)
	capacity = capacity or 256

	local screen = setmetatable({
	nodes = nodeArray(capacity),
	childIndices = ffi.new("uint32_t[?]", capacity),
	bars = barArray(capacity),
	barNone = ffi.new("wl_bar"),
	records = recordArray(capacity),
	lastRecords = recordArray(capacity),
	refs = {},
	recordRefs = {},
	capacity = capacity,
	count = 0,
	childCount = 0,
	lastCount = 0,
	lastChildren = 0,
	lastWidth = 0,
	lastHeight = 0,
	changed = true,
	runs = {},
	runViews = runViewArray(capacity),
	root = 0,
	hoverCount = 0,
	}, Screen)

	fillRefs(screen)
	allocateStacks(screen, capacity)

	return screen
end

---@param nodes number
function Screen:reserve(nodes)
	if nodes <= self.capacity then
		return
	end

	local capacity = self.capacity
	while capacity < nodes do
		capacity = capacity * 2
	end

	-- Growing happens while a screen is being built, so what is already in the arrays has
	-- to come along, and the runs of child indices move with their nodes.
	local nodes_ = nodeArray(capacity)
	local childIndices = ffi.new("uint32_t[?]", capacity)
	local bars = barArray(capacity)
	local records = recordArray(capacity)
	local runViews = runViewArray(capacity)

	ffi.copy(runViews, self.runViews, self.capacity * ffi.sizeof("void *"))

	if self.count > 0 then
		ffi.copy(nodes_, self.nodes, self.count * NODE_SIZE)
		ffi.copy(records, self.records, self.count * RECORD_SIZE)
	end

	if self.childCount > 0 then
		ffi.copy(childIndices, self.childIndices, self.childCount * ffi.sizeof("uint32_t"))
	end

	if self.count > 0 and self.bars ~= nil then
		ffi.copy(bars, self.bars, self.count * ffi.sizeof("wl_bar"))
	end

	self.nodes = nodes_
	self.childIndices = childIndices
	self.bars = bars
	self.records = records
	self.runViews = runViews
	self.lastRecords = recordArray(capacity)
	self.lastCount = 0
	self.capacity = capacity
	fillRefs(self)
	allocateStacks(self, capacity)
end

-- The fields of a style that stands in for another one: what it names is written over what the
-- style it stands in for said. It is a call of its own because it is the rare path -- an element
-- the pointer is over -- and the common one is a copy of one style and no more.
---@param given wonderland.StyleSlot
---@param node wonderland.Node
local function applyOver(given, node)
	local present = given.flags

	if bit.band(present, PRESENT.width) ~= 0 then
		node.widthUnit, node.wantWidth = given.widthUnit, given.wantWidth
	end

	if bit.band(present, PRESENT.height) ~= 0 then
		node.heightUnit, node.wantHeight = given.heightUnit, given.wantHeight
	end

	if bit.band(present, PRESENT.gap) ~= 0 then
		node.gap = given.gap
	end

	if bit.band(present, PRESENT.z) ~= 0 then
		node.zIndex = given.zIndex
	end

	if bit.band(present, PRESENT.direction) ~= 0 then
		node.direction = given.direction
	end

	if bit.band(present, PRESENT.align) ~= 0 then
		node.align = given.align
	end

	if bit.band(present, PRESENT.justify) ~= 0 then
		node.justify = given.justify
	end

	if bit.band(present, PRESENT.position) ~= 0 then
		node.position = given.position
	end

	if bit.band(present, PRESENT.visible) ~= 0 then
		node.visible = given.visible
	end

	if bit.band(present, PRESENT.padding) ~= 0 then
		node.paddingTop, node.paddingRight = given.paddingTop, given.paddingRight
		node.paddingBottom, node.paddingLeft = given.paddingBottom, given.paddingLeft
	end

	if bit.band(present, PRESENT.margin) ~= 0 then
		node.marginTop, node.marginRight = given.marginTop, given.marginRight
		node.marginBottom, node.marginLeft = given.marginBottom, given.marginLeft
	end

	if bit.band(present, PRESENT.offset) ~= 0 then
		node.top, node.left, node.right, node.bottom = given.top, given.left, given.right, given.bottom
	end

	if bit.band(present, PRESENT.border) ~= 0 then
		node.borderTop, node.borderRight = given.borderTop, given.borderRight
		node.borderBottom, node.borderLeft = given.borderBottom, given.borderLeft
		node.borderR, node.borderG = given.borderR, given.borderG
		node.borderB, node.borderA = given.borderB, given.borderA
	end

	if bit.band(present, PRESENT.bg) ~= 0 then
		node.bgR, node.bgG, node.bgB, node.bgA = given.bgR, given.bgG, given.bgB, given.bgA
		-- The base style may have had nothing to paint, so the style standing in for it is what
		-- says this box draws at all. Without the flag its new colour never reaches the frame.
		node.paint = 1
	end

	if bit.band(present, PRESENT.fg) ~= 0 then
		node.fgR, node.fgG, node.fgB, node.fgA = given.fgR, given.fgG, given.fgB, given.fgA
	end

	if bit.band(present, PRESENT.texture) ~= 0 then
		node.texture = given.texture
		node.u0, node.v0, node.u1, node.v1 = given.u0, given.v0, given.u1, given.v1
		node.paint = 1
	end

	if bit.band(present, PRESENT.bright) ~= 0 then
		node.bright = given.bright
	end

	if bit.band(present, PRESENT.radius) ~= 0 then
		node.radius = given.radius
	end

	if bit.band(present, PRESENT.blur) ~= 0 then
		node.blur = given.blur
	end

	if bit.band(present, PRESENT.shadow) ~= 0 then
		node.shadowX, node.shadowY, node.shadowBlur = given.shadowX, given.shadowY, given.shadowBlur
		node.shadowR, node.shadowG = given.shadowR, given.shadowG
		node.shadowB, node.shadowA = given.shadowB, given.shadowA
	end
end

--- What a node is drawn with, lit differently: a multiplier over the colours it already has, so
--- a hover style can say "brighter" instead of naming a second set of colours that has to be kept
--- in step with the first. Transparency is not a colour and is left alone.
---
--- What it is given is everything the elements above it said as well as its own, because a colour
--- is lit by every filter over it: a card that dims under the pointer dims the text and the shadows
--- inside it too, which is what putting a brightness on a box means.
---
--- Every colour a node holds is bytes, which is what the frame is given them as, so lighting one is
--- rounding a byte to a byte: what comes out is what a shader would have been handed anyway.
---@param node wonderland.Node
local function lighten(node)
	local bright = node.bright

	node.bgR = math.min(255, math.floor(node.bgR * bright + 0.5))
	node.bgG = math.min(255, math.floor(node.bgG * bright + 0.5))
	node.bgB = math.min(255, math.floor(node.bgB * bright + 0.5))
	node.borderR = math.min(255, math.floor(node.borderR * bright + 0.5))
	node.borderG = math.min(255, math.floor(node.borderG * bright + 0.5))
	node.borderB = math.min(255, math.floor(node.borderB * bright + 0.5))

	node.fgR = math.min(255, math.floor(node.fgR * bright + 0.5))
	node.fgG = math.min(255, math.floor(node.fgG * bright + 0.5))
	node.fgB = math.min(255, math.floor(node.fgB * bright + 0.5))
	node.shadowR = math.min(255, math.floor(node.shadowR * bright + 0.5))
	node.shadowG = math.min(255, math.floor(node.shadowG * bright + 0.5))
	node.shadowB = math.min(255, math.floor(node.shadowB * bright + 0.5))
end

--- Builds one node. What the elements above it said about the two things that carry further than
--- the box that said them -- how brightly it is lit, and how far what it draws is spread -- comes in
--- with it, because neither is a thing a box can answer on its own.
---@param element wonderland.Element
---@param bright number? # How brightly the elements above this one are lit, 1.0 for not at all
---@param blur number? # And how far what they draw is spread, in pixels, 0 for not at all
---@return number # The node the element became
function Screen:add(element, bright, blur)
	self.count = self.count + 1
	self:reserve(self.count)

	-- For the frame, not for the node: the arena is only replaced while a tree is being
	-- built, and this runs after that.
	local node = self.refs[self.count]
	if node == nil then error("the first node was not kept by the screen") end

	-- What it is drawn and laid out with. A style is a slot in the arena, so "which style
	-- does the pointer make this" is two numbers the element holds, and what that style
	-- says is one struct the layout reads: no table lookups by name, and no comparing
	-- strings to find out which way a box stacks.
	local flags = element.flags
	local over = 0

	if bit.band(flags, assert(PRESSED)) ~= 0 and element.activeStyle ~= 0 then
		over = element.activeStyle
	elseif bit.band(flags, assert(HOVERED)) ~= 0 and element.hoverStyle ~= 0 then
		over = element.hoverStyle
	end

	local given = styleRefs[element.baseStyle]
	if given == nil then error("the element's style is not in the arena") end

	-- The arrays are reused, so nothing is zero because it is new: every field is written
	-- from the style whether the style named it or not, which is also why a style that
	-- names nothing is a slot like any other -- the layout has one path through here.
	-- The whole style in one copy: the node's first fields are laid out as a style is, so this is
	-- the work of thirty writes in one call, and the reason the build is short enough for the
	-- recorder. Everything below is the node's own.
	ffi.copy(node, given, STYLE_COPY)

	node.element = element.index
	node.thumb = bit.band(flags, THUMB) ~= 0 and 1 or 0
	node.style = over ~= 0 and over or element.baseStyle
	node.x, node.y, node.width, node.height = 0, 0, 0, 0
	node.firstChild, node.childCount = 0, 0
	node.run, node.runId = 0, 0

	-- What this node was built from, in the few numbers that everything else about it follows
	-- from: a style is a slot, so which styles are in play, which way the element is being pointed
	-- at, what is written in it, the font it was measured in, and how far it is scrolled. The frame
	-- is compared against the last one through these rather than through the nodes, which are six
	-- times the size and mostly a copy of a style that the slot already names.
	--
	-- Everything else a node holds is derived: the colours and the cut come from the styles and the
	-- brightness, the geometry from the styles and the box it was solved in -- which follows from
	-- the elements above it, whose own records are in the same array. So two frames that agree on
	-- every record and on the window they were solved in are the same frame, and the array is one
	-- memcmp rather than one per node.
	local record = self.recordRefs[self.count]
	if record == nil then error("the first record was not kept by the screen") end

	record.style = element.baseStyle
	record.over = over
	record.flags = flags
	record.font = element.fontId
	record.maxLines = element.maxLines
	record.sliderValue = element.sliderValue
	record.min, record.max = element.min, element.max

	-- Which lines it draws is written after this, where the runs are known: what is said here is that
	-- it draws none, which is what a node that stopped drawing text has to say rather than keeping
	-- the one the frame before it had.
	record.runId, record.valueRunId = 0, 0

	-- A box that scrolls shows only what is inside it: how far its content is moved up is the
	-- app's, and snapped to a whole pixel so the text in it stays crisp.
	node.scrolls = bit.band(element.flags, SCROLLS) ~= 0 and 1
	or (bit.band(element.flags, CLIPS) ~= 0 and 2 or 0)
	node.scroll = snap(element.scrollOffset)

	-- How far it is scrolled is kept by the record as well, and is read from the node rather than
	-- from the element: what a box does follows from the snapped number, not from the one it was
	-- snapped from.
	record.scroll = node.scroll

	-- A bar is taken out of the content rather than drawn over it, so nothing is under the strip it
	-- is in. A box that does not scroll has no bar, whatever its style says -- and no bar is
	-- written for it either, since the nodes the frame is not longer than keep theirs.
	if node.scrolls == 1 then
		local bar = self.bars[self.count - 1]

		bar.max = 0
		bar.width, bar.least = given.barWidth, given.barLeast
		bar.r, bar.g, bar.b, bar.a = given.barR, given.barG, given.barB, given.barA

		if bar.width > 0 then
			node.paddingRight = node.paddingRight + bar.width
		end
	end

	-- A style kept for the pointer stands in for the base one and says what it names: what it
	-- does not name is what the base style says, so a hover style that only names a background
	-- leaves the size, the padding and the direction alone. It is written after the base style
	-- rather than before it, because what it says is what wins.
	local worn = over ~= 0 and styleRefs[over]

	if worn then
		node.styleFlags = bit.bor(node.styleFlags, bit.band(worn.flags, 0xffff))
		applyOver(worn, node)
	end

	-- A blur is what the nearest element that named one says, nought included: an element inside a
	-- blurred one is spread by it, and one that wants out of it says `:blur("none")`. There is no
	-- multiplying two blurs together, so it is taken whole rather than carried like a brightness.
	local spread = nil

	if worn and bit.band(worn.flags, assert(PRESENT.blur)) ~= 0 then
		spread = worn.blur
	elseif bit.band(given.flags, assert(PRESENT.blur)) ~= 0 then
		spread = given.blur
	end

	local chosenBlur = spread or blur
	node.blur = chosenBlur or 0

	-- Brightness is not a field of the frame's own: it is applied to the colours the node ends up
	-- with, whichever style said it, over and above what the elements above it said -- a brightness
	-- is a filter, and a filter over a filtered box filters it again. The product is what the node
	-- keeps, so that its children carry it further.
	bright = (node.bright or 1.0) * (bright or 1.0)
	node.bright = bright

	if bright ~= 1.0 then
		lighten(node)
	end

	return self.count
end

--- A line of text is the size of the line it measured into, unless the style named a size
--- of its own, and the run is kept for the quad pass to draw the glyphs of. Kept out of
--- `add` because only a text element reaches it, and because a trace of a function this
--- long is one the recorder gives up on -- and a trace it gives up on is a loop that runs
--- a reference allocation at a time.
---@param screen wonderland.Layout.Screen
---@param node wonderland.Node
---@param index number
---@param run wonderland.font.Run
local function sizeToRun(screen, node, index, run)
	screen.runs[index] = run
	screen.runViews[index - 1] = run.view
	node.run, node.runId = index, run.id

	-- What the frame was built from remembers the line by what the font measured, not by where this
	-- frame put it: a run is cached by the text and the font, so the same text measured again is the
	-- same run, and a line that changed is a different one.
	local record = screen.recordRefs[index]
	if record == nil then error("the record of the measured line is missing") end
	record.runId = run.id

	if bit.band(node.styleFlags, WIDTH) == 0 then
		node.widthUnit, node.wantWidth = assert(ABS), assert(run.width)
	end

	if bit.band(node.styleFlags, HEIGHT) == 0 then
		node.heightUnit, node.wantHeight = assert(ABS), assert(run.height)
	end
end

--- The children of a node, written to the slots they take on the build's stack.
---
--- The stack is last in first out, so the run is filled back to front: the first child is the last
--- written, which is the one taken off it first -- the order a recursive walk would have added them
--- in. The chain is walked once and each child written straight to its slot, rather than walked into
--- a run of its own and then walked again. A loop of its own rather than one in the walk of the
--- tree, because a loop inside a loop is the one the recorder leaves in its root trace.
---@param screen wonderland.Layout.Screen
---@param node number # The node the children belong to
---@param firstChild number # The first child slot of the node
---@param top number # Where the stack ends before them
---@param count number # How many children it has
---@param child number # The first of them, by element index
---@return number # Where the stack ends after them
local function pushChildren(screen, node, firstChild, top, count, child)
	local buildElement = screen.buildElement
	local buildParent, buildSlot = screen.buildParent, screen.buildSlot

	for at = 1, count do
		local next = top + count - at + 1

		buildElement[next] = child
		buildParent[next] = node
		buildSlot[next] = firstChild + at - 1
		child = pointers[child].nextSibling
	end

	return top + count
end

--- Builds the nodes for an element tree, depth first, and the runs of child indices that
--- go with them.
---
--- The tree is walked with the same stack the solve uses: a call a level is a level the recorder
--- has to unroll, and a tree deep enough for an album is deeper than it will. What a node hands
--- down to its children -- the text colour, the font, the brightness and the blur -- is read
--- from the node it handed them down from, since a node holds all four and they do not change
--- while its tree is built.
---@param element wonderland.Element
---@param fgR number? # What the elements above this one draw text in
---@param fgG number?
---@param fgB number?
---@param fgA number?
---@param font number? # And the font they draw it with
---@param bright number? # And how brightly they are lit, which a brightness under them adds to
---@param blur number? # And how far they spread what they draw, which a blur under them replaces
---@return number # The node the element became
function Screen:build(element, fgR, fgG, fgB, fgA, font, bright, blur)
	local refs = self.refs
	local buildElement = self.buildElement
	local buildParent, buildSlot = self.buildParent, self.buildSlot
	local childIndices = self.childIndices

	-- What the root is handed is the view's, which is nothing in every frame a screen is built
	-- from a view. A frame with no node above it is the root.
	local topFgR, topFgG, topFgB, topFgA = fgR, fgG, fgB, fgA
	local topFont, topBright, topBlur = font, bright, blur

	local top = 1
	buildElement[1] = element.index
	buildParent[1] = 0
	buildSlot[1] = 0

	local root = 0

	while top > 0 do
		local elementIndex = buildElement[top]
		local parentNode = buildParent[top]
		local slot = buildSlot[top]
		top = top - 1

		local entry = pointers[elementIndex]
		if entry == nil then error("an element on the build stack is gone") end

		if parentNode ~= 0 then
			local parent = refs[parentNode]
			if parent == nil then error("the parent node is missing") end
			fgR, fgG, fgB, fgA = parent.fgR, parent.fgG, parent.fgB, parent.fgA
			font, bright, blur = parent.font, parent.bright, parent.blur
		else
			fgR, fgG, fgB, fgA = topFgR, topFgG, topFgB, topFgA
			font, bright, blur = topFont, topBright, topBlur
		end

		local node = self:add(entry, bright, blur)

		if slot ~= 0 then
			childIndices[slot - 1] = node
		else
			root = node
		end

		local made = refs[node]
		if made == nil then error("the node just built is missing") end

		-- Text properties are inherited; everything else is not, because a background belongs
		-- to the box that has it rather than to everything inside it.
		if made.fgA == 0 then
			made.fgR, made.fgG, made.fgB, made.fgA = fgR or 0, fgG or 0, fgB or 0, fgA or 0
		end

		-- The font a line is drawn in is the one it was measured in. It is resolved from the
		-- base style rather than the one the pointer picked, because that is the font the run
		-- was measured with: a style that changes it would be drawing glyphs baked for
		-- another one.
		local base = styleRefs[entry.baseStyle]
		if base == nil then error("the element's base style is not in the arena") end
		local named = base.font ~= 0 and base.font or entry.fontId
		made.font = (named ~= 0 and named or font or 0) + 1

		-- Most elements draw no line at all, so the walk for one is only made when there is
		-- one to find.
		local measured = runs[entry.run]

		if measured ~= nil then
			sizeToRun(self, made, node, measured)
		end

		-- A field that is as tall as what is typed into it: the height its style gave it is not
		-- what the box is, what has been typed into it is -- up to the lines it is held to, which
		-- is the last of it that shows. The value was measured with everything else the frame
		-- draws, in the font it is drawn in, so the box comes out exactly as tall as the text in it.
		local valueRun = runs[entry.valueRun]

		if valueRun ~= nil then
			local record = self.recordRefs[node]
			if record == nil then error("the node's record is missing") end
			record.valueRunId = valueRun.id
		end

		if valueRun ~= nil and bit.band(entry.flags, GROWS) ~= 0 then
			local lines = valueRun.lineCount
			local most = entry.maxLines

			if most > 0 and lines > most then
				lines = most
			end

			made.heightUnit, made.wantHeight = ABS, valueRun.height * lines / valueRun.lineCount
			+ made.paddingTop + made.paddingBottom + made.borderTop + made.borderBottom
		end

		local firstChild = self.childCount + 1
		local count = entry.childCount

		self.childCount = self.childCount + count
		made.firstChild = firstChild
		made.childCount = count

		if count > 0 then
			top = pushChildren(self, node, firstChild, top, count, entry.childFirst)
		end
	end

	return root
end

-- The phases a level of the solve goes through, in the order a node goes through them. A walk of
-- the tree is the loop below over one of these a slot, rather than a call a node.
local ENTER, ASK, SOLVE, SIZE, PLACE, NUB, NUDGE, SCROLL, SHIFT, DONE = 0, 1, 2, 3, 4, 5, 6, 7, 8, 9

--- Solves the screen, from the root down, with the tree as a stack of slots.
---
--- A tree a screen is laid out from is deeper than the recorder will unroll, and a recursive walk
--- of it is a walk the recorder gives up on -- "register coalescing too complex", on a side trace
--- that is still holding every level's numbers -- and one it gives up on runs in the interpreter,
--- where every field of a node is a C call. So a level of the walk is a slot in an array and the
--- walk is one loop. Every phase does the work of one node or one child of a node, so a node with
--- a hundred children is still a hundred small steps of the same loop, and there is no loop
--- inside the loop to give the recorder an inner loop it cannot trace.
---
--- The phases, in the order a node goes through them:
---
---   0  size it, and remember the box it was given        (a child of an invisible node stops here)
---   1  add up what its children ask for along the main axis
---   2  solve each child, in order
---   3  add up what the children came out as, for the free space
---   4  place each child
---   5  place a slider's nub where the value says
---   6  clamp the scroll, and work out how far the content moves
---   7  move each child of a scrolling box by that much
---   8  write the node's own box, and pop it
---@param screen wonderland.Layout.Screen
---@param root number
---@param width number
---@param height number
local function solveTree(screen, root, width, height)
	local refs = screen.refs
	local childIndices = screen.childIndices
	local bars = screen.bars
	local sIndex = screen.solveIndex
	local sPhase = screen.solvePhase
	local sCursor = screen.solveCursor
	local sParentWidth, sParentHeight = screen.solveParentWidth, screen.solveParentHeight
	local sMain, sMainSet, sMainRow = screen.solveMain, screen.solveMainSet, screen.solveMainRow
	local sRow = screen.solveRow
	local sWidth, sHeight = screen.solveWidth, screen.solveHeight
	local sContentWidth, sContentHeight = screen.solveContentWidth, screen.solveContentHeight
	local sContainerMain, sContainerCross = screen.solveContainerMain, screen.solveContainerCross
	local sAuto = screen.solveAuto
	local sTotalMain = screen.solveTotalMain
	local sVisible, sAutoCount = screen.solveVisible, screen.solveAutoCount
	local sOffset, sSpacing, sPlaced = screen.solveOffset, screen.solveSpacing, screen.solvePlaced
	local sAux = screen.solveAux

	local top = 1
	sIndex[1] = root
	sPhase[1] = ENTER
	sParentWidth[1] = width
	sParentHeight[1] = height
	sMainSet[1] = 0
	sMainRow[1] = 0

	while top > 0 do
		local phase = sPhase[top]
		local index = sIndex[top]
		local node = refs[index]
		if node == nil then error("a node on the solve stack is missing") end

		if phase == ENTER then
			if node.visible == 0 then
				node.x, node.y, node.width, node.height = 0, 0, 0, 0
				top = top - 1
			else
				local isRow = node.direction == 0

				if sMainSet[top] ~= 0 then
					-- The size is given along the axis the parent stacks on, which is not
					-- necessarily the axis this node stacks its own children on.
					local mainOverride = sMain[top] --[[@as number]]

					if sMainRow[top] ~= 0 then
						node.widthUnit, node.wantWidth = ABS, mainOverride
					else
						node.heightUnit, node.wantHeight = assert(ABS), assert(mainOverride)
					end
				end

				local availableWidth = sParentWidth[top] - node.marginLeft - node.marginRight
				local availableHeight = sParentHeight[top] - node.marginTop - node.marginBottom

				local frameWidth = node.widthUnit == AUTO and availableWidth
				or (node.widthUnit == REL and node.wantWidth * availableWidth)
				or node.wantWidth

				local frameHeight = node.heightUnit == AUTO and availableHeight
				or (node.heightUnit == REL and node.wantHeight * availableHeight)
				or node.wantHeight

				local borderWidth = node.borderLeft + node.borderRight
				local borderHeight = node.borderTop + node.borderBottom
				local contentWidth = frameWidth - node.paddingLeft - node.paddingRight - borderWidth
				local contentHeight = frameHeight - node.paddingTop - node.paddingBottom - borderHeight

				sWidth[top], sHeight[top] = frameWidth, frameHeight
				sContentWidth[top], sContentHeight[top] = contentWidth, contentHeight
				sContainerMain[top] = isRow and contentWidth or contentHeight
				sContainerCross[top] = isRow and contentHeight or contentWidth
				sRow[top] = isRow and 1 or 0
				sCursor[top] = 0
				sTotalMain[top] = 0
				sVisible[top] = 0
				sAutoCount[top] = 0
				sPhase[top] = ASK
			end
		elseif phase == ASK then
			-- What the children ask for along the main axis, and how many of them want whatever
			-- is left over.
			local cursor = sCursor[top]
			local count = node.childCount
			local isRow = sRow[top] ~= 0

			if cursor < count then
				local child = refs[childIndices[node.firstChild + cursor - 1]]
				if child == nil then error("a child node is missing") end

				if child.position ~= 1 then
					local childUnit = isRow and child.widthUnit or child.heightUnit

					if childUnit == 3 then
						sAutoCount[top] = sAutoCount[top] + 1
					else
						local childWant = isRow and child.wantWidth or child.wantHeight
						sTotalMain[top] = sTotalMain[top]
						+ (childUnit == 2 and childWant * sContainerMain[top] or childWant)
						sVisible[top] = sVisible[top] + 1
					end
				end

				sCursor[top] = cursor + 1
			else
				local totalGaps = math.max(0, count - 1) * node.gap
				local remaining = sContainerMain[top] - sTotalMain[top] - totalGaps
				local autoCount = sAutoCount[top]

				-- What is left for the children that asked for what is left is never less than
				-- nothing: a box cannot be a negative number of pixels wide, and one that is comes
				-- out drawn inside out -- the line after it is drawn on top of it, which is a screen
				-- that reads as a rendering fault rather than as a box with no room in it. A row of
				-- children that ask for more than the row has is a row with nothing left over, and
				-- the ones that asked for a share of it get none.
				sAuto[top] = autoCount > 0 and math.max(0, remaining / autoCount) or 0
				sCursor[top] = 0
				sPhase[top] = SOLVE
			end
		elseif phase == SOLVE then
			local cursor = sCursor[top]
			local count = node.childCount
			local isRow = sRow[top] ~= 0

			if cursor < count then
				local childIndex = childIndices[node.firstChild + cursor - 1]
				local child = refs[childIndex]
				if child == nil then error("a child node is missing") end
				local childUnit = isRow and child.widthUnit or child.heightUnit
				local next = top + 1

				sIndex[next] = childIndex
				sPhase[next] = ENTER
				sParentWidth[next] = sContentWidth[top]
				sParentHeight[next] = sContentHeight[top]
				sMainRow[next] = isRow and 1 or 0

				if childUnit == AUTO then
					sMain[next] = sAuto[top]
					sMainSet[next] = 1
				else
					sMainSet[next] = 0
				end

				sCursor[top] = cursor + 1
				top = next
			else
				sTotalMain[top] = 0
				sVisible[top] = 0
				sCursor[top] = 0
				sPhase[top] = SIZE
			end
		elseif phase == SIZE then
			local cursor = sCursor[top]
			local count = node.childCount
			local isRow = sRow[top] ~= 0

			if cursor < count then
				local child = refs[childIndices[node.firstChild + cursor - 1]]
				if child == nil then error("a child node is missing") end

				if (child.width > 0 or child.height > 0) and child.position ~= 1 then
					local childMainMargin = isRow and (child.marginLeft + child.marginRight)
					or (child.marginTop + child.marginBottom)

					sTotalMain[top] = sTotalMain[top]
					+ (isRow and child.width or child.height) + childMainMargin
					sVisible[top] = sVisible[top] + 1
				end

				sCursor[top] = cursor + 1
			else
				local visibleChildren = sVisible[top]
				local totalGaps = math.max(0, visibleChildren - 1) * node.gap
				local freeSpace = sContainerMain[top] - (sTotalMain[top] + totalGaps)
				local offset = 0
				local spacing = node.gap

				if node.justify == 1 then
					offset = freeSpace / 2
				elseif node.justify == 2 then
					offset = freeSpace
				elseif node.justify == 3 and count > 1 then
					spacing = spacing + freeSpace / (count - 1)
				elseif node.justify == 4 and count > 0 then
					local unit = freeSpace / count
					offset = unit / 2
					spacing = spacing + unit
				end

				sOffset[top], sSpacing[top] = offset, spacing
				sPlaced[top] = 0
				sCursor[top] = 0
				sPhase[top] = PLACE
			end
		elseif phase == PLACE then
			local cursor = sCursor[top]
			local count = node.childCount
			local isRow = sRow[top] ~= 0

			if cursor < count then
				local child = refs[childIndices[node.firstChild + cursor - 1]]
				if child == nil then error("a child node is missing") end
				local shown = child.width > 0 or child.height > 0

				if shown and child.position == 1 then
					-- At the parent's content origin, moved by its own offset.
					if isRow then
						child.x = snap(node.paddingLeft + node.borderLeft + child.x)
						child.y = snap(node.paddingTop + node.borderTop + child.y)
					else
						child.y = snap(node.paddingTop + node.borderTop + child.y)
						child.x = snap(node.paddingLeft + node.borderLeft + child.x)
					end
				elseif shown then
					local placed = sPlaced[top] + 1
					sPlaced[top] = placed
					local last = placed == sVisible[top]

					local offset = sOffset[top]
					local mainPos = offset + (isRow and node.paddingLeft + node.borderLeft or node.paddingTop + node.borderTop)
					local childMain = (isRow and child.x or child.y) + mainPos

					if isRow then
						child.x = snap(childMain)
					else
						child.y = snap(childMain)
					end

					offset = offset + (isRow and child.width or child.height)
					+ (last and 0 or sSpacing[top])
					sOffset[top] = offset

					local crossOffset = (isRow and node.paddingTop + node.borderTop or node.paddingLeft + node.borderLeft)
					+ (isRow and child.y or child.x)
					local childCrossMargin = isRow and (child.marginTop + child.marginBottom)
					or (child.marginLeft + child.marginRight)
					local cross = crossOffset

					if node.align == 1 then
						cross = crossOffset
						+ (sContainerCross[top] - (isRow and child.height or child.width) - childCrossMargin) / 2
					elseif node.align == 2 then
						cross = crossOffset + sContainerCross[top]
						- (isRow and child.height or child.width) - childCrossMargin
					end

					if isRow then
						child.y = snap(cross)
					else
						child.x = snap(cross)
					end
				end

				sCursor[top] = cursor + 1
			else
				sCursor[top] = 0
				sPhase[top] = NUB
			end
		elseif phase == NUB then
			-- A slider's nub is a child of it, and is put where the value is rather than where the
			-- layout stacked it: it travels across the box less its own size, which is what makes
			-- the ends of the box the ends of the slider, and along the axis the slider stacks on
			-- -- a slider that stacks down is one that is dragged up and down. The value is the
			-- app's, so a nub whose value did not move stays where the last frame put it, and a
			-- nub of a box that is not a slider stays where the layout put it.
			local slid = pointers[node.element]

			if slid ~= nil and bit.band(slid.flags, SLIDE) ~= 0 and node.childCount > 0 then
				local range = slid.max - slid.min
				local at1 = range ~= 0 and (slid.sliderValue - slid.min) / range or 0

				sAux[top] = at1 < 0 and 0 or (at1 > 1 and 1 or at1)
				sCursor[top] = 0
				sPhase[top] = NUDGE
			else
				sPhase[top] = SCROLL
			end
		elseif phase == NUDGE then
			local cursor = sCursor[top]
			local count = node.childCount
			local isRow = sRow[top] ~= 0

			if cursor < count then
				local child = refs[childIndices[node.firstChild + cursor - 1]]
				if child == nil then error("a child node is missing") end

				if child.thumb ~= 0 then
					local size = isRow and child.width or child.height
					local travel = sContainerMain[top] - size

					if travel < 0 then
						travel = 0
					end

					if isRow then
						child.x = snap(node.paddingLeft + node.borderLeft + sAux[top] * travel)
					else
						child.y = snap(node.paddingTop + node.borderTop + sAux[top] * travel)
					end
				end

				sCursor[top] = cursor + 1
			else
				sPhase[top] = SCROLL
			end
		elseif phase == SCROLL then
			-- What is scrolled is shifted, and its own children come with it: their places are
			-- relative to it, so moving it moves the lot. How far it is shifted is what the
			-- content came out to less what the box shows -- which is only known once every child
			-- is placed -- so an offset past the end of the content draws the end rather than a
			-- hole. What the app keeps is its own.
			if node.scrolls == 1 then
				local most = math.max(0, sOffset[top] - sContainerMain[top])

				-- Both ends, not just the far one: an offset below the start would put the content
				-- below the box and the thumb above it, and a thumb above its box is a bar that
				-- walks out of the pane as it is scrolled -- which is what a bar that would not
				-- stay put looked like.
				local scroll = math.min(math.max(node.scroll, 0), most)

				-- Kept, not just used: the bar is drawn from this, and an offset the app is still
				-- holding would walk the thumb out of the box its content was correctly clamped
				-- inside.
				node.scroll = scroll
				bars[index - 1].max = most

				if scroll > 0 then
					sAux[top] = scroll
					sCursor[top] = 0
					sPhase[top] = SHIFT
				else
					sPhase[top] = DONE
				end
			else
				sPhase[top] = DONE
			end
		elseif phase == SHIFT then
			local cursor = sCursor[top]
			local count = node.childCount
			local isRow = sRow[top] ~= 0

			if cursor < count then
				local child = refs[childIndices[node.firstChild + cursor - 1]]
				if child == nil then error("a child node is missing") end

				if isRow then
					child.x = child.x - sAux[top]
				else
					child.y = child.y - sAux[top]
				end

				sCursor[top] = cursor + 1
			else
				sPhase[top] = DONE
			end
		else
			local x = node.marginLeft
			local y = node.marginTop

			if node.position == 1 then
				if node.left ~= 0 then
					x = x + node.left
				elseif node.right ~= 0 then
					x = x - node.right
				end

				if node.top ~= 0 then
					y = y + node.top
				elseif node.bottom ~= 0 then
					y = y - node.bottom
				end
			end

			node.width, node.height = sWidth[top], sHeight[top]
			node.x, node.y = snap(x), snap(y)
			top = top - 1
		end
	end
end

--- The C solve: the same tree, solved directly on the nodes. The slider inputs are read
--- from the live elements just before the call because the frame's records keep them as
--- float32, while the arithmetic reads the doubles the element holds.
---@param screen wonderland.Layout.Screen
---@param root number
---@param width number
---@param height number
local function solveNativeTree(screen, root, width, height)
	local refs = screen.refs
	local nodes = screen.nodes
	local sliders = screen.solveSliders
	local sliderRefs = screen.solveSliderRefs
	local count = screen.count

	for at = 1, count do
		local node = refs[at]
		if node == nil then error("a node on the solve stack is missing") end
		local element = pointers[node.element]
		local slider = sliderRefs[at]
		if slider == nil then error("the slider scratch is missing") end

		if element ~= nil and bit.band(element.flags, SLIDE) ~= 0 then
			slider.slide = 1
			slider.value, slider.min, slider.max = element.sliderValue, element.min, element.max
		else
			slider.slide = 0
		end
	end

	if nativeSolve == nil then error("the native solver was not loaded") end
	nativeSolve(nodes, screen.childIndices, screen.bars, sliders, screen.solveLevels, root,
		width, height, screen.capacity)
end

--- What the pointer is doing, worked out from the boxes the solve produced: everything the
--- point is inside is hovered, so an element that has a box around others is hovered with them,
--- and everything it is inside while the button is held is pressed.
---
--- Returns whether any of them is drawn differently for it, which is what says the screen has
--- to be built again: a style that only changes what an element looks like still changes the
--- frame, and the frame is what the gpu is given or not given. Along with it comes what the set
--- is, as numbers that change when the set does: a pointer moving within one element hovers the
--- same boxes, which is what says a frame is not owed for it.
---@param screen wonderland.Layout.Screen
---@param index number
---@param x number
---@param y number
---@param parentX number
---@param parentY number
---@param pressed boolean
---@return boolean marked
---@return number hoverKey
---@return number hoverTag
local function markNode(screen, index, x, y, parentX, parentY, pressed)
	local refs = screen.refs
	local childIndices = screen.childIndices
	local markIndex, markX, markY, markZ = screen.markIndex, screen.markX, screen.markY, screen.markZ
	local hitElements, hitZs, hitOrders = screen.markHitElement, screen.markHitZ, screen.markHitOrder
	local hitStyles = screen.markHitStyles

	-- The walk is a stack of nodes rather than a call a level, for the same reason the solve is:
	-- a call a node is a level the recorder unrolls, and a tree of an album is deeper than it
	-- will. What a node marks is its own, so the order the nodes are visited in does not matter.
	local top = 1
	markIndex[1] = index
	markX[1] = parentX
	markY[1] = parentY
	markZ[1] = 0

	-- Each box the pointer is inside is held until the walk has run: a box that takes the pointer
	-- covers everything painted below it, and which box that is is only known once every box has
	-- been seen. The order is the painter's -- a node and its children before its next sibling --
	-- so a z and an order say what is painted over what.
	local hits = 0
	local order = 0
	local blockZ, blockOrder = 0, 0

	while top > 0 do
		local nodeIndex = markIndex[top]
		local givenX, givenY, givenZ = markX[top], markY[top], markZ[top]
		top = top - 1

		local node = refs[nodeIndex]
		if node == nil then error("a node in the pointer walk is missing") end
		local absX, absY = givenX + node.x, givenY + node.y
		local z = node.zIndex > givenZ and node.zIndex or givenZ
		order = order + 1

		local inside = x >= absX and x <= absX + node.width and y >= absY and y <= absY + node.height

		-- What a box that scrolls has scrolled out of it is not drawn, hovered, or pressed either.
		if node.scrolls == 0 or inside then
			local count = node.childCount

			if count > 0 then
				local first = node.firstChild

				for at = count - 1, 0, -1 do
					top = top + 1
					markIndex[top] = childIndices[first + at - 1]
					markX[top] = absX
					markY[top] = absY
					markZ[top] = z
				end
			end

			if node.visible ~= 0 and inside then
				local element = pointers[node.element]
				if element == nil then error("the element of a node is missing") end

				if bit.band(element.flags, BLOCKS) ~= 0
				and (blockOrder == 0 or z > blockZ or (z == blockZ and order > blockOrder)) then
					blockZ, blockOrder = z, order
				end

				hits = hits + 1
				hitElements[hits] = node.element
				hitZs[hits] = z
				hitOrders[hits] = order
				hitStyles[hits] = bit.bor(element.hoverStyle ~= 0 and 1 or 0, pressed and element.activeStyle ~= 0 and 2 or 0)
			end
		end
	end

	-- The set the pointer hovers, as numbers rather than a table of elements: what says the next
	-- move is a move within the same boxes is a comparison of these, which costs nothing a frame.
	-- The elements themselves are kept in the order the painter reaches them, which is what a
	-- frame marks the next one from without solving to find out what is under the pointer again.
	local marked = false
	local hoverCount, hoverSum, hoverTag = 0, 0, 0
	local hovered = screen.pointerHovered

	for at = 1, hits do
		local z, atOrder = hitZs[at], hitOrders[at]

		-- What is painted above a box that takes the pointer is still reached -- the box itself,
		-- the panel it holds, anything over either -- and what is painted below it is not.
		if blockOrder == 0 or not (z < blockZ or (z == blockZ and atOrder < blockOrder)) then
			local handle = hitElements[at]
			local element = pointers[handle]
			if element == nil then error("a hit element is missing") end

			-- The styles an element keeps for the pointer are its own, and whether one of them is
			-- used for the state it is in is what a second build would change.
			if bit.band(hitStyles[at], 3) ~= 0 then
				marked = true
			end

			wonderlandElement.hovering(element, true)

			if pressed then
				wonderlandElement.pressing(element, true)
			end

			hoverCount = hoverCount + 1
			hoverSum = hoverSum + handle
			hoverTag = bit.bxor(hoverTag, handle)
			hovered[hoverCount] = handle
		end
	end

	screen.hoverCount = hoverCount

	return marked, hoverCount * 0x100000000 + hoverSum, hoverTag
end

--- The pointer walk in C: the same boxes and marks, over the FFI arrays directly. The
--- element arena's blocks and count are read here, since C has no table to dereference.
---@param screen wonderland.Layout.Screen
---@param index number
---@param x number
---@param y number
---@param parentX number
---@param parentY number
---@param pressed boolean
---@return boolean marked
---@return number hoverKey
---@return number hoverTag
local function markNativeTree(screen, index, x, y, parentX, parentY, pressed)
	if nativeMark == nil then error("the native pointer walk was not loaded") end

	local out = screen.markOut
	nativeMark(screen.nodes, screen.childIndices, wonderlandElement.blockPtrs,
		wonderlandElement.count(), screen.markIndex, screen.markX, screen.markY, screen.markZ,
		screen.markHitElement, screen.markHitZ, screen.markHitOrder, screen.markHitStyles,
		screen.pointerHovered, out, index, x, y, parentX, parentY, pressed and 1 or 0,
		screen.capacity)

	screen.hoverCount = out[1]

	return out[0] ~= 0, out[2], out[3]
end

--- Solves the screen, and works out whether anything about it actually changed.
---
--- What a frame was built from is one flat array of plain data -- a record a node, holding the
--- styles in play, what the element says and what is written in it -- so "is this the same screen
--- as last time" is a comparison of memory, and an app that repainted because something *might*
--- have changed pays for the layout and nothing else. What the gpu was given is kept alongside.
---
--- The window is part of it because every box that is a share of the space follows from it, and
--- the count is, because a screen of fewer boxes than the last one is not the same screen.
---
--- A solve made part of the way through a frame is not that frame: the pointer's state is worked
--- out from the boxes a solve produced, and a screen where something is drawn differently for the
--- pointer is solved again. The first of those must not be what the frame is compared against,
--- or every frame would look like a change of the one before it.
---@param width number
---@param height number
---@param provisional boolean? # A solve that is not the frame the gpu will be given
---@return wonderland.Layout.Screen
function Screen:solve(width, height, provisional)
	if self.root ~= 0 then
		if nativeSolve ~= nil and not DISABLE_NATIVE
			and (FORCE_NATIVE or NATIVE_SOLVE_UNDER_JIT or not jit.status()) then
			solveNativeTree(self, self.root, width, height)
		else
			solveTree(self, self.root, width, height)
		end
	end

	if provisional then
		return self
	end

	local bytes = self.count * RECORD_SIZE
	local same = bytes > 0 and ffi.C.memcmp(self.lastRecords, self.records, bytes) == 0

	if DIFF_DEBUG then
		print(string.format("solve: count %d/%d, %dx%d/%dx%d, %d bytes of records, same %s", self.count,
		self.lastCount, width, height, self.lastWidth, self.lastHeight, bytes, tostring(same)))
	end

	self.changed = self.count ~= self.lastCount
	or self.childCount ~= self.lastChildren
	or width ~= self.lastWidth
	or height ~= self.lastHeight
	or not same

	if self.changed then
		ffi.copy(self.lastRecords, self.records, bytes)
		self.lastCount, self.lastChildren = self.count, self.childCount
		self.lastWidth, self.lastHeight = width, height
	end

	return self
end

---@param element wonderland.Element
---@return number
--- How many elements a tree holds, which is what room is taken for before it is walked.
---
--- A tree is walked once per element, so it is no deeper than the elements the frame made: a walk
--- that goes deeper than that is a tree that holds itself, which is what an element kept from an
--- earlier frame and linked in again comes to -- it points at whatever the slot it is in holds now,
--- and that element is one of this frame's. See the walk in `wonderland.plugin.Text`, which is where
--- a tree of a frame that draws text is caught.
---
--- The walk is over a stack of elements rather than calls, since a count made a frame is one the
--- recorder gives up on when it is a call a level. It carries no depth: an element is counted once
--- and a tree of this frame's elements cannot hold more than the arena does, so a walk that passes
--- the arena has gone round a tree that holds itself.
local countStack, countStackCapacity = ffi.new("uint32_t[?]", 256), 256

---@param element wonderland.Element
---@param limit number # The most elements the frame made, which is the most a tree can hold
---@return number
local function countElements(element, limit)
	if countStackCapacity < limit * 2 + 8 then
		local capacity = countStackCapacity

		while capacity < limit * 2 + 8 do
			capacity = capacity * 2
		end

		countStack = ffi.new("uint32_t[?]", capacity)
		countStackCapacity = capacity
	end

	local stack = countStack
	local top = 0

	if element.childFirst ~= 0 then
		top = 1
		stack[1] = element.childFirst
	end

	local total = 1

	while top > 0 do
		local handle = stack[top]
		top = top - 1
		total = total + 1

		if total > limit then
			error("The element tree holds itself: an element was laid out in a frame later than the one "
			.. "it was made in. An element is built by the view and used in the repaint it was built "
			.. "for -- one kept from an earlier frame points at whatever the slot it is in holds now",
			0)
		end

		local held = pointers[handle]
		if held == nil then error("an element in the count walk is missing") end
		local sibling = held.nextSibling

		if sibling ~= 0 then
			top = top + 1
			stack[top] = sibling
		end

		local child = held.childFirst

		if child ~= 0 then
			top = top + 1
			stack[top] = child
		end
	end

	return total
end

--- Builds the nodes with the Lua walk: what the JIT compiles a frame's build to, and the
--- reference the native build is compared against.
---@param screen wonderland.Layout.Screen
---@param element wonderland.Element
---@return number # The root node
local function buildLuaTree(screen, element)
	-- The style array is taken again here, since a screen built a moment ago may have
	-- interned a style it did not have and moved it.
	styleArena = style.arena
	styleRefs = style.refs

	-- Room is taken before anything is written: growing the array moves it, and a node
	-- held across the move would be written into memory that is no longer the screen.
	screen:reserve(countElements(element, wonderlandElement.count()))

	screen.count = 0
	screen.childCount = 0
	screen.root = screen:build(element, nil, nil, nil, nil, nil)

	return screen.root
end

--- Builds the nodes with the C build: the same nodes, records, bars and child indices,
--- with the screen's runs mapping filled by a small Lua pass over the text nodes the C
--- build reports (C cannot write a Lua table). The node and child counts live in Lua
--- fields C cannot write, so the build returns them through its scratch array.
---@param screen wonderland.Layout.Screen
---@param element wonderland.Element
---@return number # The root node
local function buildNativeTree(screen, element)
	if nativeBuild == nil then error("the native build was not loaded") end

	styleArena = style.arena
	styleRefs = style.refs

	local elementCount = wonderlandElement.count()
	screen:reserve(countElements(element, elementCount))

	screen.count = 0
	screen.childCount = 0

	local out = screen.buildOut
	nativeBuild(screen.nodes, screen.childIndices, screen.bars, screen.records,
		styleArena, wonderlandElement.blockPtrs, wonderlandElement.runInfo,
		wonderlandElement.runCount(), element.index, elementCount,
		screen.buildElement, screen.buildParent, screen.buildSlot,
		out, screen.runNodes, screen.runHandles, screen.capacity)

	local count, childCount, root, runCount = out[0], out[1], out[2], out[3]
	screen.count = count
	screen.childCount = childCount
	screen.root = root

	local runNodes, runHandles = screen.runNodes, screen.runHandles
	local screenRuns, runViews = screen.runs, screen.runViews

	for at = 1, runCount do
		local node, run = runNodes[at - 1], runs[runHandles[at - 1]]
		if run == nil then error("a measured line of the frame is missing") end

		screenRuns[node] = run
		runViews[node - 1] = run.view
	end

	return root
end

---@param element wonderland.Element
---@return number # The root node
function Screen:fromElement(element)
	if nativeBuild ~= nil and not DISABLE_NATIVE
		and (FORCE_NATIVE or NATIVE_BUILD_UNDER_JIT or not jit.status()) then
		return buildNativeTree(self, element)
	end

	return buildLuaTree(self, element)
end

--- What is under the pointer, and whether it is drawn differently for it. What it marked is left
--- in `pointerHovered`, in the order the painter reaches it, which is what a frame marks the next
--- one from: see `Layout:refreshView`.
---@param x number
---@param y number
---@param pressed boolean
---@return boolean marked # Whether any element it marked has a style for that state
---@return number hoverKey # Which elements it marked, as numbers that change when the set does
---@return number hoverTag
function Screen:markPointer(x, y, pressed)
	if self.count == 0 then
		self.hoverCount = 0

		return false, 0, 0
	end

	if nativeMark ~= nil and not DISABLE_NATIVE
		and (FORCE_NATIVE or NATIVE_MARK_UNDER_JIT or not jit.status()) then
		return markNativeTree(self, self.root, x, y, 0, 0, pressed)
	end

	return markNode(self, self.root, x, y, 0, 0, pressed)
end

---@param index number
---@return wonderland.Node
function Screen:node(index)
	local node = self.refs[index]
	if node == nil then error("no node was built at that index") end
	return node
end

---@param index number
---@param child number # Which child, from one
---@return wonderland.Node
function Screen:child(index, child)
	local node = self.refs[index]
	if node == nil then error("no node was built at that index") end

	local found = self.refs[self.childIndices[node.firstChild + child - 2]]
	if found == nil then error("no child node was built at that index") end
	return found
end

--- Lays a screen of elements out at a size, without a window or a gpu. Handy for
--- checking geometry, and it is what the example does.
---@param element wonderland.Element
---@param width number
---@param height number
---@return wonderland.Layout.Screen
function layout.screen(element, width, height)
	local screen = layout.new()
	screen:fromElement(element)
	screen:solve(width, height)

	return screen
end

---@class wonderland.Layout.NativeStages
---@field build boolean
---@field solve boolean
---@field hit boolean

--- Which layout stages run in C right now: the loaded package, the `WL_NATIVE` override and
--- whether the compiled Lua path is what the dispatch is choosing over. Asked by the debug
--- overlay so a run can say what it is doing without depending on the flags that picked it.
---@return wonderland.Layout.NativeStages
function layout.native()
	local jitOn = jit.status()
	return {
		build = nativeBuild ~= nil and not DISABLE_NATIVE
			and (FORCE_NATIVE or NATIVE_BUILD_UNDER_JIT or not jitOn),
		solve = nativeSolve ~= nil and not DISABLE_NATIVE
			and (FORCE_NATIVE or NATIVE_SOLVE_UNDER_JIT or not jitOn),
		hit = nativeMark ~= nil and not DISABLE_NATIVE
			and (FORCE_NATIVE or NATIVE_MARK_UNDER_JIT or not jitOn),
	}
end

-- The builds and solves, exposed so the equivalence test can compare them without
-- depending on which path the JIT state switches the dispatch to.
layout.buildLua = buildLuaTree
if nativeBuild ~= nil then
	layout.buildNative = buildNativeTree
end
layout.solveLua = solveTree
if nativeSolve ~= nil then
	layout.solveNative = solveNativeTree
end
layout.markLua = markNode
if nativeMark ~= nil then
	layout.markNative = markNativeTree
end

return layout
