-- Where the fonts on a machine are, and the walk that reads what they are called.
--
--   local scan = require("wonderland.font.scan")
--   local dirs = scan.dirs()                    -- this machine's own font directories
--   local faces = scan.faces(dirs)              -- one record a font, by the name it is found by
--
-- A font is megabytes of outlines behind a two-kilobyte header, so the header is what is read: a walk
-- of a machine's font directories is a few hundred seeks rather than a few hundred megabytes.
--
-- Reading a directory is the one thing the C library does not spell the same way on two platforms,
-- which is what `fs` is for; the header parsing is in `wonderland.font.sfnt`.
local ffi = require("ffi")
local jit = require("jit")
local fs = require("fs")
local sfnt = require("wonderland.font.sfnt")

local scan = {}

--- What a walk's result depends on, so a cached copy can be checked before it is used.
---@class wonderland.font.ScanDeps
---@field dirs { path: string, mtime: number }[] # Every directory listed and when it last changed
---@field files { path: string, size: number, mtime: number }[] # Every font file opened and its identity
---@field missing string[] # Every given directory that did not exist

-- One face of one font file, as a walk finds it: which file, which font in it, and what it says it
-- is called. It is the registry's `wonderland.font.Face`, which reader.lua declares, not a second
-- class of the same name: a face is what a lookup answers with.

local isWindows = ffi.os == "Windows"
local isWeb = jit.arch == "wasm32"
local SEP = isWindows and "\\" or "/"

