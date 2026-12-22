-- Geometry: what a screen solves to. Every test lays an element tree out and reads the
-- nodes it produced, which is the same path a frame takes.
local test = require("lde-test")
local layout = require("wonderland.layout")
local wonderlandElement = require("wonderland.element")
local wonderland = require("wonderland")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

---@param element wonderland.Element
---@param width number
---@param height number
local function solve(element, width, height)
	local screen = layout.new()
	screen:fromElement(element)
	screen:solve(width, height)

	return screen
end

---@param screen wonderland.Layout.Screen
---@param index number
---@param at number?
---@return wonderland.Node
local function child(screen, index, at)
	local node = screen:node(index)

	-- childIndices is a plain array, so the run that starts at firstChild begins one
	-- before it.
	return screen:node(screen.childIndices[node.firstChild + (at or 1) - 2])
end

-- A style kept for the pointer stands in for the base one and says only what it names: one
-- that names a background and nothing else must leave the size, the padding and the direction
-- alone, or hovering a button would make it take the whole screen.
test.it("a style kept for the pointer says only what it names", function()
	local button = div():style(sty():size(200, 44):bg("#426bd9")):hover(sty():bg("#ff0000"))

	wonderlandElement.hovering(button, true)

	local node = solve(button, 400, 300):node(1)
	test.equal(node.width, 200, "the size is what the style it stood in for said")
	test.equal(node.height, 44)
	test.equal(node.bgR, 255, "and the background is what it said itself")
	test.equal(node.bgG, 0.0)
	test.equal(node.bgB, 0.0)
end)

-- A background is also something a style can introduce: the base box may draw nothing until the
-- pointer is over it, and the frame still has to be told that the hover style paints.
test.it("a style that adds a background paints", function()
	local button = div():style(sty():size(200, 44)):hover(sty():bg("#ff0000"))

	wonderlandElement.hovering(button, true)

	local node = solve(button, 400, 300):node(1)
	test.equal(node.paint, 1, "the hover style is a box that draws")
	test.equal(node.bgR, 255)
	test.equal(node.bgG, 0.0)
end)

-- A box that takes the pointer covers what is painted under it: the page below an overlay's dim
-- layer is not hovered, or every row under a menu would light up as the pointer crossed it.
test.it("a box that takes the pointer covers what is painted below it", function()
	local under = div():style(sty():fill()):hover(sty():bg("#ff0000"))
	local over = div():style(sty():fill():offset(0, 0):z(10)):blockPointer()
	local root = div():style(sty():fill():column()):children({ under, over })
	local screen = solve(root, 400, 300)

	screen:markPointer(200, 150, false)

	test.equal(under.flags & wonderlandElement.HOVERED, 0, "the box below is not hovered")
	test.truthy(over.flags & wonderlandElement.HOVERED ~= 0, "the box that takes the pointer is")
end)

-- What a box that takes the pointer holds is still reached: a panel inside a modal layer is what
-- the pointer is on, and the page under the layer is not.
test.it("what a box that takes the pointer holds is still hovered", function()
	local panel = div():style(sty():size(100, 100):offset(20, 20)):hover(sty():bg("#00ff00"))
	local under = div():style(sty():fill()):hover(sty():bg("#ff0000"))
	local over = div():style(sty():fill():offset(0, 0):z(10)):blockPointer():children({ panel })
	local root = div():style(sty():fill():column()):children({ under, over })
	local screen = solve(root, 400, 300)

	screen:markPointer(50, 50, false)

	test.truthy(panel.flags & wonderlandElement.HOVERED ~= 0, "the panel is hovered")
	test.equal(under.flags & wonderlandElement.HOVERED, 0, "and the page under the layer is not")
end)

-- Brightness is how a hover or active style usually says what it wants: the colours an element
-- already has, lit differently, rather than a second set of them to keep in step.
test.it("a bright style lights the colours the element already has", function()
	local button = div():style(sty():size(200, 44):bg("#404040")):hover(sty():bright(2))

	wonderlandElement.hovering(button, true)

	local node = solve(button, 400, 300):node(1)
	test.equal(node.width, 200, "the size is what the style it stood in for said")
	test.equal(node.height, 44)
	test.equal(node.bgR, 128, "and the background is twice as bright")
	test.equal(node.fgA, 0, "with nothing said about a colour it did not have")
end)

-- A shadow is what a box says about itself just as its corners are, so a style that stands in
-- for it and says nothing about one leaves it alone: a card that lights up under the pointer
-- does not lose the shadow it was drawn with.
test.it("a style that stands in for another keeps the shadow it did not name", function()
	local card = div():style(sty():size(200, 44):bg("#426bd9"):shadow(0, 4, 8)):hover(sty():bright(1.25))

	wonderlandElement.hovering(card, true)

	local node = solve(card, 400, 300):node(1)
	test.equal(node.shadowY, 4, "the shadow is where the style it stood in for put it")
	test.equal(node.shadowBlur, 8, "blurred by what that style said")
	test.equal(node.shadowA, 102, "and drawn in the colour it left out, which is black at a bit under half")

	local flat = div():style(sty():size(200, 44):bg("#426bd9"):shadow(0, 4, 8))
		:hover(sty():shadow(0, 0, 0, "clear"))

	wonderlandElement.hovering(flat, true)
	test.equal(solve(flat, 400, 300):node(1).shadowA, 0, "while one that does name a shadow is what is used")
end)

