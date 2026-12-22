-- A font at a size: the glyphs a line is drawn from, where each of them goes, and which face of a
-- chain draws it.
--
-- A font is a chain rather than a face. The first face is the one an app named and the ones after it
-- are read only when a character none of the faces read so far draws comes up. A run -- where every
-- glyph of a line goes -- is kept, because a screen of labels asks for the same strings over and over.
local ffi = require("ffi")
local Atlas = require("wonderland.font.atlas")
local reader = require("wonderland.font.reader")
local utf8 = require("utf8")

-- A glyph of a run. A run is measured once and drawn every frame, so this is an array of structs
-- rather than a table a glyph.
ffi.cdef [[
	typedef struct {
		float x;                      // where the ink is drawn horizontally, with subpixel precision
		int32_t y, width, height;     // where the ink is drawn vertically, in whole pixels
		uint32_t uv0, uv1;            // and the part of its picture it is, packed: see `packUv`
		float pen;                    // where the pen was when it was placed, from the start of its
		                              // line: where a caret before it sits
		float advance;                // how far it moved the pen
		uint32_t texture;             // the picture it is drawn from
		uint32_t cluster;             // the byte of the line it came from, from nought
		int32_t own;                  // whether that picture is of its own colours -- an emoji
	} wl_glyph;

	// One line of a run: the range of the run's glyphs that are its own, how wide it came out, and
	// which way it reads.
	typedef struct {
		int32_t first, count;
		int32_t rtl;
		double width;
	} wl_line;

	// A run as the C walk draws it: its two arrays, which the run itself keeps alive.
	typedef struct {
		const wl_glyph *glyphs;
		const wl_line *lines;
		double width, height;
		int32_t count, lineCount;
	} wl_run_view;
]]

local newRunView = ffi.typeof("wl_run_view")

-- A fraction of a picture as the whole number of 65535ths a quad keeps it in, which is what
-- narrowing a glyph's own fractions on every frame that draws it cost.
---@param value number
local function toUnit(value)
	return math.min(65535, math.max(0, math.floor(value * 65535 + 0.5)))
end

--- The part of its picture a glyph is, packed the way a quad keeps it: a 65535th across and a
--- 65535th down in one number, in each of the two corners.
---
--- A run is measured once and drawn every frame, and what a glyph is of its picture never changes
--- between them, so the narrowing is done here rather than four times over in every frame the run
--- is drawn in: see `wonderland.util.quad_batch`'s `uv`, which is what this is. What it is done
--- from is the glyph of the atlas, which keeps the fractions.
---@param into wonderland.font.PlacedGlyph
---@param from wonderland.font.Glyph
local function packUv(into, from)
	into.uv0 = toUnit(from.u0) + toUnit(from.v0) * 65536
	into.uv1 = toUnit(from.u1) + toUnit(from.v1) * 65536
end

--- The line box of a run: the font's line height, times how many lines there are.
---@class wonderland.font.Run
---@field width number # How far the pen moves over the widest of its lines
---@field height number
---@field lines wonderland.font.Line[]? # `wl_line`, one per line, from the top
---@field lineCount number # How many, since the array is not a Lua one
---@field glyphs wonderland.font.PlacedGlyph[]? # `wl_glyph`, one per glyph in the order they are drawn, nothing for an empty line
---@field count number # How many, since the array is not a Lua one
---@field id number # Stable for the life of the run: what a frame compares to tell whether a line changed
---@field view wl_run_view? # `wl_run_view`: the same run as the C walk reads it

--- One glyph of a run, placed from the run's top left corner. The language server cannot see an
--- ffi.cdef, so the fields are spelled out here.
---@class wonderland.font.PlacedGlyph: wl_glyph
---@field x number
---@field y number
---@field width number
---@field height number
---@field uv0 number # The part of its picture, packed as a quad keeps it: see `packUv`
---@field uv1 number
---@field pen number # Where the pen was when it was placed, from the start of its line
---@field advance number # And how far it moved it
---@field texture number
---@field cluster number # The byte of the line it came from, from nought
---@field own number # How it is drawn: 0 as a shape through the colour, 1 as its own picture, 2 as coverage