--- The entries in a directory, or nothing where the path is not one. `fs` owns the platform's own
--- directory walk -- and the FFI declarations it needs -- so the same call answers on every
--- platform without a second declaration of `FindFirstFileA` in the same C namespace.
---@param path string
---@return fs.DirEntry[]?
local function listDir(path)
	local iter = fs.readdir(path)

	if iter == nil then return nil end

	local entries = {}

	for entry in iter do entries[#entries + 1] = entry end

	return entries
end

-- How deep under a font directory the walk goes: fonts sit a directory or two down everywhere, and a
-- directory that links back to one above it is a walk with no end to it.
local MAX_DEPTH = 12

-- What a font file is called, which is all there is to go on before its header is read.
local FONT_FILES = { [".ttf"] = true, [".otf"] = true, [".ttc"] = true, [".otc"] = true }

--- A variable of the environment a scan reads, or of this process's own where the caller named no
--- environment: a test hands a table rather than moving the machine it runs on.
---@param env { [string]: string? }?
---@param name string
---@return string?
local function variable(env, name)
	if env ~= nil then return env[name] end

	return os.getenv(name)
end

--- Where each platform keeps fonts, the system's own and the user's. What a registry is handed when
--- the caller did not say where to look.
---@param env { [string]: string? }?
local function platformDirs(env)
	---@type string
	local home = variable(env, "HOME") or ""

	-- A font a user installed without being an administrator goes to a directory of theirs rather
	-- than into the system's.
	if isWindows then
		local root = variable(env, "SystemRoot") or "C:\\Windows"
		local appData = variable(env, "LOCALAPPDATA")

		return appData ~= nil
			? { root .. "\\Fonts", appData .. "\\Microsoft\\Windows\\Fonts" }
			: { root .. "\\Fonts" }
	end

	-- The Supplemental directories on a Mac are under these and are walked with them.
	if ffi.os == "OSX" then
		return { "/System/Library/Fonts", "/Library/Fonts", "/Network/Library/Fonts",
			home .. "/Library/Fonts" }
	end

	-- Android keeps the system's fonts at the root, product fonts beside them, and nothing in
	-- the user's home: an app's own files are not where the platform's typefaces live.
	if jit.android then
		return { "/system/fonts", "/product/fonts", "/system_ext/fonts" }
	end

	-- A page cannot read the machine's fonts. It has the ones that come with it, and the one the build
	-- left in this library: what an app brings is often for one script only, and has no letters.
	if isWeb then
		local builtIn = "/tmp/wonderland-fonts"
		if not fs.isdir(builtIn) then
			fs.mkdir(builtIn)
			fs.write(builtIn .. "/Roboto.ttf", require("wonderland.font.roboto"))
		end
		return { "fonts", builtIn }
	end

	---@type string
	local data = variable(env, "XDG_DATA_HOME") or (home .. "/.local/share")
	-- A data directory is icons, themes and applications as well as fonts, and it is the fonts
	-- directory of it that holds fonts: a walk of the whole of one finds no font in the rest and
	-- spends seconds of startup on a desktop's hundred thousand directories.
	local dirs = { "/usr/share/fonts", "/usr/local/share/fonts", "/usr/share/X11/fonts",
		data .. "/fonts", home .. "/.fonts" }

	-- A sandboxed app -- a flatpak, a snap -- sees the machine's filesystem under /run/host and not
	-- at the root, so the machine's own fonts are at none of the paths above.
	if env == nil and listDir("/run/host/fonts") ~= nil then dirs[#dirs + 1] = "/run/host/fonts" end

	return dirs
end

-- Where fonts are, relative to the root of a filesystem: what a root handed to a registry is walked
-- for, since a root is a filesystem and not a font directory.
local PLATFORM_PATHS = { "usr/share/fonts", "usr/local/share/fonts", "usr/share/X11/fonts",
	"Windows/Fonts", "System/Library/Fonts", "Library/Fonts" }

--- Adds the font directories under a filesystem root, or the root itself where it has none of them,
--- which is what makes a registry pointed at a root and one pointed at a directory mean one thing.
---@param root string
---@param dirs string[]
local function addUnder(root, dirs)
	local found = false

	for _, relative in ipairs(PLATFORM_PATHS) do
		local dir = root .. SEP .. (relative:gsub("/", SEP))

		if listDir(dir) ~= nil then
			dirs[#dirs + 1] = dir
			found = true
		end
	end

	if not found then dirs[#dirs + 1] = root end
end

--- Where a registry looks, given what it was made with. Directories of its own replace the
--- platform's, which is the whole of what makes a scan something a test can depend on. An
--- environment given in place of this process's is what makes the platform's own answer one a test
--- can depend on too.
---@param opts { dirs: string[]?, roots: string[]?, env: { [string]: string? }? }?
---@return string[] dirs
---@return boolean isPlatform
function scan.dirs(opts)
	if opts == nil or (opts.dirs == nil and opts.roots == nil) then return platformDirs(opts and opts.env), true end

	local dirs = {}

	for _, dir in ipairs(opts.dirs ?? {}) do dirs[#dirs + 1] = dir end
	for _, root in ipairs(opts.roots ?? {}) do addUnder(root, dirs) end

	return dirs, false
end

--- The reads of one open file, as the header parser wants them: it seeks, which is what keeps a font
--- file from being read whole to learn its name.
---@param file file*
---@return wonderland.font.Reader
local function readerOf(file)
	return function(offset, length)
		if file:seek("set", offset) == nil then return nil end

		return file:read(length)
	end
end

-- FreeType and HarfBuzz both read the weight to open a variable font at from the upper half of a
-- face's index. The other platforms' readers take the index as a place in a collection alone.
local OPENS_INSTANCES = isWeb or (jit.os == "Linux" and rawget(jit, "android") ~= true)

--- Every face of one font file, added to the index. A file that is not a font, that is cut off, or
--- that holds no name to be found by is skipped rather than raised: a font directory holds whatever
--- has been put in it, and a file nothing can read is a font missing from a list, not a crash.
---@param path string
---@param faces wonderland.font.Face[]
---@param deps wonderland.font.ScanDeps
local function indexFile(path, faces, deps)
	local stat = fs.stat(path)
	local file = io.open(path, "rb")

	if file == nil then return end

	if stat ~= nil then
		deps.files[#deps.files + 1] = { path = path, size = tonumber(stat.size),
			mtime = tonumber(stat.modifyTime) }
	end

	local reader = readerOf(file)
	local offsets = sfnt.offsets(reader)

	if offsets ~= nil then
		for at, offset in ipairs(offsets) do
			local names = sfnt.names(reader, offset)

			if names ~= nil then
				local weights = OPENS_INSTANCES and sfnt.weights(reader, offset) or nil

				if weights == nil then
					faces[#faces + 1] = { path = path, family = names.family, subfamily = names.subfamily,
						weight = names.weight, italic = names.italic, index = at - 1 }
				else
					for _, named in ipairs(weights) do
						faces[#faces + 1] = { path = path, family = names.family, subfamily = names.subfamily,
							weight = named.weight, italic = names.italic, index = at - 1 + named.instance * 65536 }
					end
				end
			end
		end
	end

	file:close()
end

-- What a data directory keeps beside its fonts, and that no font of a machine is under: a walk that
-- starts at a filesystem root -- which is what a root with none of the platform's font paths comes
-- to -- stops at these rather than reading every icon theme and translation a machine has.
local NOT_FONTS = {
	icons = true, themes = true, applications = true, backgrounds = true, sounds = true,
	locale = true, mime = true, pixmaps = true,
}

-- A listed directory and its modification time, taken before the listing so a file added while the
-- walk runs makes the next check see a newer directory rather than a cache missing it.
---@param dir string
---@param deps wonderland.font.ScanDeps
---@return fs.DirEntry[]?
local function listRecorded(dir, deps)
	local stat = fs.stat(dir)
	local listing = listDir(dir)

	if listing == nil then return nil end

	if stat ~= nil then
		deps.dirs[#deps.dirs + 1] = { path = dir, mtime = tonumber(stat.modifyTime) }
	end

	return listing
end

--- Walks a directory and everything under it, indexing every font file. A listing that was handed in
--- is used rather than made again: a directory is listed once, and what comes back says both what is
--- in it and that it is a directory at all.
---@param dir string
---@param faces wonderland.font.Face[]
---@param entries fs.DirEntry[]?
---@param level number
---@param deps wonderland.font.ScanDeps
local function walk(dir, faces, entries, level, deps)
	local listing = entries

	if listing == nil then
		if level > MAX_DEPTH then return end
		listing = listRecorded(dir, deps)
		if listing == nil then return end
	end

	for _, entry in ipairs(listing) do
		local path = dir .. SEP .. entry.name
		local isDirectory = entry.type == "dir" or (entry.type ~= "file" and fs.isdir(path))

		if isDirectory then
			if NOT_FONTS[entry.name:lower()] == nil and level < MAX_DEPTH then
				walk(path, faces, nil, level + 1, deps)
			end
		elseif FONT_FILES[((entry.name:match("%.[^%.]+$") or ""):lower())] then
			indexFile(path, faces, deps)
		end
	end
end

--- Every face of every font under these directories, added to the list given where there is one: a
--- registry keeps one index of a machine -- several directories of it, and a directory listed once
--- however many paths lead to it -- so what a walk finds goes into the list it is already holding.
---
--- Beside the faces, what the result depends on is recorded: every directory listed, every font file
--- opened, and every given directory that was not there. A cached index is checked against those
--- before it is used.
---
--- The order is the filesystem's, which is not something two runs agree on: what sorts them is the
--- registry, which is where what a lookup answers with is decided.
---@param dirs string[]
---@param into wonderland.font.Face[]?
---@param deps wonderland.font.ScanDeps?
---@return wonderland.font.Face[] faces
---@return wonderland.font.ScanDeps deps
function scan.faces(dirs, into, deps)
	local faces = into or {}
	local records = deps or { dirs = {}, files = {}, missing = {} }

	for _, dir in ipairs(dirs) do
		local listing = listRecorded(dir, records)

		if listing == nil then
			records.missing[#records.missing + 1] = dir
		else
			walk(dir, faces, listing, 0, records)
		end
	end

	return faces, records
end

return scan