test.it("brightness stops at white and leaves transparency alone", function()
	local lit = solve(div():style(sty():bg("#808080"):fg("#404040"):bright(4)), 400, 300):node(1)

	test.equal(lit.bgR, 255, "four times a half is white, and not more than white")
	test.equal(lit.bgA, 255, "alpha is not a colour")
	test.equal(lit.fgR, 255, "a text colour stops at white too")
end)

-- A multiplier is a multiplier either way: below one it is the colours an element already has made
-- darker, which is what a button being held down is drawn as.
test.it("a bright style below one darkens the colours the element already has", function()
	local button = div():style(sty():size(200, 44):bg("#808080"):fg("#ffffff")):active(sty():bright(0.5))

	wonderlandElement.hovering(button, true)
	wonderlandElement.pressing(button, true)

	local node = solve(button, 400, 300):node(1)
	test.equal(node.bgR, 64, "the background is half as bright as it was")
	test.equal(node.fgR, 128, "and so is a text colour")
	test.equal(node.bgA, 255, "with transparency still left alone")
end)

-- A brightness is a filter over the box it is put on rather than a colour of that box, so what is
-- drawn inside the box is lit the same way: a card that dims under the pointer dims the text in it.
test.it("a brightness reaches the elements inside the box it is on", function()
	local card = div():style(sty():bg("#808080"):bright(0.5)):children(
		div():style(sty():bg("#808080"):fg("#ffffff"))
	)

	local screen = solve(card, 400, 300)
	local inner = child(screen, 1)

	test.equal(screen:node(1).bright, 0.5, "the box is lit by what it says")
	test.equal(inner.bright, 0.5, "and so is what is inside it")
	test.equal(inner.bgR, 64, "which is a background half as bright")
	test.equal(inner.fgR, 128, "and a text colour with it")
end)

test.it("a brightness inside a brightness is the two multiplied", function()
	local card = div():style(sty():bg("#808080"):bright(0.5)):children(
		div():style(sty():bg("#808080"):bright(0.5))
	)

	local inner = child(solve(card, 400, 300), 1)
	test.equal(inner.bright, 0.25, "a filter over a filtered box filters it again")
	test.equal(inner.bgR, 32, "so a colour inside both comes out a quarter as bright")
end)

-- A blur is a thing the element does rather than a thing it has, so what is inside it is spread by
-- it as well -- and there is no multiplying two of them together, so the nearest one that is named
-- is the one an element is drawn with.
test.it("a blur is taken by the elements inside it, unless one says otherwise", function()
	local card = div():style(sty():blur(6)):children(
		div(),
		div():style(sty():blur("none")),
		div():style(sty():blur(2))
	)

	local screen = solve(card, 400, 300)

	test.equal(screen:node(1).blur, 6, "the box is spread by what it says")
	test.equal(child(screen, 1, 1).blur, 6, "and so is what is inside it that says nothing")
	test.equal(child(screen, 1, 2).blur, 0, "an element that says none is drawn sharp")
	test.equal(child(screen, 1, 3).blur, 2, "and one that names its own is spread by that alone")
end)

-- A frame is compared with the last one through what it was built from -- the styles in play, what
-- the element says, and the window it was solved in -- rather than through the nodes: the nodes are
-- mostly a copy of a style a slot already names, and the frame the gpu was given is kept as the
-- small thing rather than the big one.
--
-- What follows is every kind of change such a comparison has to notice. A frame that came out the
-- same is not one; a window of another size is, because every share of the space follows from it.
test.it("a frame that came out the same is not a change", function()
	local screen = layout.new()
	local button = div():style(sty():size(200, 44):bg("#426bd9"))

	---@param width number
	---@param height number
	local function frame(width, height)
		screen:fromElement(button)
		screen:solve(width, height)

		return screen.changed
	end

	test.truthy(frame(400, 300), "a screen with no frame to compare against is a change")
	test.falsy(frame(400, 300), "and the same screen again is not")
	test.falsy(frame(400, 300), "or however many times it is solved")
	test.truthy(frame(401, 300), "a window of another size is, since every share of it is")
	test.truthy(frame(400, 300), "and so is going back to the size of the frame before that")
end)

