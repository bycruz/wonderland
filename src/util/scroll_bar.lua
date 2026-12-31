-- Where the thumb of a scroll bar is: what draws it, what a press on it is measured against and what
-- a canvas is told have to be the same bar, or a person takes hold of one that is not where it looks.
-- The C walk has the same sums in `wl_bar_quads`.
local scrollBar = {}

--- The thumb of a box that has something to scroll, from the box's own top.
---@param node wonderland.Node
---@param bar { max: number, least: number, ends: number }
---@return number top
---@return number thumb # How tall it is
---@return number span # How far it can go
---@return number ends # The room at both ends of the bar it stays out of
function scrollBar.of(node, bar)
	local height = node.height
	local ends = bar.ends

	-- A box with no room for both ends has two that meet, and nothing between them.
	if ends * 2 > height then
		ends = height * 0.5
	end

	local room = height - ends * 2
	local thumb = room * (height / (height + bar.max))

	if thumb < bar.least then
		thumb = bar.least
	end

	if thumb > room then
		thumb = room
	end

	local span = room - thumb
	local at = math.min(math.max(node.scroll / bar.max, 0), 1)

	return ends + (span > 0 and at * span or 0), thumb, span, ends
end

return scrollBar
