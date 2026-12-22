-- Fonts an app carries with it: the bytes of a face, named as a family, so that a style can ask for
-- one without a file existing beside the executable.
--
--   local name = wonderland.embedFont("brand-icons", require("brand.assets.icons"))
--   sty():font(name)
--
-- A family of several weights is the same name registered once for each of them, and a style is drawn
-- in the one nearest the weight it asks for:
--
--   wonderland.embedFont("Brand", require("brand.assets.regular"), 400)
--   wonderland.embedFont("Brand", require("brand.assets.bold"), 700)
--
-- What is registered is the face's bytes; the reader turns them into a face when a style first
-- draws text in it. The name is what the style holds, and what the font manager asks this for before
-- it asks the machine's own fonts.
local embedded = {}

---@class wonderland.font.EmbeddedFace
---@field name string # What this one weight of the family is kept under
---@field weight number
---@field content string

---@type table<string, wonderland.font.EmbeddedFace[]>
local families = {}

--- Names a face by the bytes of a font file. The same name and weight again replaces it.
---@param name string
---@param content string
---@param weight number? # As CSS counts it; a face with one weight need not say
---@return string name
function embedded.register(name, content, weight)
	assert(type(name) == "string" and name ~= "", "an embedded font needs a name")
	assert(type(content) == "string" and content ~= "", "an embedded font needs its bytes")

	local family = families[name]
	if family == nil then
		family = {}
		families[name] = family
	end
	local face = { name = name .. "\1" .. (weight or 400), weight = weight or 400, content = content }
	for at = 1, #family do
		if family[at].weight == face.weight then
			family[at] = face
			return name
		end
	end
	family[#family + 1] = face
	return name
end

--- The face registered under a name nearest a weight, or nothing where the machine's own fonts are
--- what to ask. Between two as near, the heavier one: bold text should not come out lighter.
---@param name string
---@param weight number
---@return wonderland.font.EmbeddedFace?
function embedded.get(name, weight)
	local family = families[name]
	if family == nil then return nil end

	local best = family[1]
	for at = 2, #family do
		local face = family[at]
		local distance, bestDistance = math.abs(face.weight - weight), math.abs(best.weight - weight)
		if distance < bestDistance or (distance == bestDistance and face.weight > best.weight) then best = face end
	end
	return best
end

return embedded