test.it("an element the pointer makes a different box is a change", function()
	local screen = layout.new()
	local button = div():style(sty():size(200, 44):bg("#426bd9")):hover(sty():bg("#ff0000"))

	local function frame()
		screen:fromElement(button)
		screen:solve(400, 300)

		return screen.changed
	end

	frame()
	test.falsy(frame(), "a button nobody is pointing at is the same frame twice")

	wonderlandElement.hovering(button, true)
	test.truthy(frame(), "and one the pointer is over is another frame")
	test.falsy(frame(), "which is the same twice as well")
end)

test.it("a box scrolled to somewhere else is a change", function()
	local screen = layout.new()
	local list = div():style(sty():size(200, 100)):scroll(0):children(
		div():style(sty():size(200, 400))
	)

	local function frame()
		screen:fromElement(list)
		screen:solve(400, 300)

		return screen.changed
	end

	frame()
	test.falsy(frame(), "a list that has not moved is the same frame twice")

	list:scroll(120)
	test.truthy(frame(), "and a list scrolled down is another frame")
end)

-- Where the corners are round is what a box says about itself, so a style that stands in for it
-- and says nothing about them leaves them alone: a card that lights up under the pointer is still
-- a card with round corners.
test.it("a style that stands in for another keeps the corners it did not name", function()
	local card = div():style(sty():size(200, 44):bg("#426bd9"):radius(8)):hover(sty():bright(1.25))

	wonderlandElement.hovering(card, true)
	test.equal(solve(card, 400, 300):node(1).radius, 8, "the corners are what the style it stood in for said")

	local squared = div():style(sty():size(200, 44):bg("#426bd9"):radius(8)):hover(sty():radius(0))

	wonderlandElement.hovering(squared, true)
	test.equal(solve(squared, 400, 300):node(1).radius, 0, "and one that does name them is what is used")
end)

test.it("a bright style is not a size", function()
	local button = div():style(sty():size(200, 44)):active(sty():bright(0.5))

	wonderlandElement.hovering(button, true)
	wonderlandElement.pressing(button, true)

	local node = solve(button, 400, 300):node(1)
	test.equal(node.width, 200, "held down, a button stays the size it was")
	test.equal(node.height, 44)
end)

test.it("a pressed style is used in place of a hovered one", function()
	local button = div():style(sty():size(200, 44)):hover(sty():bg("#ff0000")):active(sty():bg("#0000ff"))

	wonderlandElement.hovering(button, true)
	wonderlandElement.pressing(button, true)

	local node = solve(button, 400, 300):node(1)
	test.equal(node.width, 200)
	test.equal(node.bgB, 255, "held down, the active style is the one used")
	test.equal(node.bgR, 0.0)
end)

-- ────────────────────────────────────────────────────────────────
-- defaults
-- ────────────────────────────────────────────────────────────────

test.it("a screen fills the space it is given by default", function()
	local screen = solve(div(), 400, 300)

	test.equal(screen:node(1).width, 400)
	test.equal(screen:node(1).height, 300)
end)

test.it("the default direction is a row", function()
	local screen = solve(div():children(div():style(sty():w(150)), div():style(sty():w(150))), 400, 300)

	test.equal(screen:node(1).direction, 0)
	test.equal(child(screen, 1, 1).x, 0)
	test.equal(child(screen, 1, 2).x, 150, "the second is placed after the first")
end)

test.it("the default position is static", function()
	local screen = solve(div():style(sty():w(10):h(10)), 400, 300)

	test.equal(screen:node(1).x, 0)
	test.equal(screen:node(1).y, 0)
	test.equal(screen:node(1).position, 0)
end)

test.it("zIndex starts at zero", function()
	test.equal(solve(div(), 400, 300):node(1).zIndex, 0)
	test.equal(solve(div():style(sty():z(5)), 400, 300):node(1).zIndex, 5)
end)

-- ────────────────────────────────────────────────────────────────
-- sizes
-- ────────────────────────────────────────────────────────────────

test.it("a share of the space is that share of the parent", function()
	test.equal(solve(div():style(sty():wrel(1.0):hrel(1.0)), 400, 300):node(1).width, 400)
	test.equal(solve(div():style(sty():wrel(0.5):hrel(0.5)), 400, 300):node(1).width, 200)
	test.equal(solve(div():style(sty():wrel(0.5):hrel(0.5)), 400, 300):node(1).height, 150)
end)

test.it("an absolute size does not depend on the parent", function()
	local node = solve(div():style(sty():size(120, 80)), 400, 300):node(1)

	test.equal(node.width, 120)
	test.equal(node.height, 80)
end)

test.it("an automatic size takes what is available", function()
	test.equal(solve(div():style(sty():w("auto")), 400, 300):node(1).width, 400)
end)

test.it("a line of text is the size of the line it measured", function()
	local line = text("hello")
	wonderlandElement.setRun(line, { width = 84, height = 18, lines = nil, lineCount = 1, glyphs = nil, count = 0, id = 1 })

	local node = solve(line, 400, 300):node(1)
	test.equal(node.width, 84)
	test.equal(node.height, 18)
end)

