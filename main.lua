---@since 26.8.15

local M = {}

local emit = ya.emit

local options = ya.sync(function(state, update)
	if update then
		state.theme = update.theme
		state.custom_args = update.custom_args
		state.scroll_step = update.scroll_step
	end
	return { theme = state.theme, custom_args = state.custom_args, scroll_step = state.scroll_step }
end)

-- In-memory cache of rendered files (most recently used last).
local MEM_LIMIT = 4
local MEM = { entries = {}, order = {} }

-- Last widget we sent, so identical peek requests are skipped.
local LAST = { key = nil, skip = -1, w = 0, h = 0 }

local MCAT_VERSION = nil

local EMPTY_FILE = "\27[38;2;15;17;26m\27[48;2;143;147;162mEmpty file\27[0m"

-- Fallback mcat flags: no `-o`, since `-o md` would emit the raw markdown
-- source instead of the ANSI terminal render we want.
local DEFAULT_MCAT_ARGS = {
	"-c", -- force ANSI formatting on (piped stdout is not a tty)
	"-P", -- force paging off
	"-f", -- hide images (--md-image none)
	"--silent", -- no loading bars
	"--no-linenumbers",
}

-- Flags that make no sense inside a text preview pane: they change the output
-- format, drive a pager, emit an image protocol, or print help/version info.
local UNSUPPORTED_ARGS = {
	["-o"] = true,
	["--output"] = true,
	["-i"] = true,
	["-I"] = true,
	["-p"] = true,
	["-P"] = true,
	["--paging"] = true,
	["--pager"] = true,
	["--kitty"] = true,
	["--iterm"] = true,
	["--sixel"] = true,
	["--ascii"] = true,
	["--report"] = true,
	["--generate"] = true,
	["--fetch-chromium"] = true,
	["--fetch-ffmpeg"] = true,
	["--fetch-clean"] = true,
	["--stdin-piped"] = true,
	["--testing"] = true,
	["-h"] = true,
	["--help"] = true,
	["-V"] = true,
	["--version"] = true,
}

local UNSUPPORTED_ARG_PREFIXES = {
	"^%-%-output=",
	"^%-%-paging=",
	"^%-%-pager=",
	"^%-%-generate=",
}

-- Unsupported long flags that take their value as a separate token.
local UNSUPPORTED_VALUE_FLAGS = {
	["--output"] = true,
	["--paging"] = true,
	["--pager"] = true,
	["--generate"] = true,
}

local function is_unsupported_arg(token)
	if UNSUPPORTED_ARGS[token] then
		return true
	end
	for _, pattern in ipairs(UNSUPPORTED_ARG_PREFIXES) do
		if token:match(pattern) then
			return true
		end
	end
	return false
end

