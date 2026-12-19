local wonderland = require("wonderland")

local div, text, sty = wonderland.div, wonderland.text, wonderland.sty

local SCREEN = sty():column():align("center"):justify("center"):gap(16):pad(24):fill():bg("#12141c"):fg("#edf0f7")
local BUTTON = sty():row():align("center"):justify("center"):size(200, 44):bg("#426bd9"):radius(10):shadow(0, 4, 10)
local TRACK = sty():row():wrel(1.0):h(20):pad(3):bg("#1b2029"):radius(10)
local NOTES = sty():row():wrel(1.0):h(90):pad(12):bg("#1b2029"):fg("#8d97a8"):radius(10):shadow(0, 3, 8, "#00000070")

---@alias WonderlandApp.Message
--- | "pressed"
--- | { type: "volume", value: number }
--- | { type: "notes", value: string }

---@class WonderlandApp: wonderland.App<WonderlandApp.Message>
---@field clicks number
---@field volume number
---@field notes string
local App = wonderland.app("Wonderland")

---@param self WonderlandApp
function App:init()
	self.clicks = 0
	self.volume = 0.4
	self.notes = "a field that takes\nmore than one line"
end

---@param self WonderlandApp
---@param window wonderland.RenderWindow
---@param assets wonderland.App.Assets
function App:view(window, assets)
	local dance = assets:gif("assets/test.gif")
	local frame = assert(dance:current())
	local times = self.clicks == 1 ? "time" : "times"

	return div()
		:style(SCREEN)
		:children(
			{
				div():style(sty():size(frame.width, frame.height):image(frame.texture, frame.uv)),
				div()
					:style(BUTTON)
					:hover(sty():bright(1.35))
					:active(sty():bright(0.7))
					:children("Press me")
					:onClick("pressed"),
				"Pressed " .. self.clicks .. " " .. times,
			},
			div()
				:style(TRACK)
				:slider({
					value = self.volume,
					min = 0,
					max = 1,
					onchange = |value| -> { type = "volume", value = value },
				})
				:children({
					div():style(sty():h(14):wrel(self.volume):bg("#4a6dbd"):radius(7)),
					div():style(sty():size(14, 14):bg("#c9d4e8"):radius(7)):thumb(),
				}),
			"Volume " .. string.format("%.2f", self.volume),
			div()
				:style(NOTES)
				:input({
					name = "notes",
					value = self.notes,
					multiline = true,
					maxLines = 4,
					grow = true,
					oninput = |value| -> { type = "notes", value = value }
				})
				:children(text(self.notes):style(sty():fg("#c8d2e0")))
		)
end

---@param self WonderlandApp
---@param message WonderlandApp.Message
function App:update(message, _window)
	if message == "pressed" then
		self.clicks = self.clicks + 1
	elseif type(message) == "table" and message.type == "volume" then
		self.volume = message.value
	elseif type(message) == "table" and message.type == "notes" then
		self.notes = message.value
	end
end

-- What the screen is doing, over it: f12 shows and hides it. An app being written has this in it,
-- and one that is finished is one with the line taken out.
App:plugin(wonderland.devtools.new())

App:run()
