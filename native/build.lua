-- Compiles the layout build and solve for the target being built: the host for
-- `lde test`/`lde run`, and the phone or other platform for `lde compile --target`. What
-- comes out is a shared library beside the Lua module, which wonderland loads with pcall
-- and falls back from whenever it is missing or refuses the struct layout.
local build = require("lde-build")

local target = build.target
local isWindows = target:find("windows", 1, true) ~= nil or target:find("mingw", 1, true) ~= nil
local isMac = target:find("apple", 1, true) ~= nil or target:find("darwin", 1, true) ~= nil
local isMsvc = target:find("msvc", 1, true) ~= nil

local library = isWindows and "wonderland_native.dll"
	or (isMac and "wonderland_native.dylib" or "wonderland_native.so")

-- No fused multiply-add: the Lua walk multiplies and adds as two roundings, and the
-- native build and solve have to round exactly the same way on targets that can fuse them.
local args = { "-O2", "-ffp-contract=off", "-o", library, "native/wonderland_native.c" }

if isMac then
	args[#args + 1] = "-dynamiclib"
else
	args[#args + 1] = "-shared"
end

if not isWindows then
	args[#args + 1] = "-fPIC"
end

if not isWindows and not isMac then
	-- A missing symbol is a link error here rather than a crash on the first solve.
	args[#args + 1] = "-Wl,--no-undefined"
end

if isMsvc then
	args[#args + 1] = "-Wl,/OPT:REF"
end

if not isWindows then
	args[#args + 1] = "-lm"
end

build:cc(args)

if not build:exists(library) then
	error("wonderland-native's native library did not build: " .. library)
end
