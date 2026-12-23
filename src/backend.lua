-- Which GPU backend the app runs on.
--
-- Vulkan is the default; OpenGL is there for machines without it, and both the
-- build and the runtime have to agree on the choice, hence the one place:
--
--   OPENGL=1 lde ./examples/app.lua
--
-- A build for the web has WGSL shaders and nothing else, and runs on WebGPU.
--
-- A build embeds the shader flavor it was made for, so what the build left behind is what the
-- run is: asking for the flavor the other backend needs is asking for a module that was never
-- written, and a build for OpenGL run without OPENGL=1 is exactly that. The environment chooses
-- only when the build has both flavors, which is what a build with no setting leaves.
local spirv = pcall(require, "wonderland.shaders.main.vert.spv")
local glsl = pcall(require, "wonderland.shaders.main.vert.glsl")
local wgsl = pcall(require, "wonderland.shaders.main.vert.wgsl")

local name = os.getenv("OPENGL") and "opengl" or "vulkan"

if wgsl and not spirv and not glsl then
	name = "webgpu"
elseif spirv and not glsl then
	name = "vulkan"
elseif glsl and not spirv then
	name = "opengl"
end

---@type table<hood.InstanceBackend, { type: "spirv" | "glsl" | "wgsl", ext: "spv" | "glsl" | "wgsl" }>
local SHADERS = {
	vulkan = { type = "spirv", ext = "spv" },
	opengl = { type = "glsl", ext = "glsl" },
	webgpu = { type = "wgsl", ext = "wgsl" },
}

---@class wonderland.Backend
---@field name hood.InstanceBackend
---@field isOpenGL boolean # Whose samplers are part of their textures, and which here only has textures of four channels
---@field shaderType "spirv" | "glsl" | "wgsl" # What the backend's pipelines take
---@field shaderExt "spv" | "glsl" | "wgsl" # The embedded shader flavor that matches
local backend = {
	name = name,
	isOpenGL = name == "opengl",
	shaderType = SHADERS[name].type,
	shaderExt = SHADERS[name].ext,
}

return backend