test.it("a hidden element takes no room and its children are left alone", function()
	local screen = solve(div():style(sty():hidden()):children(div():style(sty():w(10))), 400, 300)
	local node = screen:node(1)

	test.equal(node.width, 0)
	test.equal(node.height, 0)
	test.equal(node.visible, 0)
	test.falsy(child(screen, 1).width > 0, "nothing inside it was laid out")
end)

-- ────────────────────────────────────────────────────────────────
-- margins, padding, borders
-- ────────────────────────────────────────────────────────────────

test.it("margins move the element and take room from its children", function()
	test.equal(solve(div():style(sty():margin(0, 0, 0, 20):wrel(1.0)), 400, 300):node(1).x, 20)
	test.equal(solve(div():style(sty():margin(15, 0, 0, 0):hrel(1.0)), 400, 300):node(1).y, 15)

	local inset = solve(div():style(sty():margin(0, 10, 0, 10)):children(div():style(sty():wrel(1.0))), 400, 300)
	test.equal(child(inset, 1).width, 380, "the child gets what is left")

	local short = solve(div():style(sty():margin(25, 0, 25, 0)):children(div():style(sty():hrel(1.0))), 400, 300)
	test.equal(child(short, 1).height, 250)
end)

test.it("padding moves the children in and takes room from them", function()
	local padded = solve(div():style(sty():pad(0, 0, 0, 10)):children(div():style(sty():w(50))), 400, 300)
	test.equal(child(padded, 1).x, 10)

	local dropped = solve(div():style(sty():pad(8, 0, 0, 0)):children(div():style(sty():h(50))), 400, 300)
	test.equal(child(dropped, 1).y, 8)

	local shrunk = solve(div():style(sty():pad(10, 20)):children(div():style(sty():fill())), 400, 300)
	test.equal(child(shrunk, 1).width, 360)
	test.equal(child(shrunk, 1).height, 280)
end)

test.it("a border takes room from the children", function()
	local bordered = solve(div():style(sty():border(3, "red")):children(div():style(sty():fill())), 400, 300)

	test.equal(child(bordered, 1).width, 394)
	test.equal(child(bordered, 1).height, 294)
	test.equal(child(bordered, 1).x, 3, "and they start inside it")
	test.equal(child(bordered, 1).y, 3)
end)

-- ────────────────────────────────────────────────────────────────
-- placing children
-- ────────────────────────────────────────────────────────────────

test.it("a row places children side by side, a column stacks them", function()
	local row = solve(div():style(sty():row()):children(div():style(sty():w(150)), div():style(sty():w(150))),
		400, 300)
	test.equal(child(row, 1, 1).x, 0)
	test.equal(child(row, 1, 2).x, 150)

	local column = solve(div():style(sty():column()):children(div():style(sty():h(120)),
		div():style(sty():h(120))), 400, 300)
	test.equal(child(column, 1, 1).y, 0)
	test.equal(child(column, 1, 2).y, 120)
end)

test.it("children take the whole cross axis and start at its beginning", function()
	local row = solve(div():style(sty():row()):children(div(), div()), 400, 300)

	test.equal(child(row, 1, 1).height, 300)
	test.equal(child(row, 1, 2).height, 300)
	test.equal(child(row, 1, 1).y, 0)

	local column = solve(div():style(sty():column()):children(div(), div()), 400, 300)

	test.equal(child(column, 1, 1).width, 400)
	test.equal(child(column, 1, 2).width, 400)
	test.equal(child(column, 1, 2).x, 0)
end)

test.it("a gap goes between children and not after the last one", function()
	local row = solve(div():style(sty():row():gap(20)):children(div():style(sty():w(100)),
		div():style(sty():w(100))), 400, 300)
	test.equal(child(row, 1, 1).x, 0)
	test.equal(child(row, 1, 2).x, 120)

	local column = solve(div():style(sty():column():gap(15)):children(div():style(sty():h(50)),
		div():style(sty():h(50))), 400, 300)
	test.equal(child(column, 1, 2).y, 65)
end)

test.it("justify says where the children sit along the axis", function()
	---@param justify "start" | "center" | "end" | "space-between" | "space-around"
	local function placed(justify)
		local screen = solve(div():style(sty():row():justify(justify)):children(
			div():style(sty():w(100)),
			div():style(sty():w(100))
		), 400, 300)

		return child(screen, 1, 1).x, child(screen, 1, 2).x
	end

	local start, startSecond = placed("start")
	test.equal(start, 0)
	test.equal(startSecond, 100)

	local centre, centreSecond = placed("center")
	test.equal(centre, 100)
	test.equal(centreSecond, 200)

	local finish, finishSecond = placed("end")
	test.equal(finish, 200)
	test.equal(finishSecond, 300)
end)

