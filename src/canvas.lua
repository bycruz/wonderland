-- A box an app draws shapes in: what a spectrum, a waveform, a meter or a graph is made of.
--
--   div():style(sty():fill()):canvas(function(canvas)
--       for index, level in ipairs(spectrum) do
--           canvas:rect(index * 6, canvas.height - level, 5, level, "#3b82f6")
--       end
--   end)
--
-- What it is handed is a box as wide and as tall as the room its element was given, in whole pixels
-- from that element's top left corner -- the room inside its padding and its border, which is the
-- room a child of it would get. What it draws goes into the frame its screen is, where the element
-- is: over what is under the element, under what is over it, cut by the pane the element is in.
--
-- The shapes are one colour each, with no edge of their own and nothing blended between them. A
-- picture is drawn with `:image`, which takes one that is uploaded already -- what
-- `wonderland.Assets` hands over -- and never its pixels: what a draw writes is where the picture
-- goes, so one as large as the screen costs a frame what a rectangle does. What a shader of an
-- app's own or another renderer built on hood draws is a texture shown by a screen instead --
-- `wonderland.plugin.Render:texture` and `:target`.
--
-- One canvas is handed to every draw of every frame and written into again, so nothing here
-- allocates and what a caller keeps is its own state: this frame's spectrum is the app's, and so is
-- the history of the last ones.
local Quads = require("wonderland.util.quad_batch")
local library = require("wonderland.layout").library

-- What a rectangle is written with where the screen is drawn by the C walk: a meter or a waveform is
-- a few hundred of them a frame.
local nativeRect = library ~= nil and library.rect or nil

-- What a picture that is drawn as it is is drawn through.
local WHITE = Quads.colour(1, 1, 1, 1)

--- The colours a canvas knows by name. What a caller writes as a hex string is anything at all.
---@type table<string, number[]>
local NAMED = {
	black = { 0, 0, 0 },
	white = { 1, 1, 1 },
	red = { 1, 0, 0 },
	green = { 0, 0.6, 0.2 },
	blue = { 0.23, 0.51, 0.96 },
	grey = { 0.5, 0.5, 0.5 },
	gray = { 0.5, 0.5, 0.5 },
}

--- The colour of a shape as the number a frame is written with: a name, a hex string, or a table of
--- channels. What none of those is is white, which is what a canvas draws where it was given
--- something it cannot read rather than drawing nothing.
---
--- A canvas draws every frame, and a shape names the same colour every time, so what a string comes
--- to is read once and kept: a hex string is parsed and packed on the frame it is first drawn with,
--- and every frame after it is a lookup. That also keeps the parse out of the trace a canvas is
--- compiled as -- it is a match, four substrings and four numbers, which is not what a shape is.
---@type table<string, number>
local colourCache = {}

--- What each colour handed over as a table last came to, beside the channels it came from: a bar of
--- a spectrum or a meter of a screen is the same table every frame, with the channel that moved set
--- on it, so a colour that did not change costs four compares rather than four narrowings.
--- Weak keys, because a colour table a caller made for one shape is collected with it.
---@type table<wonderland.Color, number[]>
local tableColours = setmetatable({}, { __mode = "k" })

--- One channel of a hex string, as the fraction of one the packed colour is made of.
---@param hex string
---@param step number
---@param index number
local function part(hex, step, index)
	local byte = tonumber(hex:sub(index * step + 1, index * step + step), 16) or 0

	return step == 1 and byte / 15 or byte / 255
end

--- The four channels of a colour handed over as a table: a colour is a table of `r, g, b, a` or one
--- of four numbers in the order they are written in, and a channel that is not there is nought --
--- but for the alpha, which is one.
---@param colour wonderland.Color
---@return number r
---@return number g
---@return number b
---@return number a
local function channelsOf(colour)
	return colour.r or colour[1] or 0, colour.g or colour[2] or 0, colour.b or colour[3] or 0,
		colour.a or colour[4] or 1
end

--- The packed colour of a colour table seen for the first time: the entry kept for it is made here
--- rather than in the caller, so that the trace of a drawing loop carries nothing of what happens
--- once.
---@param colour wonderland.Color
---@param r number
---@param g number
---@param b number
---@param a number
local function packNew(colour, r, g, b, a)
	local packed = Quads.colour(r, g, b, a)

	tableColours[colour] = { r, g, b, a, packed }

	return packed
