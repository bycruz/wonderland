-- wonderland: a UI library, from declaring a screen to running it.
--
--   local wonderland = require("wonderland")
--   local div, sty = wonderland.div, wonderland.sty
--
--   ---@class ExampleApp: wonderland.App
--   local App = wonderland.app("Wonderland")
--
--   function App:view() return div():style(sty():fill()) end
--   function App:update(message) end
--
--   App:run()
--
--   wonderland.div       make an element
--   wonderland.text      make a line of text
--   wonderland.memo      reuse a subtree built last frame when its key and version are unchanged
--   wonderland.sty       make a style
--   wonderland.Layout    lay a screen of elements out, with no window needed
--   wonderland.Element   the type those builders make
--   wonderland.app(title) an app: the window and the plugins a screen needs, installed
--   wonderland.run(app)  run one, if you would rather not call `app:run()`
--   wonderland.headless  the same screen with no window, for tests and screenshots
--   wonderland.devtools  what a screen is doing, drawn by the screen: see `wonderland.devtools`
--   wonderland.embedFont(name, bytes) a face an app carries, for `sty():font(name)`
--
-- Pictures are loaded with the asset manager an app is handed when its window is made -- an
-- app's `self.assets`, and a headless screen's `screen.assets`:
--
--   local logo = self.assets:image("logo.png")
--   div():style(sty():size(logo.width, logo.height):image(logo.texture, logo.uv))
local app = require("wonderland.app")
local element = require("wonderland.element")
local style = require("wonderland.style")
local time = require("wonderland.time")
local Assets = require("wonderland.util.assets")
local embedded = require("wonderland.font.embedded")

---@class wonderland
---@field div fun(): wonderland.Element
---@field text fun(value: string): wonderland.Element
---@field memo fun(key: wonderland.MemoKey, version: unknown, build: fun(): wonderland.IntoElement): wonderland.Element
---@field sty fun(): wonderland.StyleBuilder
---@field Layout wonderland.layout
---@field Element wonderland.Element
---@field Assets wonderland.Assets # The class pictures are loaded through, for one wired by hand
---@field headless wonderland.headless
---@field devtools wonderland.Devtools # A panel of what a screen is doing, for an app being written
---@field time wonderland.time.Time # Seconds on a clock that only goes forwards
---@field app fun<Message>(title: string?): wonderland.App<Message>
---@field run fun(app: wonderland.App)
---@field embedFont fun(name: string, content: string, weight: number?): string # Names a face by its bytes, for `sty():font`
local wonderland = {
	div = element.div,
	text = element.text,
	memo = element.memo,
	sty = style.new,

	Layout = require("wonderland.layout"),
	Element = element.Element,
	Assets = Assets,
	headless = require("wonderland.headless"),
	devtools = require("wonderland.devtools"),
	time = time,
	app = app.new,
	run = app.run,
	embedFont = embedded.register,
}

return wonderland