test.it("space-between and space-around spread the children out", function()
	local between = solve(div():style(sty():row():justify("space-between")):children(
		div():style(sty():w(100)),
		div():style(sty():w(100))
	), 400, 300)
	test.equal(child(between, 1, 1).x, 0)
	test.equal(child(between, 1, 2).x, 300)

	local around = solve(div():style(sty():row():justify("space-around")):children(
		div():style(sty():w(100)),
		div():style(sty():w(100))
	), 400, 300)
	test.equal(child(around, 1, 1).x, 50)
	test.equal(child(around, 1, 2).x, 250)
end)

test.it("align says where they sit across the axis", function()
	---@param align "start" | "center" | "end"
	local function placed(align)
		local screen = solve(div():style(sty():row():align(align)):children(div():style(sty():h(50))), 400, 300)

		return child(screen, 1, 1).y
	end

	test.equal(placed("start"), 0)
	test.equal(placed("center"), 125)
	test.equal(placed("end"), 250)

	local column = solve(div():style(sty():column():align("center")):children(div():style(sty():w(60))), 400, 300)
	test.equal(child(column, 1, 1).x, 170)
end)

test.it("an automatic child takes what the others leave", function()
	local one = solve(div():style(sty():row()):children(div():style(sty():w(100)), div():style(sty():w("auto"))),
		400, 300)
	test.equal(child(one, 1, 2).width, 300, "what the fixed one left")
	test.equal(child(one, 1, 2).x, 100)

	local two = solve(div():style(sty():row()):children(div():style(sty():w(100)), div():style(sty():w("auto")),
		div():style(sty():w("auto"))), 400, 300)
	test.equal(child(two, 1, 2).width, 150)
	test.equal(child(two, 1, 3).width, 150)

	local down = solve(div():style(sty():column()):children(div():style(sty():h(80)), div():style(sty():h("auto"))),
		400, 300)
	test.equal(child(down, 1, 2).height, 220, "what the fixed one left")
end)

test.it("a child can be placed by hand, without taking room in the flow", function()
	local offset = solve(div():style(sty():offset(30, 25):size(10, 10)), 400, 300):node(1)
	test.equal(offset.x, 30, "offset from where the layout would have put it")
	test.equal(offset.y, 25)

	local reversed = solve(div():style({ position = "relative", right = 20, bottom = 10, width = 10, height = 10 }),
		400, 300):node(1)
	test.equal(reversed.x, -20, "and from the far edge when that is what it names")
	test.equal(reversed.y, -10)

	local screen = solve(div():style(sty():row()):children(
		div():style(sty():offset(50, 0):size(10, 10)),
		div():style(sty():w(40))
	), 400, 300)
	test.equal(child(screen, 1, 2).x, 0, "the one placed by hand pushed nothing along")
end)

test.it("a nested child is placed inside its parent's content", function()
	local screen = solve(div():style(sty():pad(0, 0, 0, 10)):children(
		div():style(sty():w(50)):children(div():style(sty():w(20)))
	), 400, 300)
	local outer = child(screen, 1)

	test.equal(outer.x, 10)
	test.equal(outer.width, 50)
	test.equal(child(screen, 2, 1).width, 20, "and it starts at its parent's content")
end)

test.it("a nested row gets the parent's content width", function()
	local screen = solve(div():style(sty():column():pad(20)):children(div():style(sty():wrel(1.0))), 400, 300)

	test.equal(child(screen, 1).width, 360)
end)

test.it("a text property is inherited and a background is not", function()
	local screen = solve(div():style(sty():fg("red")):children(
		div():style(sty():bg("blue")):children("inner"),
		"outer"
	), 400, 300)
	local inner, outer = child(screen, 1, 1), child(screen, 1, 2)

	test.equal(inner.fgR, 255, "the colour is taken from above")
	test.equal(outer.fgR, 255)
	test.equal(inner.bgB, 255, "and a background belongs to the box that has it")
	test.equal(outer.paint, 0, "so the one that has none paints nothing")
end)

-- What a pointer walk marked is left in the order the painter reaches it, which is what a frame
-- marks the next build from: the boxes the pointer is over, from the one at the root inward.
test.it("a pointer walk leaves the boxes it marked in paint order", function()
	local label = div():style(sty():size(20, 10)):hover(sty():bg("#00ff00"))
	local row = div():style(sty():size(100, 40):column()):hover(sty():bg("#ff0000")):children({ label })
	local root = div():style(sty():fill()):hover(sty():bg("#0000ff")):children({ row })
	local screen = solve(root, 400, 300)

	local marked = screen:markPointer(10, 10, false)

	test.truthy(marked, "the styles stand in for the boxes the pointer is over")
	test.equal(screen.hoverCount, 3, "the root, the row and the label in it")
	test.equal(screen.pointerHovered[1], root.index, "the root first")
	test.equal(screen.pointerHovered[2], row.index, "then the row")
	test.equal(screen.pointerHovered[3], label.index, "then the label inside it")
end)

