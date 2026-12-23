-- The faces a scan found, kept between launches so a machine's fonts are not read again on every start.
--
--   local cache = require("wonderland.font.cache")
--   local path = cache.path()
--   local faces = cache.load(path, dirs)
--   cache.save(path, dirs, deps, faces)
--
-- The file is plain data parsed by hand: a version, the platform, the directories walked, what the
-- walk depended on, and the faces themselves. A file that is corrupt, truncated, from another version
-- or platform, or older than what is on disk is not an error; `load` simply returns nothing and the
-- caller scans as it normally would.
local bit = require("bit")
local ffi = require("ffi")
local jit = require("jit")
local fs = require("fs")

local cache = {}

local VERSION = "1"
local MAGIC = "WONDERLAND-FONT-CACHE"
local MAX_SIZE = 16 * 1024 * 1024
local isWindows = ffi.os == "Windows"
local SEP = isWindows and "\\" or "/"

local PLATFORM = (jit.android and "Android" or jit.os) .. "/" .. jit.arch

---@param env { [string]: string? }?
---@param name string
---@return string?
local function variable(env, name)
	if env ~= nil then return env[name] end

	return os.getenv(name)
end

---@param value string?
---@return string?
local function nonEmpty(value)
	if value == nil or value == "" then return nil end

	return value
end

--- Where this platform keeps a cache file for wonderland, or nothing where it has none.
---@param env { [string]: string? }?
---@return string?
function cache.path(env)
	-- What a page writes is gone when it is loaded again.
	if jit.android or jit.arch == "wasm32" then return nil end

	if isWindows then
		local base = nonEmpty(variable(env, "LOCALAPPDATA"))
		if base == nil then return nil end

		return base .. SEP .. "wonderland" .. SEP .. "fonts.cache"
	end

	if ffi.os == "OSX" then
		local home = nonEmpty(variable(env, "HOME"))
		if home == nil then return nil end

		return home .. "/Library/Caches/wonderland/fonts.cache"
	end

	local base = nonEmpty(variable(env, "XDG_CACHE_HOME"))
	if base == nil then
		local home = nonEmpty(variable(env, "HOME"))
		if home == nil then return nil end
		base = home .. "/.cache"
	end

	return base .. "/wonderland/fonts.cache"
end

local ESCAPES = { ["\\"] = "\\\\", ["\t"] = "\\t", ["\r"] = "\\r", ["\n"] = "\\n" }

---@param text string
local function escape(text)
	return (text:gsub("[\\\t\r\n]", ESCAPES))
end

local UNESCAPES = { t = "\t", r = "\r", n = "\n", ["\\"] = "\\" }

---@param char string
local function unescapeChar(char)
	return UNESCAPES[char] ?? char
end

---@param text string
local function unescape(text)
	if text:find("\\", 1, true) == nil then return text end

	return (text:gsub("\\(.)", unescapeChar))
end