local function strip_unsupported_args(args)
	local kept = {}
	local i = 1
	while i <= #args do
		local token = args[i]
		if UNSUPPORTED_VALUE_FLAGS[token] then
			local value = args[i + 1]
			if value and not value:match("^%-") then
				i = i + 1 -- drop the flag's value along with it
			end
		end
		if not is_unsupported_arg(token) then
			kept[#kept + 1] = token
		end
		i = i + 1
	end
	return kept
end

local function normalize_custom_args(input)
	if input == nil then
		return nil, false
	elseif type(input) ~= "table" then
		return nil, true
	end

	local args = {}
	for _, value in ipairs(input) do
		if type(value) ~= "string" then
			return nil, true
		end
		if value ~= "" then
			args[#args + 1] = value
		end
	end

	args = strip_unsupported_args(args)
	return args[1] and args or nil, false
end

local function normalize_scroll_step(value)
	if type(value) == "string" then
		local trimmed = value:match("^%s*(.-)%s*$")
		if trimmed == "" or trimmed:lower() == "auto" then
			return nil, false -- "" / "auto": keep the default step
		end
		value = trimmed
	end
	if value == nil then
		return nil, false
	end

	local n = tonumber(value)
	if not n or n <= 0 or math.floor(n) ~= n then
		return nil, true
	end
	return n, false
end

local function preview_tab_size() return (rt.preview and rt.preview.tab_size) or 4 end

local function mcat_version()
	if MCAT_VERSION == nil then
		local out = Command("mcat"):arg("--version"):stdout(Command.PIPED):output()
		MCAT_VERSION = out and out.stdout:match("^%s*(.-)%s*$") or ""
	end
	return MCAT_VERSION
end

-- Fingerprint of every input that can change the mcat output; used in cache keys.
local function render_variant(job, opts, src)
	local custom_args = opts.custom_args
	return table.concat({
		tostring(job.area and job.area.w or 0),
		opts.theme or "",
		(custom_args and #custom_args > 0) and table.concat(custom_args, "\0") or "",
		tostring(preview_tab_size()),
		tostring(src and src.mtime or 0),
		tostring(src and src.len or 0),
		mcat_version(),
	}, "\0")
end

-- On-disk cache file for this render.
local function cache_url(job, opts, src)
	local base = ya.file_cache { file = job.file, skip = 0 }
	if not base then
		return nil
	end
	return Url(tostring(base) .. "." .. ya.hash(render_variant(job, opts, src)))
end

local function mem_touch(key)
	for i = 1, #MEM.order do
		if MEM.order[i] == key then
			table.remove(MEM.order, i)
			break
		end
	end
	MEM.order[#MEM.order + 1] = key
end

local function mem_get(key)
	local entry = MEM.entries[key]
	if entry then
		mem_touch(key)
	end
	return entry
end

local function mem_put(key, entry)
	entry.key = key
	MEM.entries[key] = entry
	mem_touch(key)
	while #MEM.order > MEM_LIMIT do
		local old = table.remove(MEM.order, 1)
		MEM.entries[old] = nil
	end
	return entry
end

local function build_mcat_args(width, theme, custom_args)
	local args = {}
	local base = (custom_args and #custom_args > 0) and custom_args or DEFAULT_MCAT_ARGS
	for _, token in ipairs(base) do
		args[#args + 1] = token
	end

	-- Only append what the user's own args haven't already set.
	local has_width, has_theme, has_ansi, has_paging = false, false, false, false
	for _, token in ipairs(args) do
		if token == "--sc" or token:match("^%-%-sc=") then
			has_width = true
		elseif token == "-t" or token == "--theme" or token:match("^%-t=") or token:match("^%-%-theme=") then
			has_theme = true
		elseif token == "-c" or token == "-C" then
			has_ansi = true
		elseif token == "-p" or token == "-P" or token == "--paging" or token:match("^%-%-paging=") then
			has_paging = true
		end
	end

	if not has_ansi then
		args[#args + 1] = "-c" -- force ANSI formatting on (piped stdout is not a tty)
	end
	if not has_paging then
		args[#args + 1] = "-P" -- force paging off
	end
	if not has_width then
		args[#args + 1] = "--sc"
		args[#args + 1] = tostring(width) .. "xauto"
	end
	if theme and not has_theme then
		args[#args + 1] = "-t"
		args[#args + 1] = theme
	end

	return args
end

local function read_all(path)
	local f = io.open(tostring(path), "rb")
	if not f then
		return ""
	end
	local s = f:read("*a") or ""
	f:close()
	return s
end

local function split_lines(blob)
	local lines = {}
	for line in (blob .. "\n"):gmatch("([^\n]*)\n") do
		lines[#lines + 1] = line
	end
	return lines
end

-- Strip OSC-8 hyperlinks and stray carriage returns the preview can't render.
local function strip_osc8(s) return (s:gsub("\27%]8;.-\7", ""):gsub("\27%]8;.-\27\\", ""):gsub("\r", "")) end

-- For each line, the SGR sequence that restores the styling active at the
-- start of that line, so a slice starting mid-document still renders colored.
local function style_prefixes(blob)
	local prefixes, active = { "" }, {}
	for line in (blob .. "\n"):gmatch("([^\n]*)\n") do
		for params in line:gmatch("\27%[([0-9:;]*)m") do
			local reset = params == ""
			if not reset then
				for tok in params:gmatch("%d+") do
					if tok == "0" then
						reset = true
						break
					end
				end
			end
			if reset then
				active = {}
			else
				active[#active + 1] = "\27[" .. params .. "m"
			end
		end
		prefixes[#prefixes + 1] = table.concat(active)
	end
	return prefixes
end

local function is_visually_blank(line)
	line = strip_osc8(line):gsub("\27%[[0-9:;]*m", "")
	return line:gsub("[ \t\r]", "") == ""
end

-- Drop visually blank lines from both ends, keeping lines and prefixes aligned.
local function trim_blank_edges(lines, prefixes)
	local first, last = 1, #lines
	while first <= last and is_visually_blank(lines[first]) do
		first = first + 1
	end
	while last >= first and is_visually_blank(lines[last]) do
		last = last - 1
	end

	local trimmed_lines, trimmed_prefixes = {}, {}
	for i = first, last do
		trimmed_lines[#trimmed_lines + 1] = lines[i]
		trimmed_prefixes[#trimmed_prefixes + 1] = prefixes[i]
	end
	return trimmed_lines, trimmed_prefixes
end

local function show(job, widget) ya.preview_widget(job, widget) end

-- Render `job.file` with mcat into its cache file. Returns (true[, error]).
local function render_to_cache(job)
	local opts = options()
	local src = fs.cha(job.file.url)
	local cache = cache_url(job, opts, src)
	if not cache then
		return true
	end

	-- Reuse an earlier render: any non-empty cache file, or an empty one for
	-- an empty source.
	local cha = fs.cha(cache)
	if cha and (cha.len > 0 or (src and src.len == 0)) then
		return true
	end

	if src and src.len == 0 then
		return fs.write(cache, "")
	end

	local width = job.area and job.area.w or 0
	local cmd_args = build_mcat_args(width, opts.theme, opts.custom_args)
	cmd_args[#cmd_args + 1] = tostring(job.file.url)

	local command = Command("mcat")
	for _, a in ipairs(cmd_args) do
		command:arg(a)
	end
	local out, err = command:stdout(Command.PIPED):stderr(Command.PIPED):output()
	if not out then
		return true, tostring(err or "mcat: failed to start")
	elseif out.status and not out.status.success then
		local msg = out.stderr
		if not msg or msg == "" then
			msg = "mcat: rendering error"
		end
		fs.write(cache, msg)
		return true, msg
	end

	local rendered = strip_osc8(out.stdout)
	rendered = rendered:gsub("\t", string.rep(" ", preview_tab_size()))
	return fs.write(cache, rendered)
end

function M:preload(job) return render_to_cache(job) end

-- Load the rendered cache file into memory: split it into lines, compute each
-- line's style prefix, and trim blank edges.
function M:load_into_mem(job)
	local meta = fs.cha(job.file.url)
	local opts = options()
	local key = tostring(job.file.url) .. "#" .. render_variant(job, opts, meta)

	local cached = mem_get(key)
	if cached then
		return cached
	end

	local cache = cache_url(job, opts, meta)
	if not cache then
		return mem_put(key, { lines = { "cache disabled" }, prefixes = { "" } })
	end

	local blob = read_all(cache)
	local lines, prefixes = split_lines(blob), style_prefixes(blob)
	lines, prefixes = trim_blank_edges(lines, prefixes)
	return mem_put(key, { lines = lines, prefixes = prefixes })
end

function M:peek(job)
	local area, file = job.area, job.file
	local skip = math.max(0, job.skip or 0)

	local complete, err = self:preload(job)
	if err then
		return show(job, ui.Text(tostring(err)):area(area))
	elseif not complete then
		return
	end

	local mem = self:load_into_mem(job)
	if #mem.lines == 0 then
		return show(job, ui.Text.parse(EMPTY_FILE):area(area))
	end

	-- Clamp the scroll position to the document and tell yazi when we moved.
	local total = #mem.lines
	local bound = math.max(0, total - area.h)
	local eff_skip = math.min(skip, bound)
	if skip > bound then
		emit("peek", { bound, only_if = file.url, upper_bound = true })
	end

	if LAST.key == mem.key and LAST.skip == eff_skip and LAST.w == area.w and LAST.h == area.h then
		return
	end

	local start_line = eff_skip + 1
	local end_line = math.min(total, start_line + area.h - 1)
	local text = (mem.prefixes[start_line] or "") .. table.concat(mem.lines, "\n", start_line, end_line) .. "\27[0m"
	show(job, ui.Text.parse(text):area(area))
	LAST.key, LAST.skip = mem.key, eff_skip
	LAST.w, LAST.h = area.w, area.h
end

function M:seek(job)
	local hovered = cx.active and cx.active.current and cx.active.current.hovered
	if not (hovered and hovered.url == job.file.url) then
		return
	end

	local units = job.units or 0
	if units == 0 then
		return
	end

	-- Scroll by the configured step, or 10% of the preview height per unit.
	local configured = options().scroll_step
	local height = (job.area and job.area.h) or 0
	local step = (configured and configured > 0) and units * configured or math.floor(units * height / 10)
	if step == 0 then
		step = ya.clamp(-1, units, 1)
	end

	local current_skip = tonumber(cx.active.preview.skip) or 0
	local next_skip = math.max(0, current_skip + step)
	if next_skip ~= current_skip then
		emit("peek", { next_skip, only_if = job.file.url })
	end
end

function M:setup(user)
	user = user or {}
	local theme = user.theme
	if theme == "" then
		theme = nil
	end

	local custom_args, invalid_custom_args = normalize_custom_args(user.custom_args)
	local scroll_step, invalid_scroll_step = normalize_scroll_step(user.scroll_step)
	if invalid_custom_args then
		ya.notify { title = "mcat previewer", content = "Invalid value for `custom_args`", timeout = 2, level = "warn" }
	end
	if invalid_scroll_step then
		ya.notify { title = "mcat previewer", content = "Invalid value for `scroll_step`", timeout = 2, level = "warn" }
	end

	options { theme = theme, custom_args = custom_args, scroll_step = scroll_step }
end

return M