-- A box that takes the pointer is still left out of what is marked below it, and the boxes above
-- it stay: what the frame marks the next build from is the set the styled boxes came out as.
test.it("a pointer walk leaves out what a box that takes the pointer covers", function()
	local under = div():style(sty():fill()):hover(sty():bg("#ff0000"))
	local over = div():style(sty():fill():offset(0, 0):z(10)):blockPointer()
	local screen = solve(div():style(sty():fill():column()):children({ under, over }), 400, 300)

	screen:markPointer(200, 150, false)

	test.equal(screen.hoverCount, 1, "only the box that takes the pointer is under it")
	test.equal(screen.pointerHovered[1], over.index, "and it is the one that covers the rest")
end)

local LayoutPlugin = require("wonderland.plugin.layout")

---@class CutFont
---@field getRun fun(self: CutFont, text: string, maxWidth: number?): wonderland.font.Run

---@class CutTextPlugin
---@field measure fun(self: CutTextPlugin, element: wonderland.Element): wonderland.Element

---@class CutFontManager
---@field get fun(self: CutFontManager, id: number): CutFont

---@param whole wonderland.font.Run
---@param cut wonderland.font.Run
---@return CutFont
local function aCutFont(whole, cut)
	return {
		---@param self CutFont
		---@param text string
		---@param maxWidth number?
		---@return wonderland.font.Run
		getRun = function(self, text, maxWidth)
			if maxWidth ~= nil and maxWidth < whole.width then
				return cut
			end

			return whole
		end,
	}
end

--- A frame of the layout plugin, with a font manager that cuts by the width it is asked for, and
--- a count of how many times the screen was solved.
---@param view fun(): wonderland.Element
---@param font CutFont
---@param width number
---@param height number
---@return wonderland.Layout.Screen screen
---@return { solves: number } counts
local function cuttingFrame(view, font, width, height)
	local screen = layout.new()
	local counts = { solves = 0 }
	local solve = screen.solve

	---@param self wonderland.Layout.Screen
	---@param w number
	---@param h number
	---@return wonderland.Layout.Screen
	local counted = function(self, w, h)
		counts.solves = counts.solves + 1
		return solve(self, w, h)
	end
	screen.solve = counted

	---@type wonderland.plugin.Layout
	local plugin = setmetatable({}, LayoutPlugin)
	rawset(plugin, "contexts", {})
	rawset(plugin, "view", view)
	rawset(plugin, "textPlugin", {
		---@param self CutTextPlugin
		---@param element wonderland.Element
		---@return wonderland.Element
		measure = function(self, element)
			return element
		end,
	})
	rawset(plugin, "renderPlugin", {
		size = function()
			return width, height
		end,
		sharedResources = {
			fontManager = {
				---@param self CutFontManager
				---@param id number
				---@return CutFont
				get = function(self, id)
					return font
				end,
			},
		},
	})

	---@type wonderland.RenderWindow
	local window = { width = width, height = height }
	---@type table<number, number>
	local hoverElements = {}
	plugin.contexts[window] = {
		window = window,
		screen = screen,
		hoverElements = hoverElements,
		cursorPos = 0,
		lastPressX = 0,
		lastPressY = 0,
	}
	plugin:refreshView(window)

	return screen, counts
end

-- A cut line only changes what is drawn when the box it is in has a width of its own: the solve
-- is told the same width again, and solving once more would put the same boxes back.
test.it("a cut line in a box of fixed width is drawn cut without solving again", function()
	local whole = { width = 140, height = 16, lineCount = 1, glyphs = nil, count = 0, id = 1 }
	local cut = { width = 32, height = 16, lineCount = 1, glyphs = nil, count = 0, id = 2 }

	local screen, counts = cuttingFrame(function()
		local line = text("a title far too long for a fixed box"):style(sty():w(40):ellipsis())
		wonderlandElement.setRun(line, whole)
		line.fontId = 1

		return div():style(sty():w(200):h(20):row()):children(line, div():style(sty():w(30):h(16)))
	end, aCutFont(whole, cut), 400, 300)

	local line = child(screen, 1, 1)
	local sibling = child(screen, 1, 2)

	test.equal(counts.solves, 1, "a box whose width the style fixed is not solved again for its cut line")
	test.truthy(screen.runs[line.run] == cut, "the line draws the cut run")
	test.equal(line.width, 40, "and keeps the width its style gave it")
	test.equal(sibling.x, 40, "so the box beside it stays where it was")

	local saved = {}
	for index = 1, screen.count do
		local node = screen:node(index)
		saved[index] = { node.x, node.y, node.width, node.height }
	end

	local solve = screen.solve
	solve(screen, 400, 300)

	for index = 1, screen.count do
		local node = screen:node(index)
		local at = assert(saved[index])
		test.equal(node.x, at[1], "the always-solved path has the same x at node " .. index)
		test.equal(node.y, at[2], "and the same y")
		test.equal(node.width, at[3], "and the same width")
		test.equal(node.height, at[4], "and the same height")
	end
end)