end

---@param colour string|wonderland.Color
local function colourOf(colour)
	if type(colour) == "table" then
		local r, g, b, a = channelsOf(colour)
		local entry = tableColours[colour]

		if entry == nil then
			return packNew(colour, r, g, b, a)
		end

		if entry[1] == r and entry[2] == g and entry[3] == b and entry[4] == a then
			return entry[5]
		end

		-- A channel moved -- a bar of a spectrum sets its alpha before every shape it draws -- so the
		-- colour is packed again and kept for the next shape.
		local packed = Quads.colour(r, g, b, a)

		entry[1], entry[2], entry[3], entry[4], entry[5] = r, g, b, a, packed

		return packed
	end

	if type(colour) == "string" then
		local cached = colourCache[colour]

		if cached ~= nil then
			return cached
		end

		local packed = 0xffffffff
		local named = NAMED[colour:lower()]

		if named ~= nil then
			local r, g, b = named[1], named[2], named[3]
			if r ~= nil and g ~= nil and b ~= nil then
				packed = Quads.colour(r, g, b, 1)
			end
		else
			local hex = colour:match("^#(%x+)$")

			if hex ~= nil then
				local step = #hex <= 3 and 1 or 2

				packed = Quads.colour(part(hex, step, 0), part(hex, step, 1), part(hex, step, 2),
					#hex == 8 and part(hex, step, 3) or 1)
			end
		end

		colourCache[colour] = packed

		return packed
	end

	return 0xffffffff
end

--- The corners of a circle, as a shape of as many sides.
---@param x number
---@param y number
---@param radius number
---@param sides number
---@return number[]
local function circlePoints(x, y, radius, sides)
	local points = {}

	for at = 0, sides - 1 do
		local angle = at / sides * math.pi * 2

		points[#points + 1] = x + math.cos(angle) * radius
		points[#points + 1] = y + math.sin(angle) * radius
	end

	return points
end

--- The points of a shape with the part of it outside a clip taken off, which is what a shape the
--- clip cuts through is drawn as.
---
--- It is Sutherland and Hodgman: the shape is walked once per edge of the clip, and what comes out
--- of each walk is the part of it inside that edge. A triangle cut by the corner of a pane comes
--- out of it as a shape of up to seven corners, which is what is drawn as the fan of them.
---@param clip wonderland.plugin.UI.Clip
---@param points number[] # The corners, a pair of numbers each, in the order they go round
---@return number[]
local function clipPoints(clip, points)
	local inside = points

	---@param test fun(x: number, y: number): boolean
	---@param cross fun(x1: number, y1: number, x2: number, y2: number): number, number
	---@return number[]
	local function cut(test, cross)
		local out = {}
		local count = #inside / 2

		for at = 0, count - 1 do
			local x1, y1 = inside[at * 2 + 1], inside[at * 2 + 2]
			local next2 = (at + 1) % count
			local x2, y2 = inside[next2 * 2 + 1], inside[next2 * 2 + 2]
			if x1 == nil or y1 == nil or x2 == nil or y2 == nil then
				error("a corner of the shape is missing")
			end
			local first, second = test(x1, y1), test(x2, y2)

			if first then
				out[#out + 1], out[#out + 2] = x1, y1
			end

			if first ~= second then
				local x, y = cross(x1, y1, x2, y2)

				out[#out + 1], out[#out + 2] = x, y
			end
		end

		return out
	end

	--- Where a stretch of an edge crosses one of the clip's edges, which is the corner the walk
	--- adds.
	---@param axis number # 1 across, 2 down
	---@param value number # Where the clip's edge is
	---@return fun(x1: number, y1: number, x2: number, y2: number): number, number
	local function crossing(axis, value)
		---@param x1 number
		---@param y1 number
		---@param x2 number
		---@param y2 number
		---@return number, number
		return function(x1, y1, x2, y2)
			local from, to = axis == 1 and x1 or y1, axis == 1 and x2 or y2
			local at = (value - from) / (to - from)

			if axis == 1 then
				return value, y1 + (y2 - y1) * at
			end

			return x1 + (x2 - x1) * at, value
		end
	end

	inside = cut(function(x) return x >= clip.left end, crossing(1, clip.left))
	inside = cut(function(x) return x <= clip.right end, crossing(1, clip.right))
	inside = cut(function(_, y) return y >= clip.top end, crossing(2, clip.top))
	inside = cut(function(_, y) return y <= clip.bottom end, crossing(2, clip.bottom))

	return inside
end

--- A shape at the canvas's own corner, clipped to what shows of it and drawn as the fan of what is
--- left: what every shape of more than four corners comes to.
---
--- What it is given is in the canvas's own coordinates and what it draws is in the frame's: the two
--- differ by where the element is, and the clip is the frame's, so the move happens here and once,
--- whether or not the shape needs cutting.
---@param self wonderland.Canvas
---@param points number[] # The corners, from the canvas's corner
---@param colour number # The four bytes of it, as `colourOf` answers with
local function fan(self, points, colour)
	local store = self.store
	local clip = store.clip
	local count = #points / 2

	if count < 3 then
		return self
	end

	-- safety: the moved shape is written over rather than made again, because a spectrum is a shape
	-- per bar per frame; it is copied before it is cut, since the cut is what makes a table of a
	-- different size
	local moved = store.moved
	local left, right, top, bottom = math.huge, -math.huge, math.huge, -math.huge

	for at = 1, count do
		local pointX, pointY = points[at * 2 - 1], points[at * 2]
		if pointX == nil or pointY == nil then error("a corner of the shape is missing") end
		local x, y = store.left + pointX, store.top + pointY

		moved[at * 2 - 1], moved[at * 2] = x, y

		if x < left then left = x end
		if x > right then right = x end
		if y < top then top = y end
		if y > bottom then bottom = y end
	end

	if right <= clip.left or left >= clip.right or bottom <= clip.top or top >= clip.bottom then
		return self
	end

	if left < clip.left or top < clip.top or right > clip.right or bottom > clip.bottom then
		local corners = {}

		for at = 1, count * 2 do
			local point = moved[at]
			if point == nil then error("a corner of the shape is missing") end
			corners[at] = point
		end

		moved = clipPoints(clip, corners)
		count = #moved / 2
	end

	if count < 3 then
		return self
	end

	local batch, z, white = store.batch, store.z, store.white
	local halfWidth, halfHeight = store.halfWidth, store.halfHeight
	local firstX, firstY = moved[1], moved[2]
	if firstX == nil or firstY == nil then error("a corner of the shape is missing") end

	for at = 1, count - 2 do
		local x1, y1 = moved[at * 2 + 1], moved[at * 2 + 2]
		local x2, y2 = moved[at * 2 + 3], moved[at * 2 + 4]
		if x1 == nil or y1 == nil or x2 == nil or y2 == nil then
			error("a corner of the shape is missing")
		end
		batch:triangle(firstX / halfWidth - 1.0, 1.0 - firstY / halfHeight,
			x1 / halfWidth - 1.0, 1.0 - y1 / halfHeight,
			x2 / halfWidth - 1.0, 1.0 - y2 / halfHeight, z, colour,
			white)
	end

	return self
end

--- A box an app draws shapes in. The screen makes it and hands it to the draw of a canvas element:
--- what it is about is one element of one frame, and it is handed out again for the next.
---
--- What it is handed is the room inside the element's padding and border, and the shapes are drawn
--- from that room's corner. An element's own box, and how round its corners are, are there too: a
--- draw that paints the whole box -- a press's ripple covering the padding as well as the room --
--- reads them rather than working out where the element's edges are.
---@class wonderland.Canvas
---@field width number # How wide the room it was given is, in pixels
---@field height number # And how tall
---@field boxX number # Where the element's own box starts, from the room's corner: nought for an element with no padding
---@field boxY number
---@field boxWidth number # How big the element's own box is: the room plus its padding and border
---@field boxHeight number
---@field boxRadius number # How round its corners are, in pixels, as its style said
---@field barWidth number # The strip down the right of the box a scroll bar takes: nought when there is nothing to scroll
---@field barTop number # Where its thumb starts, from the room's corner
---@field barThumb number # And how tall that is
---@field barEnds number # How much of the strip each end keeps, which the style said
---@field store wonderland.Canvas.Store
local Canvas = {}
Canvas.__index = Canvas

-- Where a shape is written, and what it is cut by: what the screen points the canvas at before it
-- hands it over, and nothing an app is asked about.
---@class wonderland.Canvas.Store
---@field batch wonderland.QuadBatch
---@field clip wonderland.plugin.UI.Clip
---@field halfWidth number # Half the window, which a point is divided by to reach the frame's coordinates
---@field halfHeight number
---@field left number
---@field top number
---@field z number
---@field white number
---@field walk wl_walk? # The C walk that stopped at the canvas, which writes its rectangles
---@field moved number[] # The corners of the shape being drawn, moved into the frame's own coordinates

--- The canvas a screen draws with, made once and written into again for every draw: a canvas made
--- per draw would be a table per canvas per frame, and a frame allocates nothing of its own.
---@return wonderland.Canvas
function Canvas.new()
	return setmetatable({ width = 0, height = 0, store = { moved = {} } }, Canvas)
end

--- Points the canvas at a frame, a room and a clip: what the screen does before it hands the canvas
--- to an app, and what it does again for the next canvas of the frame.
---@param batch wonderland.QuadBatch
---@param clip wonderland.plugin.UI.Clip
---@param windowWidth number
---@param windowHeight number
---@param left number # Where the room is, in the coordinates the frame is clipped in
---@param top number
---@param width number
---@param height number
---@param z number # The depth the element is drawn at, as the frame is written with it
---@param white number # The picture a shape of no picture of its own is drawn with
---@return wonderland.Canvas
function Canvas:draw(batch, clip, windowWidth, windowHeight, left, top, width, height, z, white)
	local store = self.store

	store.batch, store.clip = batch, clip
	-- Half the window rather than the window: a point is divided by it to reach the frame's own
	-- coordinates, and half of a size does not change between one shape of a frame and the next.
	store.halfWidth, store.halfHeight = windowWidth * 0.5, windowHeight * 0.5
	store.left, store.top, store.z, store.white = left, top, z, white
	store.walk = nil

	self.width, self.height = width, height

	-- A canvas nobody said anything more about is its room: the screen tells it where the element's
	-- own box is, and how round it is, before it hands the canvas over.
	self.boxX, self.boxY, self.boxWidth, self.boxHeight, self.boxRadius = 0, 0, width, height, 0
	self.barWidth, self.barTop, self.barThumb, self.barEnds = 0, 0, 0, 0

	return self
end

--- A rectangle, with its top left corner at `x`, `y` and the size it is given. `radius` rounds its
--- corners, and a rectangle of no width or no height is nothing at all.
---@param x number
---@param y number
---@param width number
---@param height number
---@param colour string|wonderland.Color
---@param radius number? # How round its corners are, in pixels
---@return wonderland.Canvas
function Canvas:rect(x, y, width, height, colour, radius)
	if width <= 0 or height <= 0 then
		return self
	end

	local store = self.store
	local walk = store.walk

	if walk ~= nil and nativeRect ~= nil then
		local batch = store.batch
		local quads = batch.quads

		-- The walk's room rather than the batch's: a line or a polygon is written without the walk, and
		-- makes the batch grow without telling it.
		if quads >= walk.capacity then
			batch:reserve(quads + 1)
			walk.instances, walk.capacity = batch.instances, batch.capacity
		end

		batch.quads = quads + nativeRect(quads, colourOf(colour), walk, x, y, width, height, radius or 0)

		return self
	end

	local left, top = store.left + x, store.top + y
	local right, bottom = left + width, top + height
	local clip = store.clip
	local halfWidth, halfHeight = store.halfWidth, store.halfHeight

	-- A shape that is nowhere near the clip is not drawn, and one that is in it whole is drawn as
	-- it is: most shapes of most frames are one of those, and neither costs the cutting.
	if right <= clip.left or left >= clip.right or bottom <= clip.top or top >= clip.bottom then
		return self
	end

	local rgba = colourOf(colour)
	local cut = left < clip.left or top < clip.top or right > clip.right or bottom > clip.bottom

	if not cut then
		local batch = store.batch
		local r = batch.request

		-- A division and a subtract a corner rather than a call a corner: a shape of a canvas is
		-- drawn in the trace of the loop that draws it, and a helper called eight times a rectangle
		-- is the line the profiler reads as interpreted.
		r.left, r.top = left / halfWidth - 1.0, 1.0 - top / halfHeight
		r.right, r.bottom = right / halfWidth - 1.0, 1.0 - bottom / halfHeight
		r.z, r.colour, r.texture = store.z, rgba, store.white
		r.uv0, r.uv1 = 0, 0xFFFFFFFF
		r.own, r.blur, r.border, r.spread = 0, 0, 0, 0

		if radius ~= nil and radius > 0 then
			r.radius, r.band, r.hasBand, r.hasBox = radius, 1, 1, 0
			r.clipLeft, r.clipTop, r.clipRight, r.clipBottom = 0, 0, 0, 0
			batch:roundQuadFrom()
		else
			batch:quadFrom()
		end

		return self
	end

	-- What the clip cuts through is drawn as the part of it that shows, which is what keeps a
	-- spectrum inside the pane it is scrolled in from drawing over the rest of the screen. A corner
	-- of a box the clip cut is still a corner of the box, so the whole box is what the corners are
	-- worked out from. See `QuadBatch:roundQuad`.
	local drawnLeft = math.max(left, clip.left)
	local drawnTop = math.max(top, clip.top)
	local drawnRight = math.min(right, clip.right)
	local drawnBottom = math.min(bottom, clip.bottom)

	local batch = store.batch
	local r = batch.request

	r.left, r.top = drawnLeft / halfWidth - 1.0, 1.0 - drawnTop / halfHeight
	r.right, r.bottom = drawnRight / halfWidth - 1.0, 1.0 - drawnBottom / halfHeight
	r.z, r.colour, r.texture = store.z, rgba, store.white
	r.uv0, r.uv1 = 0, 0xFFFFFFFF
	r.own, r.blur, r.border, r.spread = 0, 0, 0, 0

	if radius ~= nil and radius > 0 then
		r.radius, r.band, r.hasBand, r.hasBox = radius, 1, 1, 1
		r.boxLeft, r.boxTop = left / halfWidth - 1.0, 1.0 - top / halfHeight
		r.boxRight, r.boxBottom = right / halfWidth - 1.0, 1.0 - bottom / halfHeight
		r.clipLeft, r.clipTop, r.clipRight, r.clipBottom = 0, 0, 0, 0

		batch:roundQuadFrom()
	else
		batch:quadFrom()
	end

	return self
end

--- An uploaded picture, or a part of it, stretched over a box: the frame of a panel in nine pieces, the
--- handle of a slider, a number of a counter that is drawn from a strip of them.
---
---   canvas:image(knob, x, y, knob.width, knob.height)
---   canvas:image(strip, x, y, 9, 13, { u0 = digit / 10, v0 = 0, u1 = (digit + 1) / 10, v1 = 1 })
---
--- What it takes is an asset, which is a picture the gpu has: a draw runs every frame, and uploading
--- is not something to do in one. A part is in fractions of the picture as the asset is, whatever
--- it shares a texture with, and is read here and not kept, so a caller keeps one table and writes
--- into it. Each picture that differs from the one drawn before it is a draw of its own on the gpu,
--- so what is drawn from the same one is best drawn together.
---@param asset wonderland.Asset
---@param x number
---@param y number
---@param width number
---@param height number
---@param part wonderland.UV? # Which part of the picture, all of it by default
---@param colour (string|wonderland.Color)? # What the picture is drawn through, as it is by default
---@return wonderland.Canvas
function Canvas:image(asset, x, y, width, height, part, colour)
	local texture = asset.texture

	if type(texture) ~= "number" then
		error("canvas:image takes a picture that is uploaded, which is what wonderland.Assets hands over", 2)
	end

	if width <= 0 or height <= 0 then
		return self
	end

	local store = self.store
	local clip = store.clip
	local left, top = store.left + x, store.top + y
	local right, bottom = left + width, top + height

	if right <= clip.left or left >= clip.right or bottom <= clip.top or top >= clip.bottom then
		return self
	end

	local whole = asset.uv
	local u0, v0, u1, v1 = 0, 0, 1, 1

	if whole ~= nil then
		u0, v0, u1, v1 = whole.u0, whole.v0, whole.u1, whole.v1
	end

	if part ~= nil then
		local across, down = u1 - u0, v1 - v0

		u0, v0, u1, v1 = u0 + part.u0 * across, v0 + part.v0 * down, u0 + part.u1 * across, v0 + part.v1 * down
	end

	-- What the clip cuts off is left out of the picture as it is left out of the box, so what shows
	-- is where it was and as large as it was.
	local drawnLeft, drawnTop = math.max(left, clip.left), math.max(top, clip.top)
	local drawnRight, drawnBottom = math.min(right, clip.right), math.min(bottom, clip.bottom)
	local perX, perY = (u1 - u0) / width, (v1 - v0) / height
	local halfWidth, halfHeight = store.halfWidth, store.halfHeight
	local batch = store.batch
	local r = batch.request

	r.left, r.top = drawnLeft / halfWidth - 1.0, 1.0 - drawnTop / halfHeight
	r.right, r.bottom = drawnRight / halfWidth - 1.0, 1.0 - drawnBottom / halfHeight
	r.z, r.colour, r.texture = store.z, colour ~= nil and colourOf(colour) or WHITE, texture
	r.uv0 = Quads.uv(u0 + (drawnLeft - left) * perX, v0 + (drawnTop - top) * perY)
	r.uv1 = Quads.uv(u0 + (drawnRight - left) * perX, v0 + (drawnBottom - top) * perY)
	r.own, r.blur, r.border, r.spread = 0, 0, 0, 0
	batch:quadFrom()
	-- A frame that only the canvases are new in has to look at the runs again: see
	-- `QuadBatch:findRuns`.
	batch.hasImages = true

	return self
end

--- A line from one point to another, as thick as it is told: what a playhead, a gridline or a scope
--- trace is drawn with.
---
--- It is drawn as a rectangle turned to face the way it goes, because that is what a line of a
--- thickness is, and the clip cuts it as the shape it comes to. A line of no length is a point and
--- one of no thickness is nothing, so neither is drawn.
---@param x1 number
---@param y1 number
---@param x2 number
---@param y2 number
---@param thickness number
---@param colour string|wonderland.Color
---@return wonderland.Canvas
function Canvas:line(x1, y1, x2, y2, thickness, colour)
	local dx, dy = x2 - x1, y2 - y1
	local length = math.sqrt(dx * dx + dy * dy)

	if length <= 0 or thickness <= 0 then
		return self
	end

	local half = thickness / 2
	-- Either side of the line, which is its direction turned a quarter turn.
	local nx, ny = -dy / length * half, dx / length * half
	local rgba = colourOf(colour)
	local points = {
		x1 + nx, y1 + ny,
		x2 + nx, y2 + ny,
		x2 - nx, y2 - ny,
		x1 - nx, y1 - ny,
	}

	return fan(self, points, rgba)
end

--- A circle, as a shape of as many sides as it is told: sixteen, or as many as make a side shorter
--- than a pixel where that is fewer.
---@param x number # Its middle
---@param y number
---@param radius number
---@param colour string|wonderland.Color
---@param sides number?
---@return wonderland.Canvas
function Canvas:circle(x, y, radius, colour, sides)
	if radius <= 0 then
		return self
	end

	local rgba = colourOf(colour)
	local count = sides or math.max(8, math.min(64, math.ceil(radius)))

	return fan(self, circlePoints(x, y, radius, count), rgba)
end

--- A shape of as many corners as are given, filled: the corners are `x1, y1, x2, y2`, and on.
---
--- What is drawn is the fan of them, so a shape that is not convex -- one that curves back on
--- itself -- is drawn as the fan of the corners and not as the shape. A spectrum, a waveform, a bar
--- and a meter are either convex or are several of these.
---@param points number[] # The corners of it, a pair of numbers each
---@param colour string|wonderland.Color
---@return wonderland.Canvas
function Canvas:polygon(points, colour)
	local rgba = colourOf(colour)

	return fan(self, points, rgba)
end

return Canvas