---@param line string
---@return string[]
local function split(line)
	local fields = {}
	local start = 1

	while true do
		local at = line:find("\t", start, true)
		if at == nil then
			fields[#fields + 1] = line:sub(start)
			return fields
		end
		fields[#fields + 1] = line:sub(start, at - 1)
		start = at + 1
	end
end

-- A cheap checksum over the file's body so a changed or cut-off record is not mistaken for valid data.
---@param text string
---@param length number?
local function checksum(text, length)
	local hash = 5381
	local last = length ?? #text

	for at = 1, last do
		hash = bit.band(bit.bxor(bit.lshift(hash, 5) + hash, text:byte(at)), 0xFFFFFFFF)
	end

	return hash
end

---@param text string
---@return number?
local function number(text)
	local value = tonumber(text)
	if value == nil or value ~= value or value == math.huge or value == -math.huge then return nil end

	return value
end

--- Reads an unsigned decimal number out of a slice of a line without making a string for it.
---@param line string
---@param from number
---@param to number
---@return number?
local function fieldsNumber(line, from, to)
	if from > to then return nil end

	local value = 0

	for at = from, to do
		local digit = line:byte(at) - 48
		if digit < 0 or digit > 9 then return nil end
		value = value * 10 + digit
		if value > 9007199254740992 then return nil end
	end

	return value
end

---@param text string
---@param from number
---@param to number
---@return number?
local function nextTab(text, from, to)
	local at = text:find("\t", from, true)
	if at == nil or at > to then return nil end

	return at
end

---@param pool table<string, string>
---@param text string
local function intern(pool, text)
	local known = pool[text]
	if known ~= nil then return known end

	pool[text] = text
	return text
end

---@param path string
---@return string
local function parentDir(path)
	return path:match("^(.*)[/\\][^/\\]*$") or "."
end

local tempCounter = 0
local tempToken = tostring({}):match("0x(%x+)") or "tmp"

--- Writes the index and what it depends on to `path`, through a temporary file beside it so a reader
--- never sees half a cache. Any failure is silent: a missing cache means a scan, not a broken app.
---@param path string
---@param dirs string[]
---@param deps wonderland.font.ScanDeps
---@param faces wonderland.font.Face[]
---@return boolean isSaved
function cache.save(path, dirs, deps, faces)
	local lines = {}

	local header = { MAGIC, VERSION, PLATFORM, tostring(#dirs) }
	for _, dir in ipairs(dirs) do header[#header + 1] = escape(dir) end
	lines[#lines + 1] = table.concat(header, "\t")

	for _, dir in ipairs(deps.dirs) do
		lines[#lines + 1] = "D\t" .. escape(dir.path) .. "\t" .. tostring(dir.mtime)
	end
	for _, missing in ipairs(deps.missing) do
		lines[#lines + 1] = "M\t" .. escape(missing)
	end
	for _, file in ipairs(deps.files) do
		lines[#lines + 1] = "F\t" .. escape(file.path) .. "\t" .. tostring(file.size)
			.. "\t" .. tostring(file.mtime)
	end
	for _, face in ipairs(faces) do
		lines[#lines + 1] = "C\t" .. escape(face.path) .. "\t" .. escape(face.family ?? "")
			.. "\t" .. escape(face.subfamily ?? "") .. "\t" .. tostring(face.weight ?? 400)
			.. "\t" .. (face.italic and "1" or "0") .. "\t" .. tostring(face.index ?? 0)
	end

	local body = table.concat(lines, "\n") .. "\n"
	local trailer = "E\t" .. tostring(#faces) .. "\t" .. tostring(#deps.dirs) .. "\t"
		.. tostring(#deps.files) .. "\t" .. tostring(#deps.missing) .. "\t"
		.. tostring(checksum(body)) .. "\n"
	local content = body .. trailer

	fs.mkdirAll(parentDir(path))

	tempCounter += 1
	local temporary = path .. ".tmp-" .. tempToken .. "-" .. tostring(tempCounter)
	local file = io.open(temporary, "wb")

	if file == nil then return false end

	local wrote = file:write(content)
	file:close()

	if not wrote then
		os.remove(temporary)
		return false
	end

	if os.rename(temporary, path) then return true end

	-- Windows will not rename over an existing file, so the old cache goes first.
	if isWindows then
		os.remove(path)
		if os.rename(temporary, path) then return true end
	end

	os.remove(temporary)
	return false
end

-- fs.Stat's modifyTime is whole seconds on the platforms it implements, so the filesystem's own
-- finer timestamp is not seen; a change made in the same second as the scan can look unchanged.
---@param deps wonderland.font.ScanDeps
local function isCurrent(deps)
	for _, dir in ipairs(deps.dirs) do
		local stat = fs.stat(dir.path)

		if stat == nil or tonumber(stat.modifyTime) ~= dir.mtime or stat.type ~= "dir" then return false end
	end

	for _, missing in ipairs(deps.missing) do
		if fs.stat(missing) ~= nil then return false end
	end

	for _, file in ipairs(deps.files) do
		local stat = fs.stat(file.path)

		if stat == nil or tonumber(stat.size) ~= file.size or tonumber(stat.modifyTime) ~= file.mtime then
			return false
		end
	end

	return true
end

---@class wonderland.font.CacheRecord
---@field faces wonderland.font.Face[]
---@field deps wonderland.font.ScanDeps

---@param content string
---@param dirs string[]
---@return wonderland.font.CacheRecord?
local function parse(content, dirs)
	if #content < 2 or #content > MAX_SIZE or content:byte(#content) ~= 10 then return nil end

	local trailerAt = #content - 1
	while trailerAt > 0 and content:byte(trailerAt) ~= 10 do trailerAt -= 1 end
	if trailerAt == 0 then return nil end

	local trailer = split(content:sub(trailerAt + 1, -2))
	if trailer[1] ~= "E" or #trailer ~= 6 then return nil end

	local faceCount, dirCount = number(trailer[2]), number(trailer[3])
	local fileCount, missingCount = number(trailer[4]), number(trailer[5])
	local sum = number(trailer[6])

	if faceCount == nil or dirCount == nil or fileCount == nil or missingCount == nil or sum == nil then
		return nil
	end
	if sum ~= checksum(content, trailerAt) then return nil end

	local cursor = 1
	---@return number?
	---@return number?
	local function nextBounds()
		if cursor > trailerAt then return nil, nil end

		local at = content:find("\n", cursor, true)
		if at == nil or at > trailerAt then return nil, nil end

		local from, to = cursor, at - 1
		cursor = at + 1
		return from, to
	end

	local headerFrom, headerTo = nextBounds()
	if headerFrom == nil or headerTo == nil then return nil end

	local header = split(content:sub(headerFrom, headerTo))
	if header[1] ~= MAGIC or header[2] ~= VERSION or header[3] ~= PLATFORM then return nil end

	local rootText = header[4]
	local rootCount = rootText ~= nil and number(rootText) or nil
	if rootCount == nil or rootCount ~= #dirs or #header ~= 4 + rootCount then return nil end

	for index = 1, rootCount do
		local root = header[4 + index]
		if root == nil or unescape(root) ~= dirs[index] then return nil end
	end

	local pool = {}
	---@type wonderland.font.ScanDeps
	local deps = { dirs = {}, files = {}, missing = {} }
	---@type wonderland.font.Face[]
	local faces = {}

	while true do
		local from, to = nextBounds()
		if from == nil or to == nil then break end

		if to - from < 1 or content:byte(from + 1) ~= 9 then return nil end

		local tag = content:byte(from)

		if tag == 68 then
			local firstTab = assert(nextTab(content, from + 2, to))
			local mtime = fieldsNumber(content, firstTab + 1, to)
			if mtime == nil then return nil end
			deps.dirs[#deps.dirs + 1] = {
				path = intern(pool, unescape(content:sub(from + 2, firstTab - 1))),
				mtime = mtime,
			}
		elseif tag == 77 then
			if nextTab(content, from + 2, to) ~= nil then return nil end
			deps.missing[#deps.missing + 1] = intern(pool, unescape(content:sub(from + 2, to)))
		elseif tag == 70 then
			local firstTab = assert(nextTab(content, from + 2, to))
			local secondTab = assert(nextTab(content, firstTab + 1, to))
			local size = fieldsNumber(content, firstTab + 1, secondTab - 1)
			local mtime = fieldsNumber(content, secondTab + 1, to)
			if size == nil or mtime == nil then return nil end
			deps.files[#deps.files + 1] = {
				path = intern(pool, unescape(content:sub(from + 2, firstTab - 1))),
				size = size,
				mtime = mtime,
			}
		elseif tag == 67 then
			local tabPath = assert(nextTab(content, from + 2, to))
			local tabFamily = assert(nextTab(content, tabPath + 1, to))
			local tabSubfamily = assert(nextTab(content, tabFamily + 1, to))
			local tabWeight = assert(nextTab(content, tabSubfamily + 1, to))
			local tabItalic = assert(nextTab(content, tabWeight + 1, to))
			if tabItalic ~= tabWeight + 2 then return nil end
			local weight = fieldsNumber(content, tabSubfamily + 1, tabWeight - 1)
			local index = fieldsNumber(content, tabItalic + 1, to)
			if weight == nil or index == nil then return nil end
			local italic = content:byte(tabWeight + 1)
			if italic ~= 48 and italic ~= 49 then return nil end
			faces[#faces + 1] = {
				path = intern(pool, unescape(content:sub(from + 2, tabPath - 1))),
				family = intern(pool, unescape(content:sub(tabPath + 1, tabFamily - 1))),
				subfamily = intern(pool, unescape(content:sub(tabFamily + 1, tabSubfamily - 1))),
				weight = weight,
				italic = italic == 49,
				index = index,
			}
		else
			return nil
		end
	end

	if #faces ~= faceCount or #deps.dirs ~= dirCount or #deps.files ~= fileCount
		or #deps.missing ~= missingCount then
		return nil
	end

	if not isCurrent(deps) then return nil end

	return { faces = faces, deps = deps }
end

--- The faces saved at `path` for these directories, or nothing where the file is absent, unreadable,
--- for another platform or version, corrupt, truncated, or no longer matches what is on disk.
---@param path string
---@param dirs string[]
---@return wonderland.font.Face[]?
---@return wonderland.font.ScanDeps?
function cache.load(path, dirs)
	local stat = fs.stat(path)
	if stat == nil or stat.type ~= "file" or tonumber(stat.size) > MAX_SIZE then return nil end

	local file = io.open(path, "rb")
	if file == nil then return nil end

	local content = file:read("*a")
	file:close()

	if content == nil then return nil end

	local ok, record = pcall(parse, content, dirs)
	if not ok or record == nil then return nil end

	return record.faces, record.deps
end

return cache