-- A line with no width of its own takes its width from the line it draws, so cutting it changes
-- the box and the row beside it has to be solved again to sit against the cut line's end.
test.it("a cut line with no width of its own moves the box beside it", function()
	local whole = { width = 300, height = 16, lineCount = 1, glyphs = nil, count = 0, id = 3 }
	local cut = { width = 64, height = 16, lineCount = 1, glyphs = nil, count = 0, id = 4 }
	local duration = { width = 24, height = 16, lineCount = 1, glyphs = nil, count = 0, id = 5 }

	local screen, counts = cuttingFrame(function()
		local line = text("a title far too long for the row"):style(sty():ellipsis())
		wonderlandElement.setRun(line, whole)
		line.fontId = 1

		local time = text("3:21")
		wonderlandElement.setRun(time, duration)
		time.fontId = 1

		return div():style(sty():w(100):h(20):row()):children(line, time)
	end, aCutFont(whole, cut), 400, 300)

	local line = child(screen, 1, 1)
	local time = child(screen, 1, 2)

	test.equal(counts.solves, 2, "a box whose width came from the line is solved again")
	test.truthy(screen.runs[line.run] == cut, "the line draws the cut run")
	test.equal(line.width, 64, "and the box took the width of that line")
	test.equal(time.x, 64, "so the duration beside it sits at the cut line's end")

	local saved = {}
	for index = 1, screen.count do
		local node = screen:node(index)
		saved[index] = { node.x, node.y, node.width, node.height }
	end

	local solve = screen.solve
	solve(screen, 400, 300)

	for index = 1, screen.count do
		local node = screen:node(index)
		local at = assert(saved[index])
		test.equal(node.x, at[1], "the always-solved path has the same x at node " .. index)
		test.equal(node.y, at[2], "and the same y")
		test.equal(node.width, at[3], "and the same width")
		test.equal(node.height, at[4], "and the same height")
	end
end)

---@class CutCacheFont
---@field cutCalls number
---@field getRun fun(self: CutCacheFont, text: string, maxWidth: number?): wonderland.font.Run