--- One line of a run.
---@class wonderland.font.Line: wl_line
---@field first number
---@field count number
---@field rtl number # Whether the line reads right to left, which is what a caret counts by
---@field width number

-- Runs are pure functions of the font, the string and the width it was cut to, so they are kept.
-- Bounded, because an app can invent strings forever, as a clock does.
local RUN_CACHE_LIMIT = 2048

-- Dropped a batch at a time: dropping one at a time leaves it evicting on every line after that.
local RUN_EVICT = RUN_CACHE_LIMIT / 2

-- One per measured line, never reused: two lines are the same line only if they are the same run.
local nextRunId = 0

-- Counts every atlas release in the process: when a font gives its sheets back, the glyphs it
-- measures next pack into new textures and at new positions, which is a change a screen's
-- remembered quads have to be told apart from even if a run id is offered again.
local atlasGeneration = 0

-- The character a line cut short ends with: one that is not in the string it is drawn for, so a
-- line that was cut can be told from a line that ends that way.
local ELLIPSIS = 0x2026

--- Whether a measurement is of a string drawn as it is or of one cut to a width.
---@param text string
---@param maxWidth number?
local function keyOf(text, maxWidth)
	if maxWidth == nil then
		return text
	end

	return string.format("%s\1%.2f", text, maxWidth)
end

--- One face at one pixel height, with whatever follows it for the characters it does not draw.
---@class wonderland.font.Font
---@field id number? # What an app and an element hold it by, given when a manager resolves it
---@field const spec wonderland.FontSpec # What it was resolved from, for a style to change one part of
---@field atlases wonderland.font.Atlas[] # The faces that have been read, the named one first
---@field pixelHeight number # What every face of the chain is read at, which is what a piece is shaped at
---@field glyphs table<number, { atlas: wonderland.font.Atlas, glyph: wonderland.font.Glyph }>
---@field ascent number
---@field descent number
---@field lineHeight number
---@field runs table<string, wonderland.font.Run>
---@field runCount number
---@field load fun(path: string, index: number?): wonderland.font.Face?
---@field pending { string, number? }[] # The fallbacks not read yet, in order
---@field pendingSources { string, number? }[] # And what the chain was made with, to put it back to
---@field recent table<number, string>? # The last lines measured, oldest first
---@field recentAt number?
---@field pieces wonderland.font.Piece[] # Where a line is cut into what one face draws of it
---@field piecesAt number # How many of them the line being measured came to
---@field pictures TextureManager? # Where a sheet is put, kept to make one again after a release
---@field baseSize number # The side a sheet started at
---@field characters string? # What the atlas was told to bake when it was made
---@field lastUsed number # The frame this font was last asked to measure something in
---@field used boolean? # Whether it has been asked since the last frame was flushed
local Font = {}
Font.__index = Font

--- How many times any font has given its pictures back. A walk keys its remembered quads on
--- this as well as on the nodes, because the glyphs a run was measured into live outside them.
---@return number
function Font.atlasGeneration()
	return atlasGeneration
end

--- One stretch of a line that one face draws, and what it was shaped into -- nothing where the reader
--- cannot shape, which is a stretch measured a character at a time.
---@class wonderland.font.Piece
---@field atlas wonderland.font.Atlas
---@field line number # Which line of the string it is on, from nought
---@field from number # The byte of the string it starts at, from one, as Lua counts strings
---@field to number
---@field base number # The byte its line starts at, from one
---@field index number # Which character of the decoded buffer it starts at, from nought
---@field chars number # How many characters of that buffer it draws
---@field shaped wonderland.font.Shaped?

