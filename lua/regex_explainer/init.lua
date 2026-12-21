-- Lightweight regex explainer: treesitter parser + pure Lua text renderer, no external deps.
local parser = require("regex_explainer.parser")
local render = require("regex_explainer.render")
local railroad = require("regex_explainer.railroad")

local M = {}

local defaults = {
	mode = "both", -- "narrative" | "railroad" | "both"
	railroad_style = "full", -- "full" (bypass/loop rails) | "compact" (single-line quantifier labels) | "auto" (full if it fits, else compact)
	auto = false,
	filetypes = {
		"javascript",
		"javascriptreact",
		"typescript",
		"typescriptreact",
		"ruby",
		"python",
		"go",
		"rust",
		"php",
		"java",
		"cs",
	},
	display = "popup",
	mapping = "gR",
	yank_mapping = "gy",
	yank_register = nil, -- nil = auto ("+" when clipboard available, else unnamed), or e.g. "a"
	debounce_ms = 200, -- auto popup debounce (avoid opening while moving cursor quickly)
	highlight_debounce_ms = 30, -- cursor-move highlight debounce inside an open popup
	highlight_source = true, -- highlight the matching node in the source buffer too
	source_highlight_priority = 120, -- extmark priority (keep below search/visual)
	anchor = "cursor", -- "cursor" (relative to cursor, like the original plugin) | "center" (centered on cursor)
	offset = { row = 1, col = 0 }, -- only used when anchor == "cursor"
	max_width = nil, -- nil = fit terminal; or a number to cap width
	max_height = nil, -- nil = fit terminal; or a number to cap height
	-- Popup appearance (all user-configurable)
	border = "none", -- "none" | "single" | "rounded" | "double" | "shadow", or a custom border table
	title = " Regex Explainer ",
	title_pos = "center", -- "left" | "center" | "right"
	wrap = true,
	winhighlight = "NormalFloat:NormalFloat",
	winblend = nil, -- 0..100, transparent background; nil = use default
	padding = { top = 1, right = 2, bottom = 1, left = 2 },
}

local config = vim.deepcopy(defaults)

local state = {
	win = nil,
	buf = nil,
	last_key = nil,
	seq = 0,
	attached = {},
	augroup = nil,
	hl_ns = vim.api.nvim_create_namespace("RegexExplainerHighlight"),
	src_hl_ns = vim.api.nvim_create_namespace("RegexExplainerSourceHighlight"),
	src_buf = nil,
	hl_seq = 0,
	regex = nil,
	entries = nil,
	lines = nil,
	pad_top = 0,
}

local function clear_highlight_marks()
	if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
		pcall(vim.api.nvim_buf_clear_namespace, state.buf, state.hl_ns, 0, -1)
	end
end

local function clear_source_marks(buf)
	buf = buf or state.src_buf
	if buf and vim.api.nvim_buf_is_valid(buf) then
		pcall(vim.api.nvim_buf_clear_namespace, buf, state.src_hl_ns, 0, -1)
	end
	if buf == state.src_buf then
		state.src_buf = nil
	end
end

local function hide()
	state.hl_seq = state.hl_seq + 1
	clear_highlight_marks()
	clear_source_marks()
	if state.win and vim.api.nvim_win_is_valid(state.win) then
		vim.api.nvim_win_close(state.win, true)
	end
	state.win = nil
	state.regex = nil
	state.entries = nil
	state.lines = nil
	state.pad_top = 0
end