--- A font whose lines are deterministic functions of the text and the room they are cut to,
--- like a real font's run cache, and which counts the cuts it is asked for.
---@return CutCacheFont
local function measurableCutFont()
	local wholeRuns = {}
	local cutRuns = {}
	local calls = 0
	local nextId = 0

	---@param width number
	---@return wonderland.font.Run
	local function newRun(width)
		nextId = nextId + 1

		return {
			width = width,
			height = 16,
			lineCount = 1,
			lines = nil,
			glyphs = nil,
			count = 0,
			id = nextId,
		}
	end

	---@param text string
	---@return wonderland.font.Run
	local function wholeOf(text)
		local run = wholeRuns[text]
		if run == nil then
			run = newRun(#text * 8 + 8)
			wholeRuns[text] = run
		end
		return run
	end

	---@param self CutCacheFont
	---@param text string
	---@param maxWidth number?
	---@return wonderland.font.Run
	local function getRun(self, text, maxWidth)
		if maxWidth == nil then
			return wholeOf(text)
		end

		calls = calls + 1
		self.cutCalls = calls

		local whole = wholeOf(text)
		if whole.width <= maxWidth then
			return whole
		end

		local key = string.format("%s\1%.2f", text, maxWidth)
		local run = cutRuns[key]
		if run == nil then
			run = newRun(maxWidth)
			cutRuns[key] = run
		end
		return run
	end

	---@type CutCacheFont
	local font = { cutCalls = 0, getRun = getRun }

	return font
end

---@class CutCacheFrameSpec
---@field width number
---@field text string
---@field fixed boolean?
---@field ellipsis boolean?

---@param spec CutCacheFrameSpec
---@param font CutCacheFont
---@return wonderland.Element
local function cutCacheTree(spec, font)
	local lineStyle = sty():fg("#ffffff")
	if spec.fixed then lineStyle:w(72):h(20) end
	if spec.ellipsis then lineStyle:ellipsis() end

	local line = text(spec.text):style(lineStyle)
	wonderlandElement.setRun(line, font:getRun(spec.text))
	line.fontId = 1

	local time = text("3:21"):style(sty():fg("#cccccc"))
	wonderlandElement.setRun(time, font:getRun("3:21"))
	time.fontId = 1

	return div():style(sty():row():size(spec.width, 40):pad(4)):children(line, time)
end

---@class CutCacheSnapshot
---@field moved boolean
---@field count number
---@field childCount number
---@field nodes table<number, number[]>
---@field runs table<number, number>

---@param screen wonderland.Layout.Screen
---@param moved boolean
---@return CutCacheSnapshot
local function cutCacheSnapshot(screen, moved)
	---@type table<number, number[]>
	local nodes = {}
	---@type table<number, number>
	local runs = {}

	for at = 1, screen.count do
		local node = screen:node(at)
		nodes[at] = {
			node.x, node.y, node.width, node.height, node.widthUnit, node.wantWidth,
			node.run, node.runId, node.styleFlags, node.direction, node.firstChild, node.childCount,
		}

		local run = screen.runs[at]
		runs[at] = run ~= nil and run.id or 0
	end

	return { moved = moved, nodes = nodes, runs = runs, count = screen.count, childCount = screen.childCount }
end

---@param left CutCacheSnapshot
---@param right CutCacheSnapshot
---@param name string
local function compareCutCacheSnapshots(left, right, name)
	test.equal(left.moved, right.moved, name .. ": moved")
	test.equal(left.count, right.count, name .. ": node count")
	test.equal(left.childCount, right.childCount, name .. ": child count")

	for at = 1, left.count do
		local lNode, rNode = assert(left.nodes[at]), assert(right.nodes[at])
		for field = 1, 12 do
			test.equal(lNode[field], rNode[field], name .. ": node " .. at .. " field " .. field)
		end
		test.equal(left.runs[at], right.runs[at], name .. ": run at node " .. at)
	end
end

-- A frame that cuts the same lines in the same room reads its last cuts back instead of
-- asking the font again; a frame whose width, text or style changed cuts them again and
-- comes out the same as measuring every line from scratch.
test.it("cached and uncached cuts agree across changing frames", function()
	local specs = {
		{ width = 300, text = "a long title far too long", ellipsis = true },
		{ width = 300, text = "a long title far too long", ellipsis = true },
		{ width = 220, text = "a long title far too long", ellipsis = true },
		{ width = 300, text = "a long title far too long", ellipsis = true },
		{ width = 300, text = "another long title entirely", ellipsis = true },
		{ width = 300, text = "another long title entirely", fixed = true, ellipsis = true },
		{ width = 300, text = "another long title entirely", fixed = true, ellipsis = true },
		{ width = 300, text = "another long title entirely", ellipsis = false },
		{ width = 300, text = "another long title entirely", ellipsis = true },
		{ width = 300, text = "another long title entirely", ellipsis = true },
		{ width = 500, text = "short", ellipsis = true },
		{ width = 500, text = "short", ellipsis = true },
	}

	local font = measurableCutFont()
	local cached = setmetatable({}, LayoutPlugin)
	local uncached = setmetatable({}, LayoutPlugin)
	local manager = { get = function() return font end }
	rawset(cached, "renderPlugin", { sharedResources = { fontManager = manager } })
	rawset(uncached, "renderPlugin", { sharedResources = { fontManager = manager } })
	local cachedScreen = layout.new()
	local uncachedScreen = layout.new()
	local cachedTotal, uncachedTotal = 0, 0

	for frame, spec in ipairs(specs) do
		wonderlandElement.beginFrame()

		local cachedRoot = cutCacheTree(spec, font)
		local uncachedRoot = cutCacheTree(spec, font)

		cachedScreen:fromElement(cachedRoot)
		cachedScreen:solve(spec.width, 40)
		uncachedScreen:fromElement(uncachedRoot)
		uncachedScreen:solve(spec.width, 40)

		local before = font.cutCalls
		local cachedMoved = cached:cutLines(cachedScreen, cachedScreen.root, spec.width)
		local cachedCalls = font.cutCalls - before

		before = font.cutCalls
		local uncachedMoved = uncached:cutLines(uncachedScreen, uncachedScreen.root, spec.width, true)
		local uncachedCalls = font.cutCalls - before

		cachedTotal, uncachedTotal = cachedTotal + cachedCalls, uncachedTotal + uncachedCalls

		if cachedMoved then
			cachedScreen:solve(spec.width, 40)
		end
		if uncachedMoved then
			uncachedScreen:solve(spec.width, 40)
		end

		compareCutCacheSnapshots(
			cutCacheSnapshot(cachedScreen, cachedMoved),
			cutCacheSnapshot(uncachedScreen, uncachedMoved),
			"frame " .. frame
		)

		test.equal(cachedMoved, uncachedMoved, "frame " .. frame .. ": moved agrees")

		if spec.ellipsis then
			test.equal(uncachedCalls, 1, "frame " .. frame .. ": the uncached cut measures the line")

			if frame > 1 then
				local previous = assert(specs[frame - 1])
				if previous.width == spec.width and previous.text == spec.text
					and previous.fixed == spec.fixed and previous.ellipsis == spec.ellipsis then
					test.equal(cachedCalls, 0, "frame " .. frame .. ": an unchanged line asks the font nothing")
				end
			end
		else
			test.equal(cachedCalls, 0, "frame " .. frame .. ": a line without an ellipsis is not cut")
		end
	end

	test.greater(uncachedTotal, cachedTotal, "the cached frames ask the font for fewer cuts")
end)