---@param primary wonderland.font.Atlas
---@param opts { spec: wonderland.FontSpec, load: fun(path: string, index: number?): wonderland.font.Face?, fallbacks: (string|number)[][]? }
---@return wonderland.font.Font
function Font.new(primary, opts)
	---@type wonderland.font.Font
	local font = setmetatable({
	spec = opts.spec,
	atlases = { primary},
	pixelHeight = primary.pixelHeight,
	glyphs = {},
	ascent = primary.ascent,
	descent = primary.descent,
	lineHeight = primary.lineHeight,
	runs = {},
	runCount = 0,
	load = opts.load,
	pending = {},
	pieces = {},
	piecesAt = 0,
	-- What an atlas is made from again when the font's pictures are given back after a long idle:
	-- the face, the side its sheets start at, what it bakes and where its pictures are put.
	pictures = primary.pictures,
	baseSize = primary.baseSize,
	characters = opts.spec and opts.spec.characters or nil,
	pendingSources = {},
	lastUsed = 0,
	}, Font)

	-- Copied rather than held: the list belongs to the registry that made it, and a chain that
	-- read a fallback takes it off this one. Two copies of what the chain was made with are kept:
	-- one is worked through as fallbacks are read, and one is what it is put back to.
	for _, fallback in ipairs(opts.fallbacks or {}) do
			font.pending[#font.pending + 1] = { fallback[1], fallback[2]}
			font.pendingSources[#font.pendingSources + 1] = { fallback[1], fallback[2]}
		end

	return font
end

--- The face that draws a character: the ones already read, then the ones after them one at a time,
--- and the font's own face for a character none of them draws -- drawn as its missing glyph.
---
--- The chain's first face draws nearly every character, so that is answered before any loop is
--- entered: a loop here is a loop in the middle of a measurement, which is a trace the recorder
--- gives up on. What the first face does not draw -- a fallback, or a character no face draws --
--- is `atlasAfter`, once a character.
---@param codepoint number
---@return wonderland.font.Atlas
function Font:atlasFor(codepoint)
	local first = self.atlases[1]
	if first == nil then error("a font has no primary atlas") end

	if first:hasGlyph(codepoint) then
		return first
	end

	return self:atlasAfter(codepoint)
end

--- The line height a fallback is read at for its letters to be the size of the first face's. A size
--- is how tall a line is, and a font of Chinese or Japanese has far taller lines for the same letters:
--- read at the first face's height, its characters come out a sixth smaller than the text around them.
--- A face is only ever grown, and one that does not say how large its letters are is left as it was.
---@param first wonderland.font.Atlas
---@param face wonderland.font.Face
---@return number
local function matchedHeight(first, face)
	local height = first.pixelHeight
	local ownEm, faceEm = first.face.em, face.em
	if ownEm == nil or faceEm == nil then return height end
	local ratio = ownEm(first.face, height) / faceEm(face, height)
	return math.floor(height * math.max(1, math.min(1.5, ratio)) + 0.5)
end

--- The faces after the first that draw a character, reading fallbacks until one of them does.
---@param codepoint number
---@return wonderland.font.Atlas
function Font:atlasAfter(codepoint)
	local atlases = self.atlases
	local first = atlases[1]
	if first == nil then error("a font has no primary atlas") end

	for index = 2, #atlases do
		local atlas = atlases[index]

		if atlas:hasGlyph(codepoint) then
			return atlas
		end
	end

	while #self.pending > 0 do
		local fallback = table.remove(self.pending, 1)
		if fallback == nil then break end
		local face = self.load(fallback[1], fallback[2])

		if face ~= nil then
			local atlas = Atlas.new(face, matchedHeight(first, face), {
				pictures = first.pictures,
			})

			atlases[#atlases + 1] = atlas

			if atlas:hasGlyph(codepoint) then
				return atlas
			end
		end
	end

	return first
end

--- Where a character is drawn from and where it was packed. Kept: one lookup a character the first
--- time a line is measured and nothing after that.
---@param codepoint number
---@return { atlas: wonderland.font.Atlas, glyph: wonderland.font.Glyph }
function Font:glyphFor(codepoint)
	local known = self.glyphs[codepoint]

	if known ~= nil then
		return known
	end

	local atlas = self:atlasFor(codepoint)
	local entry = { atlas = atlas, glyph = atlas:glyph(codepoint)}

	self.glyphs[codepoint] = entry

	return entry
end

-- The characters of the line being measured, and the byte each of them starts at: what every pass
-- over a line reads instead of decoding the string again. A line is measured once and kept, but a
-- view being built measures hundreds of new lines at a time, and a `utf8.decode` call a character
-- is a loop inside the measurement's loop -- which is a trace the recorder gives up on ("inner
-- loop in root trace"). One pass decodes the line into these buffers, and the passes after it read
-- characters and bytes as numbers.
--
-- They are kept between measurements and grown for a string longer than the last one: a
-- measurement allocates neither tables nor buffers of its own.
---@type number
local decodeRoom = 0
---@type ffi.ptr<ffi.uint32_t>
local decodeCodepoints, decodeStarts

--- Grows the decoded-character buffers to hold a string this many bytes long.
---@param bytes number
local function reserveDecode(bytes)
	if bytes < decodeRoom then
		return
	end

	local size = decodeRoom > 0 and decodeRoom or 256

	while size < bytes + 1 do
		size = size * 2
	end

	decodeCodepoints = ffi.new("uint32_t[?]", size)
	decodeStarts = ffi.new("uint32_t[?]", size)
	decodeRoom = size
end

--- Every character of a string, decoded once into the buffers above: the codepoint of each and the
--- byte it starts at, and one past the last byte in the entry after the last character. What comes
--- back is how many characters the string holds.
---@param text string
---@return number
local function decode(text)
	local bytes = #text

	reserveDecode(bytes)

	local codepoints, starts = decodeCodepoints, decodeStarts
	local at, count = 1, 0

	while at <= bytes do
		local codepoint, after = utf8.decode(text, at)

		codepoints[count] = codepoint
		starts[count] = at
		count = count + 1
		at = after
	end

	starts[count] = bytes + 1

	return count
end

--- Cuts a string into the pieces one face draws of it and shapes each piece with that face: joining
--- and kerning are decisions a font makes about the letters beside each other, so a piece has to
--- be the whole of what one face draws. A piece whose face cannot be shaped is measured a character
--- at a time. The pieces go into an array the font keeps, so nothing here is allocated.
---
--- The characters come from the decoded buffer rather than from another walk of the string: this is
--- one flat pass over them, and the piece bookkeeping is a comparison each rather than a decode.
---@param self wonderland.font.Font
---@param text string
---@param count number # How many characters the string holds
---@return number glyphs # How many glyphs the pieces come to
---@return number lines # How many lines the string is
local function shapeAll(self, text, count)
	local codepoints, starts = decodeCodepoints, decodeStarts
	local pieces, pieceCount, glyphs = self.pieces, 0, 0
	local line, lineBase = 0, 1

	for at = 0, count - 1 do
		local codepoint = codepoints[at]

		if codepoint == 10 then
			-- A line break is no glyph, and the line after it starts at the byte after it.
			line = line + 1
			lineBase = starts[at + 1]
		else
			local atlas = self:glyphFor(codepoint).atlas
			local piece = pieceCount > 0 and pieces[pieceCount] or nil

			if piece == nil or piece.atlas ~= atlas or piece.line ~= line then
				pieceCount = pieceCount + 1
				piece = pieces[pieceCount]

				if piece == nil then
					piece = {}
					pieces[pieceCount] = piece
				end

				piece.atlas, piece.line, piece.from, piece.shaped = atlas, line, starts[at], nil
				piece.base, piece.index, piece.chars = lineBase, at, 0
			end

			piece.to = starts[at + 1] - 1
			piece.chars = piece.chars + 1
		end
	end

	self.piecesAt = pieceCount

	for index = 1, pieceCount do
		local piece = pieces[index]
		if piece == nil then error("a shaped piece is missing") end
		local shaped = piece.shaped

		if shaped == nil and reader.shapes(piece.atlas.face) then
			-- The whole of a line is shaped as the string it is rather than as a copy of it: a
			-- line in one face is the common case, and it is a string the collector does not
			-- pay for on every line of new text.
			local whole = piece.from == 1 and piece.to == #text
			shaped = reader.shape(piece.atlas.face, whole and text or text:sub(piece.from, piece.to),
				piece.atlas.pixelHeight)
			piece.shaped = shaped
		end

		glyphs = glyphs + (shaped ~= nil and #shaped.glyphs or piece.chars)
	end

	return glyphs, line + 1
end

--- Where every glyph of a line goes, measured once and kept. A width cuts each line to it, with
--- the last character a line can hold replaced by an ellipsis: what a long title in a short box is.
---@param text string
---@param maxWidth number?
---@return wonderland.font.Run
function Font:getRun(text, maxWidth)
	-- A font a screen has drawn in is one whose pictures are worth keeping: what is given back is
	-- the pictures of a font no screen has measured a line in for a long time.
	self.used = true

	-- A line that fits the width it is cut to is the line with no width at all: measuring it again
	-- would be a second cache entry for every width a window was ever drawn at.
	if maxWidth ~= nil then
		local whole = self:getRun(text)

		if whole.width <= maxWidth then
			return whole
		end
	end

	local key = keyOf(text, maxWidth)
	local cached = self.runs[key]

	if cached ~= nil then
		return cached
	end

	if self.runCount >= RUN_CACHE_LIMIT then
		-- The oldest lines are dropped rather than all of them: see `RUN_CACHE_LIMIT`.
		local recent, at = self.recent, self.recentAt
		if recent == nil or at == nil then error("the run cache has no eviction cursor") end

		for _ = 1, RUN_EVICT do
				local oldest = recent[at]

				if oldest ~= nil then
					recent[at] = nil
					self.runs[oldest] = nil
					self.runCount = self.runCount - 1
				end

				at = at % RUN_CACHE_LIMIT + 1
			end

		self.recentAt = at
	end

	-- How many lines the string is and how many glyphs they come to, counted from the shaped pieces
	-- rather than the characters: a ligature is one glyph of two characters. Both arrays are made
	-- once, before anything is placed. The string is read once, into the decoded-character buffers:
	-- every pass after this one reads numbers rather than decoding the string again.
	self.piecesAt = 0

	local characters = decode(text)
	local glyphCount, lineCount = shapeAll(self, text, characters)

	---@type ffi.ptr<wl_glyph>?
	local array = glyphCount > 0 and ffi.new("wl_glyph[?]", glyphCount) or nil
	local lines = ffi.new("wl_line[?]", lineCount)
	local lineStep = math.floor(self.lineHeight + 0.5)
	local pieces, piecesAt = self.pieces, self.piecesAt
	local codepoints, starts = decodeCodepoints, decodeStarts
	local pieceAt = 1
	local widest, written, drawn = 0, 0, 0
	local ascent = math.floor(self.ascent + 0.5)

	for line = 0, lineCount - 1 do
			local baseline = ascent + line * lineStep
			local first = written
			local pen, rtl, ltrBytes = 0.0, 0, 0

			-- The pieces of this line, in the order they are read: where a glyph goes and how far it
			-- moves the pen are the shaper's answers rather than a sum of advances, so what is kerned
			-- together lands where the font put it.
			while pieceAt <= piecesAt do
				local piece = pieces[pieceAt]
				if piece == nil or piece.line ~= line then break end
				local atlas, shaped = piece.atlas, piece.shaped
				-- Bytes are counted from the start of the line, not of the string: that is how a caret is
				-- counted -- a line and a byte of it, and nothing about the lines around it.
				local base = piece.base - 1

				if shaped ~= nil then
					local glyphs = shaped.glyphs
					local piecePen = 0.0

					for index = 1, #glyphs do
							local glyph = glyphs[index]
							-- Where the pen is for this glyph, and which copy of it is drawn there: a glyph
							-- kept at the fraction of a pixel the pen is at is drawn from that copy, on the
							-- pixel it starts at, and the sampler never spreads it over two.
							local phase, x = atlas:phaseOf(pen + glyph.x)
							local ink = atlas:byGlyph(glyph.glyph, math.floor(glyph.advance + 0.5), phase)
							local into = assert(array)[written]
							---@cast into wonderland.font.PlacedGlyph

							into.x = x + ink.left
							into.y = math.floor(baseline + ink.top + 0.5)
							into.width, into.height = ink.width, ink.height
							packUv(into, ink)
							into.pen, into.advance = pen + piecePen, glyph.advance
							into.texture = ink.texture
							into.cluster = piece.from - 1 - base + glyph.cluster
							into.own = ink.colour and 1 or 2

							-- The pen position is the advances before it, not where the glyph was drawn: a
							-- mark is drawn where it sits on a letter and moves nothing, and a caret is a pen.
							piecePen = piecePen + glyph.advance
							written = written + 1
						end

					pen = pen + shaped.width

					-- A line is set the way most of it is set, counted in bytes. Cutting a line by face
					-- cannot arrange a line of two directions the way a bidi pass over the whole of it
					-- would; what matters here is the line a caret is counted along.
					if shaped.rtl then
						rtl = rtl + (piece.to - piece.from + 1)
					else
						ltrBytes = ltrBytes + (piece.to - piece.from + 1)
					end
				else
					-- The characters of this piece come from the decoded buffer, where each is a
					-- number and its byte: decoding the string here would be a loop inside the
					-- placement's loop, which is a trace the recorder gives up on.
					local index = piece.index

					for offset = 0, piece.chars - 1 do
						local codepoint = codepoints[index + offset]
						local phase, x = atlas:phaseOf(pen)
						local glyph = atlas:glyph(codepoint, phase)
						local into = assert(array)[written]
						---@cast into wonderland.font.PlacedGlyph

						into.x = x + glyph.left
						into.y = math.floor(baseline + glyph.top + 0.5)
						into.width, into.height = glyph.width, glyph.height
						packUv(into, glyph)
						into.pen, into.advance = pen, glyph.advance
						into.texture = glyph.texture
						into.cluster = starts[index + offset] - 1 - base
						into.own = glyph.colour and 1 or 2

						pen = pen + glyph.advance
						written = written + 1
					end
				end

				pieceAt = pieceAt + 1
			end

			local total, width, from, count = written - first, pen, first, written - first

			rtl = rtl > ltrBytes and 1 or 0

			-- A line too wide for its room is cut to it, with an ellipsis where it was cut: what is kept
			-- is what fits beside the ellipsis, so the cut is where the pen stops fitting.
			if maxWidth ~= nil and width > maxWidth then
				local dots = self:glyphFor(ELLIPSIS).glyph
				local budget = maxWidth - dots.advance
				local kept, used = 0, 0.0

				if rtl ~= 0 then
					-- A line that reads right to left ends at its left, so it is cut from the left: what
					-- is kept is the end that still fits and the ellipsis goes at the left of it.
					for at = total - 1, 0, -1 do
							local advance = assert(array)[first + at].advance

							if used + advance > budget then break end

							used, kept = used + advance, kept + 1
						end
				else
					local at = 0

					while at < total and used + assert(array)[first + at].advance <= budget do
						used, kept, at = used + assert(array)[first + at].advance, kept + 1, at + 1
					end
				end

				-- What is kept is moved rather than measured again, so it is moved by where its own far
				-- edge has to be.
				local keepFrom = rtl ~= 0 and first + (total - kept) or first
				local keepTo = rtl ~= 0 and first + total - 1 or first + kept - 1
				local left, right, seen = 0.0, 0.0, false

				for at = keepFrom, keepTo do
						local glyph = assert(array)[at]
						local edge = glyph.pen + glyph.advance

						if not seen or glyph.pen < left then left = glyph.pen end
						if not seen or edge > right then right = edge end
						seen = true
					end

				local shift, dotsPen = 0.0, right

				if rtl ~= 0 then
					shift, dotsPen = dots.advance - left, 0.0
				end

				if shift ~= 0 then
					for at = keepFrom, keepTo do
							local into = assert(array)[at]

							into.x = into.x + shift
							into.pen = into.pen + shift
						end
				end

				-- The ellipsis takes the place of a dropped glyph: the first of them where the line reads
				-- left to right, the last where it reads the other way.
				local into = assert(array)[rtl ~= 0 and keepFrom - 1 or first + kept]
				---@cast into wonderland.font.PlacedGlyph

				into.x = math.floor(dotsPen + 0.5) + dots.left
				into.y = math.floor(baseline + dots.top + 0.5)
				into.width, into.height = dots.width, dots.height
				packUv(into, dots)
				into.pen, into.advance = dotsPen, dots.advance
				into.texture = dots.texture
				into.cluster = rtl ~= 0 and 0 or (kept < total and assert(array)[first + kept].cluster or 0)
				into.own = dots.colour and 1 or 2

				width = dots.advance + right - (rtl ~= 0 and left or 0)
				from, count = rtl ~= 0 and keepFrom - 1 or first, kept + 1
			end

			lines[line].first, lines[line].count = from, count
			lines[line].rtl = rtl
			lines[line].width = width
			drawn = drawn + count

			if width > widest then
				widest = width
			end
		end

	nextRunId = nextRunId + 1

	---@cast lines wonderland.font.Line[]
	---@cast array wonderland.font.PlacedGlyph[]?

	---@type wonderland.font.Run
	local run = {
	width = widest,
	height = lineStep * lineCount,
	lines = lines,
	lineCount = lineCount,
	glyphs = array,
	count = drawn,
	id = nextRunId,
	view = newRunView(array, lines, widest, lineStep * lineCount, drawn, lineCount),
	}

	self.runs[key] = run
	self.runCount = self.runCount + 1

	local recent = self.recent

	if recent == nil then
		recent = {}
		self.recent, self.recentAt = recent, 1
	end

	recent[self.recentAt] = key
	self.recentAt = self.recentAt % RUN_CACHE_LIMIT + 1

	return run
end

--- Gives the font's pictures back, and everything measured into them: the sheets and their textures,
--- the glyphs packed in them, and the lines measured against those glyphs. What is left is the face
--- and the size, so a screen that draws in this font again packs it afresh rather than reading a
--- font file again.
function Font:releaseAtlases()
	local atlases = self.atlases
	local primary = atlases[1]
	if primary == nil then error("a font has no primary atlas") end

	atlasGeneration = atlasGeneration + 1

	for index = 1, #atlases do
		atlases[index]:release()
	end

	self.atlases = {
		Atlas.new(primary.face, self.pixelHeight, {
			pictures = self.pictures,
			size = self.baseSize,
		}),
	}

	-- The fallbacks are read as they are needed again: what was read for this chain is given back
	-- with the pictures, and a line that needs one reads it once more.
	self.pending = {}

	for _, source in ipairs(self.pendingSources) do
		self.pending[#self.pending + 1] = { source[1], source[2] }
	end

	self.glyphs = {}
	self.runs = {}
	self.runCount = 0
	self.recent = nil
	self.recentAt = nil
	self.pieces = {}
	self.piecesAt = 0
end

--- The rest of a chain's atlases, flushed: a chain has one face almost every time, and that one
--- is flushed without a loop by its caller. The loop lives here so a loop is not entered from the
--- frame's recording -- see `Atlas:flush` and `flushRest` there.
---@param atlases wonderland.font.Atlas[]
local function flushRest(atlases)
	for index = 2, #atlases do
		atlases[index]:flush()
	end
end

--- What has been packed since the last frame, put into the pictures the screen samples, and the
--- pictures of a font that no screen has drawn in for a while given back.
---
--- `frame` is the manager's count of the frames it has flushed, and `unusedFor` how many of them a
--- font may go without a line measured in it before its pictures are given back: a session that
--- asks for a size once pays for it while it shows it, and not for the rest of the day. Without a
--- frame, which is a test asking what a font packed, nothing is given back.
---@param frame number?
---@param unusedFor number?
---@return boolean released
function Font:flush(frame, unusedFor)
	local released = false

	if frame ~= nil then
		if self.used then
			self.used = false
			self.lastUsed = frame
		elseif frame - self.lastUsed > assert(unusedFor) then
			-- A font that has nothing packed is already as small as a release would make it: what
			-- it is asked for is the frame it is given back, not one every time it is idle.
			local firstAtlas = self.atlases[1]
			if firstAtlas == nil then error("a font has no primary atlas") end
			if #self.atlases > 1 or #firstAtlas.sheets > 0 or self.runCount > 0 then
				self:releaseAtlases()
				released = true
			end

			self.lastUsed = frame
		end
	end

	local atlases = self.atlases
	local first = atlases[1]

	if first ~= nil then
		first:flush()
	end

	if #atlases > 1 then
		flushRest(atlases)
	end

	return released
end

return Font