local function combine_lines(narrative_lines, railroad_lines)
	local out = {}
	for _, line in ipairs(narrative_lines) do
		out[#out + 1] = line
	end
	out[#out + 1] = ""
	for _, line in ipairs(railroad_lines) do
		out[#out + 1] = line
	end
	return out
end

local function normalize_padding(pad)
	if type(pad) ~= "table" then
		return { top = 0, right = 0, bottom = 0, left = 0 }
	end
	return {
		top = pad.top or 0,
		right = pad.right or 0,
		bottom = pad.bottom or 0,
		left = pad.left or 0,
	}
end

local function max_display_width(lines)
	local width = 0
	for _, line in ipairs(lines) do
		local w = vim.fn.strdisplaywidth(line)
		if w > width then
			width = w
		end
	end
	return width
end

local function build_entries(narrative_lines, narrative_regions, railroad_regions, mode)
	local entries = {}
	local by_key = {}
	local function get_entry(span)
		local key = tostring(span.from) .. ":" .. tostring(span.to)
		local entry = by_key[key]
		if not entry then
			entry = { from = span.from, to = span.to }
			by_key[key] = entry
			entries[#entries + 1] = entry
		end
		return entry
	end
	if narrative_regions then
		for _, rg in ipairs(narrative_regions) do
			local entry = get_entry(rg.span)
			if entry.narrative then
				entry.narrative.row_start = math.min(entry.narrative.row_start, rg.line_start)
				entry.narrative.row_end = math.max(entry.narrative.row_end, rg.line_end)
			else
				entry.narrative = { row_start = rg.line_start, row_end = rg.line_end }
			end
		end
	end
	if railroad_regions then
		local offset = mode == "both" and (#(narrative_lines or {}) + 1) or 0
		for _, rg in ipairs(railroad_regions) do
			local entry = get_entry(rg.span)
			local row_start = rg.row_start + offset
			local row_end = rg.row_end + offset
			if entry.railroad then
				entry.railroad.row_start = math.min(entry.railroad.row_start, row_start)
				entry.railroad.row_end = math.max(entry.railroad.row_end, row_end)
				entry.railroad.col_start = math.min(entry.railroad.col_start, rg.col_start)
				entry.railroad.col_end = math.max(entry.railroad.col_end, rg.col_end)
			else
				entry.railroad = {
					row_start = row_start,
					row_end = row_end,
					col_start = rg.col_start,
					col_end = rg.col_end,
				}
			end
		end
	end
	return entries
end

local function build_lines(text, mode, style_override)
	local node, scratch, err = parser.parse_pattern(text)
	if not node then
		return nil, err
	end
	local meta = {}
	local ok, lines = pcall(function()
		local components = render.build(node, scratch)
		local style = style_override or config.railroad_style or "full"
		if mode == "narrative" then
			local nlines, nregions = render.render(components)
			meta.entries = build_entries(nlines, nregions, nil, mode)
			return nlines
		end
		local narrative_lines, narrative_regions
		if mode == "both" then
			narrative_lines, narrative_regions = render.render(components)
		end
		local target_style = style == "compact" and "compact" or "full"
		local rr_lines, rr_regions = railroad.render(components, { style = target_style })
		if style == "auto" then
			local pad = normalize_padding(config.padding)
			local avail_height = math.max(1, vim.o.lines - 4)
			local avail_width = math.max(1, vim.o.columns - 4)
			local max_height = config.max_height and math.min(config.max_height, avail_height) or avail_height
			local max_width = config.max_width and math.min(config.max_width, avail_width) or avail_width
			local content_height = math.max(1, max_height - pad.top - pad.bottom)
			local content_width = math.max(1, max_width - pad.left - pad.right)

			local full_height = mode == "both" and (#narrative_lines + 1 + #rr_lines) or #rr_lines
			local full_width = max_display_width(rr_lines)
			local too_tall = full_height > content_height
			local too_wide = full_width > content_width
			if too_tall or too_wide then
				local c_lines, c_regions = railroad.render(components, { style = "compact" })
				local compact_height = mode == "both" and (#narrative_lines + 1 + #c_lines) or #c_lines
				local compact_width = max_display_width(c_lines)
				if compact_height < full_height or compact_width < full_width then
					rr_lines = c_lines
					rr_regions = c_regions
					meta.auto_compact = true
				end
			end
		end
		local out
		if mode == "railroad" then
			out = rr_lines
		elseif mode == "both" then
			out = {}
			for _, line in ipairs(narrative_lines) do
				out[#out + 1] = line
			end
			out[#out + 1] = ""
			for _, line in ipairs(rr_lines) do
				out[#out + 1] = line
			end
		else
			out = narrative_lines or rr_lines
		end
		meta.entries = build_entries(narrative_lines, narrative_regions, rr_regions, mode)
		return out
	end)
	vim.api.nvim_buf_delete(scratch, { force = true })
	if not ok then
		return nil, lines
	end
	return lines, nil, meta
end

local function display_col_to_byte(s, target)
	if target <= 0 then
		return 0
	end
	local col = 0
	local i = 1
	local len = #s
	while i <= len and col < target do
		local b = s:byte(i)
		local n = 1
		if b >= 240 then
			n = 4
		elseif b >= 224 then
			n = 3
		elseif b >= 192 then
			n = 2
		end
		local ch = s:sub(i, i + n - 1)
		local w = vim.fn.strdisplaywidth(ch)
		if col + w > target then
			break
		end
		col = col + w
		i = i + n
	end
	return i - 1
end

local function select_entry(offset)
	local best
	local best_len
	for _, entry in ipairs(state.entries or {}) do
		if entry.from <= offset and offset < entry.to then
			local len = entry.to - entry.from
			if not best or len < best_len or (len == best_len and entry.narrative and entry.railroad and not (best.narrative and best.railroad)) then
				best = entry
				best_len = len
			end
		end
	end
	return best
end

local function apply_highlight(offset)
	if not state.buf or not vim.api.nvim_buf_is_valid(state.buf) then
		return
	end
	clear_highlight_marks()
	clear_source_marks()
	if not offset then
		return
	end
	local entry = select_entry(offset)
	if not entry then
		return
	end
	local hl = "RegexExplainerHighlight"
	if entry.narrative then
		for row = entry.narrative.row_start, entry.narrative.row_end do
			local line = state.lines and state.lines[row] or ""
			if #line > 0 then
				local line0 = state.pad_top + row - 1
				pcall(
					vim.api.nvim_buf_set_extmark,
					state.buf,
					state.hl_ns,
					line0,
					0,
					{ end_row = line0, end_col = #line, hl_group = hl, priority = 200 }
				)
			end
		end
	end
	if entry.railroad then
		for row = entry.railroad.row_start, entry.railroad.row_end do
			local line = state.lines and state.lines[row] or ""
			local start_col = display_col_to_byte(line, entry.railroad.col_start)
			local end_col = display_col_to_byte(line, entry.railroad.col_end)
			if end_col > start_col then
				local line0 = state.pad_top + row - 1
				pcall(
					vim.api.nvim_buf_set_extmark,
					state.buf,
					state.hl_ns,
					line0,
					start_col,
					{ end_row = line0, end_col = end_col, hl_group = hl, priority = 200 }
				)
			end
		end
	end
	if config.highlight_source then
		local info = state.regex
		if
			info
			and info.buf
			and vim.api.nvim_buf_is_valid(info.buf)
			and info.tick == vim.api.nvim_buf_get_changedtick(info.buf)
		then
			local ranges = parser.pattern_span_to_source_ranges(info, entry.from, entry.to)
			for _, rg in ipairs(ranges) do
				if rg.col_end > rg.col_start then
					pcall(
						vim.api.nvim_buf_set_extmark,
						info.buf,
						state.src_hl_ns,
						rg.row,
						rg.col_start,
						{
							end_row = rg.row,
							end_col = rg.col_end,
							hl_group = "RegexExplainerSourceHighlight",
							priority = config.source_highlight_priority,
						}
					)
					state.src_buf = info.buf
				end
			end
		end
	end
end

local function apply_highlight_current()
	local info = state.regex
	if not info or not info.buf then
		return
	end
	if not vim.api.nvim_buf_is_valid(info.buf) then
		return
	end
	if info.buf ~= vim.api.nvim_get_current_buf() then
		return
	end
	if info.tick ~= vim.api.nvim_buf_get_changedtick(info.buf) then
		return
	end
	local cur = vim.api.nvim_win_get_cursor(0)
	local off = parser.cursor_to_pattern_offset(info, cur[1] - 1, cur[2])
	apply_highlight(off)
end

local function ensure_buf()
	if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
		return state.buf
	end
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "hide"
	vim.bo[buf].swapfile = false
	vim.bo[buf].modifiable = true
	vim.bo[buf].readonly = false
	state.buf = buf
	return buf
end

local function set_content(buf, lines)
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.bo[buf].readonly = true
	vim.bo[buf].filetype = "markdown"
	pcall(vim.treesitter.start, buf, "markdown")
end

local function open_popup(lines, mode, meta)
	local pad = normalize_padding(config.padding)
	local padded = {}
	for _ = 1, pad.top do
		padded[#padded + 1] = ""
	end
	for _, line in ipairs(lines) do
		padded[#padded + 1] = line
	end
	for _ = 1, pad.bottom do
		padded[#padded + 1] = ""
	end

	local buf = ensure_buf()
	set_content(buf, padded)

	local max_line_width = 0
	for _, line in ipairs(lines) do
		local w = vim.fn.strdisplaywidth(line)
		if w > max_line_width then
			max_line_width = w
		end
	end
	local avail_width = math.max(1, vim.o.columns - 4)
	local avail_height = math.max(1, vim.o.lines - 4)
	local max_width = config.max_width and math.min(config.max_width, avail_width) or avail_width
	local max_height = config.max_height and math.min(config.max_height, avail_height) or avail_height
	local width = math.max(math.min(max_line_width + pad.left + pad.right, max_width), 20)
	local height = math.min(#padded, max_height)

	local cur = vim.api.nvim_win_get_cursor(0)
	local win_height = vim.api.nvim_win_get_height(0)
	local below = cur[1] + height + 1 <= win_height
	local use_editor_anchor = height > win_height - 1 or width >= vim.o.columns - 2

	hide()
	state.lines = lines
	state.pad_top = pad.top
	state.entries = meta and meta.entries or {}
	local border = config.border
	local has_border = border ~= nil and border ~= false and border ~= "none"
	local win_opts
	if use_editor_anchor then
		win_opts = {
			relative = "editor",
			row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
			col = math.max(0, math.floor((vim.o.columns - width) / 2)),
			width = width,
			height = height,
			style = "minimal",
			border = has_border and border or "none",
			focusable = false,
			zindex = 60,
		}
	elseif config.anchor == "center" then
		local sp = vim.fn.screenpos(0, cur[1], cur[2] + 1)
		local crow = math.max(1, sp.row) - 1
		local ccol = math.max(1, sp.col) - 1
		local top = math.max(0, math.min(crow - math.floor(height / 2), math.max(0, vim.o.lines - height - 2)))
		local left = math.max(0, math.min(ccol - math.floor(width / 2), math.max(0, vim.o.columns - width)))
		win_opts = {
			relative = "editor",
			row = top,
			col = left,
			width = width,
			height = height,
			style = "minimal",
			border = has_border and border or "none",
			focusable = false,
			zindex = 60,
		}
	else
		-- Same strategy as the original plugin: relative to cursor, row=1 (below cursor line), col=0.
		local off = type(config.offset) == "table" and config.offset or {}
		win_opts = {
			relative = "cursor",
			row = off.row or 1,
			col = off.col or 0,
			width = width,
			height = height,
			style = "minimal",
			border = has_border and border or "none",
			focusable = false,
			zindex = 60,
		}
	end
	if has_border and config.title and config.title ~= "" then
		local title = config.title
		if meta and meta.auto_compact then
			title = title:gsub("%s+$", "") .. " · compact "
		end
		win_opts.title = title
		win_opts.title_pos = config.title_pos
	end
	state.win = vim.api.nvim_open_win(buf, false, win_opts)
	local wrap = config.wrap
	if mode == "railroad" or mode == "both" then
		-- Avoid clipping wide diagrams: only wrap when the diagram is wider than the screen.
		wrap = max_line_width + pad.left + pad.right > max_width
	end
	vim.wo[state.win].wrap = wrap
	vim.wo[state.win].linebreak = wrap
	vim.wo[state.win].number = false
	vim.wo[state.win].relativenumber = false
	vim.wo[state.win].cursorline = false
	vim.wo[state.win].spell = false
	vim.wo[state.win].winhighlight = config.winhighlight
	if config.winblend ~= nil then
		vim.wo[state.win].winblend = config.winblend
	end
	if pad.left > 0 then
		vim.wo[state.win].foldcolumn = tostring(pad.left)
		local whl = config.winhighlight or ""
		if whl ~= "" then
			whl = whl .. ","
		end
		vim.wo[state.win].winhighlight = whl .. "FoldColumn:NormalFloat"
	end
end

local function open_split(lines, meta)
	hide()
	local buf = ensure_buf()
	set_content(buf, lines)
	vim.cmd("botright split")
	local win = vim.api.nvim_get_current_win()
	vim.api.nvim_win_set_buf(win, buf)
	vim.wo[win].wrap = true
	vim.wo[win].number = false
	state.win = win
	state.lines = lines
	state.pad_top = 0
	state.entries = meta and meta.entries or {}
end

local function render_now(force, mode_override)
	local mode = mode_override or config.mode
	local src_buf = vim.api.nvim_get_current_buf()
	local src_tick = vim.api.nvim_buf_get_changedtick(src_buf)
	local info = parser.get_regex_at_cursor()
	if not info or info.text == "" then
		state.last_key = nil
		hide()
		return
	end
	local text = info.text
	local range_key = table.concat({ info.start_row, info.start_col, info.end_row, info.end_col }, ":")
	local key = src_buf .. ":" .. src_tick .. ":" .. mode .. ":" .. range_key .. ":" .. text
	if not force and state.win and vim.api.nvim_win_is_valid(state.win) and state.last_key == key then
		return
	end
	state.last_key = key

	local lines, err, meta = build_lines(text, mode)
	if not lines then
		vim.notify("Regex explainer: " .. tostring(err), vim.log.levels.WARN)
		return
	end

	if config.display == "split" then
		open_split(lines, meta)
	else
		open_popup(lines, mode, meta)
	end
	info.buf = src_buf
	info.tick = src_tick
	state.regex = info
	apply_highlight_current()
end

local function schedule_render(force)
	state.seq = state.seq + 1
	local my_seq = state.seq
	vim.defer_fn(function()
		if my_seq ~= state.seq then
			return
		end
		render_now(force)
	end, config.debounce_ms)
end

local function schedule_highlight()
	state.hl_seq = state.hl_seq + 1
	local my_seq = state.hl_seq
	vim.defer_fn(function()
		if my_seq ~= state.hl_seq then
			return
		end
		if not (state.win and vim.api.nvim_win_is_valid(state.win)) then
			return
		end
		apply_highlight_current()
	end, config.highlight_debounce_ms)
end

local function attach(buf)
	if state.attached[buf] then
		return
	end
	state.attached[buf] = true
	if config.mapping and config.mapping ~= "" then
		vim.keymap.set("n", config.mapping, function()
			if state.win and vim.api.nvim_win_is_valid(state.win) then
				hide()
				state.last_key = nil
			else
				render_now(true)
			end
		end, { buffer = buf, silent = true, desc = "Toggle regex explainer" })
	end
	if config.yank_mapping and config.yank_mapping ~= "" then
		vim.keymap.set("n", config.yank_mapping, function()
			M.yank()
		end, { buffer = buf, silent = true, desc = "Yank regex explanation" })
	end
	local au = vim.api.nvim_create_autocmd("CursorMoved", {
		group = state.augroup,
		buffer = buf,
		callback = function()
			local cur_buf = vim.api.nvim_get_current_buf()
			local cur = vim.api.nvim_win_get_cursor(0)
			local row, col = cur[1] - 1, cur[2]
			local win_open = state.win and vim.api.nvim_win_is_valid(state.win)
			local info = state.regex
			if
				win_open
				and info
				and info.buf == cur_buf
				and vim.api.nvim_buf_is_valid(cur_buf)
				and info.tick == vim.api.nvim_buf_get_changedtick(cur_buf)
				and parser.in_regex_range(info, row, col)
			then
				schedule_highlight()
				return
			end
			if win_open and info and info.buf == cur_buf then
				clear_source_marks(info.buf)
			end
			if win_open then
				hide()
				state.last_key = nil
			elseif not config.auto then
				state.last_key = nil
			end
			if config.auto then
				schedule_render(false)
			end
		end,
	})
	vim.api.nvim_create_autocmd("BufWipeout", {
		group = state.augroup,
		buffer = buf,
		once = true,
		callback = function()
			state.attached[buf] = nil
			if state.src_buf == buf then
				clear_source_marks(buf)
			end
			pcall(vim.api.nvim_del_autocmd, au)
		end,
	})
	vim.api.nvim_create_autocmd("BufLeave", {
		group = state.augroup,
		buffer = buf,
		callback = function()
			if state.src_buf == buf then
				clear_source_marks(buf)
			end
		end,
	})
end

local function is_enabled_ft(ft)
	for _, v in ipairs(config.filetypes) do
		if v == ft then
			return true
		end
	end
	return false
end

function M.setup(opts)
	config = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
	vim.api.nvim_set_hl(0, "RegexExplainerHighlight", { link = "Visual", default = true })
	vim.api.nvim_set_hl(0, "RegexExplainerSourceHighlight", { link = "Visual", default = true })

	if state.augroup then
		pcall(vim.api.nvim_del_augroup_by_id, state.augroup)
	end
	state.attached = {}
	state.augroup = vim.api.nvim_create_augroup("RegexExplainer", { clear = true })

	vim.api.nvim_create_autocmd("FileType", {
		group = state.augroup,
		callback = function(args)
			if is_enabled_ft(vim.bo[args.buf].filetype) then
				attach(args.buf)
			end
		end,
	})

	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_is_loaded(buf) and is_enabled_ft(vim.bo[buf].filetype) then
			attach(buf)
		end
	end

	vim.api.nvim_create_user_command("RegexExplainerShow", function()
		render_now(true)
	end, { desc = "Show regex explainer" })
	vim.api.nvim_create_user_command("RegexExplainerHide", function()
		hide()
		state.last_key = nil
	end, { desc = "Hide regex explainer" })
	vim.api.nvim_create_user_command("RegexExplainerToggle", function()
		if state.win and vim.api.nvim_win_is_valid(state.win) then
			hide()
			state.last_key = nil
		else
			render_now(true)
		end
	end, { desc = "Toggle regex explainer" })
	vim.api.nvim_create_user_command("RegexExplainerRailroad", function()
		config.mode = "railroad"
		render_now(true)
	end, { desc = "Show regex as a text railroad diagram" })
	vim.api.nvim_create_user_command("RegexExplainerNarrative", function()
		config.mode = "narrative"
		render_now(true)
	end, { desc = "Show regex as narrative text" })
	vim.api.nvim_create_user_command("RegexExplainerBoth", function()
		config.mode = "both"
		render_now(true)
	end, { desc = "Show regex as narrative + railroad diagram" })
	vim.api.nvim_create_user_command("RegexExplainerYank", function(cmd)
		M.yank(cmd.args ~= "" and cmd.args or nil)
	end, { nargs = "?", desc = "Yank regex explanation to a register" })
end

function M.show()
	render_now(true)
end

function M.hide()
	hide()
	state.last_key = nil
end

function M.yank(register)
	local text = parser.get_pattern_at_cursor()
	if not text or text == "" then
		vim.notify("Regex explainer: no regex under cursor", vim.log.levels.WARN)
		return
	end
	local lines, err = build_lines(text, config.mode)
	if not lines then
		vim.notify("Regex explainer: " .. tostring(err), vim.log.levels.WARN)
		return
	end
	local reg = register or config.yank_register
	if not reg or reg == "" then
		reg = vim.fn.has("clipboard") == 1 and "+" or '"'
	end
	local payload = table.concat(lines, "\n")
	local ok = pcall(vim.fn.setreg, reg, payload, "c")
	if not ok then
		reg = '"'
		vim.fn.setreg(reg, payload, "c")
	end
	vim.notify("Regex explainer yanked to " .. reg, vim.log.levels.INFO)
end

function M.set_mode(mode)
	config.mode = mode
	render_now(true)
end

function M.toggle()
	if state.win and vim.api.nvim_win_is_valid(state.win) then
		M.hide()
	else
		M.show()
	end
end

return M
