-- Find the regex literal/string at the cursor and parse it with the built-in regex treesitter parser.
local M = {}

local function get_node_text(node, bufnr)
	return vim.treesitter.get_node_text(node, bufnr)
end

--- Convert a string literal (Python/JS/etc.) back into regex text
function M.process_string_literal(text)
	-- C# verbatim string @"..."
	if text:sub(1, 2) == '@"' and text:sub(-1) == '"' then
		return (text:sub(3, -2):gsub('""', '"'))
	end
	-- Strip surrounding quotes
	local first = text:sub(1, 1)
	if (first == '"' or first == "'") and text:sub(-1) == first then
		text = text:sub(2, -2)
	end
	-- Unescape string escapes: \X -> X
	return (text:gsub("\\(.)", "%1"))
end

--- Strip /pattern/flags delimiters
function M.strip_regex_delimiters(text)
	return text:match("^/(.*)/[A-Za-z]*$") or text
end

--- Regex node at cursor, plus whether string/delimited processing is needed
function M.get_regex_node_at_cursor()
	local ok, parser = pcall(vim.treesitter.get_parser, 0)
	if not ok or not parser then
		return nil, "no parser for buffer"
	end
	parser:parse()
	local query = vim.treesitter.query.get(parser:lang(), "regexplainer")

	if query then
		local cursor_node = vim.treesitter.get_node()
		if cursor_node then
			local row, col = cursor_node:range()
			for id, node in query:iter_captures(cursor_node:tree():root(), 0, row, row + 1) do
				local name = query.captures[id]
				if vim.treesitter.is_in_node_range(node, row, col) then
					if name == "regexplainer.pattern" then
						return node, nil, nil
					elseif name == "regexplainer.string_pattern" then
						return node, nil, "string"
					elseif name == "regexplainer.delimited_pattern" then
						return node, nil, "delimited"
					end
				end
			end
		end
	end

	-- Fallback: regex tree from language injection
	local cursor = vim.api.nvim_win_get_cursor(0)
	local cursor_row, cursor_col = cursor[1] - 1, cursor[2]
	local ok_lang, lang_tree = pcall(parser.language_for_range, parser, {
		cursor_row,
		cursor_col,
		cursor_row,
		cursor_col,
	})
	if ok_lang and lang_tree and lang_tree:lang() == "regex" then
		local regex_query = vim.treesitter.query.get("regex", "regexplainer")
		if regex_query then
			for _, injected_tree in ipairs(lang_tree:trees()) do
				for id, node in regex_query:iter_captures(injected_tree:root(), 0) do
					if
						regex_query.captures[id] == "regexplainer.pattern"
						and vim.treesitter.is_in_node_range(node, cursor_row, cursor_col)
					then
						return node, nil, nil
					end
				end
			end
		end
	end

	return nil, "no node"
end

--- Parse regex text with the regex parser; return the pattern root node and scratch buffer
function M.parse_pattern(text)
	local bufnr = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { text })
	local ok, parser = pcall(vim.treesitter.get_parser, bufnr, "regex")
	if not ok or not parser then
		vim.api.nvim_buf_delete(bufnr, { force = true })
		return nil, nil, "no regex parser"
	end
	local tree = parser:parse()[1]
	local node = tree and tree:root()
	while node and node:type() ~= "pattern" do
		node = node:child(0)
	end
	if not node then
		vim.api.nvim_buf_delete(bufnr, { force = true })
		return nil, nil, "could not parse pattern"
	end
	return node, bufnr, nil
end

--- Parse the regex at the cursor and return info about it.
-- info = { text, raw, processing, start_row, start_col, end_row, end_col }
function M.get_regex_at_cursor()
	local node, err, processing = M.get_regex_node_at_cursor()
	if not node then
		return nil, err
	end
	local raw = get_node_text(node, 0)
	local text = raw
	if processing == "string" then
		text = M.process_string_literal(raw)
	elseif processing == "delimited" then
		text = M.strip_regex_delimiters(raw)
	end
	local sr, sc, er, ec = node:range()
	return {
		raw = raw,
		text = text,
		processing = processing,
		start_row = sr,
		start_col = sc,
		end_row = er,
		end_col = ec,
	}
end

--- Parse the regex at the cursor and return its pattern text
function M.get_pattern_at_cursor()
	local info, err = M.get_regex_at_cursor()
	if not info then
		return nil, err
	end
	return info.text
end

--- Whether a 0-based (row, col) cursor position is inside the regex source node.
function M.in_regex_range(info, row, col)
	if not info then
		return false
	end
	local after_start = row > info.start_row or (row == info.start_row and col >= info.start_col)
	local before_end = row < info.end_row or (row == info.end_row and col < info.end_col)
	return after_start and before_end
end

local function raw_offset_for(info, row, col)
	if not M.in_regex_range(info, row, col) then
		return nil
	end
	if info.start_row == info.end_row then
		return math.max(0, math.min(col - info.start_col, #info.raw))
	end
	local raw_lines = vim.split(info.raw, "\n", { plain = true })
	local off = 0
	for r = 0, row - info.start_row - 1 do
		off = off + #(raw_lines[r + 1] or "") + 1
	end
	local base_col = row == info.start_row and info.start_col or 0
	off = off + math.max(0, col - base_col)
	return math.min(off, #info.raw)
end

local function string_offset(info, raw, clean, off)
	local verbatim = raw:sub(1, 2) == '@"'
	local body_start = verbatim and 2 or 1
	local close_pos = #raw - 1
	if off <= body_start then
		return 0
	end
	if off >= close_pos then
		return nil
	end
	local pos = body_start
	local ci = 0
	while pos < off and pos < close_pos do
		local b = raw:byte(pos + 1)
		if not verbatim and b == 92 then
			if pos + 1 >= off then
				break
			end
			pos = pos + 2
			ci = ci + 1
		elseif verbatim and b == 34 and raw:byte(pos + 2) == 34 then
			if pos + 1 >= off then
				break
			end
			pos = pos + 2
			ci = ci + 1
		else
			pos = pos + 1
			ci = ci + 1
		end
	end
	return math.min(ci, #clean)
end

--- Build maps from each clean pattern byte to its raw source byte span.
-- Returns arrays start_map/end_map (1-based indexed by clean byte + 1), or nil.
local function build_clean_to_raw_map(info)
	local raw = info.raw
	local clean = info.text
	if #clean == 0 then
		return {}, {}
	end
	local start_map, end_map = {}, {}
	local function add(rs, re)
		start_map[#start_map + 1] = rs
		end_map[#end_map + 1] = re
	end

	if info.processing == "delimited" then
		local body, flags = raw:match("^/(.*)/([A-Za-z]*)$")
		local base = (body and #body == #clean) and 1 or 0
		if base == 0 and #raw ~= #clean then
			return nil
		end
		for ci = 0, #clean - 1 do
			add(base + ci, base + ci + 1)
		end
		return start_map, end_map
	end

	if info.processing == "string" then
		local n = #raw
		local body_start = 0
		local body_end = n
		local verbatim = false
		if n >= 2 and raw:sub(1, 2) == '@"' and raw:sub(-1) == '"' then
			verbatim = true
			body_start = 2
			body_end = n - 1
		else
			local first = raw:sub(1, 1)
			if n >= 2 and (first == '"' or first == "'") and raw:sub(-1) == first then
				body_start = 1
				body_end = n - 1
			end
		end
		local pos = body_start
		while pos < body_end do
			local b = raw:byte(pos + 1)
			if not verbatim and b == 92 and pos + 1 < body_end then
				add(pos, pos + 2)
				pos = pos + 2
			elseif verbatim and b == 34 and pos + 1 < body_end and raw:byte(pos + 2) == 34 then
				add(pos, pos + 2)
				pos = pos + 2
			else
				add(pos, pos + 1)
				pos = pos + 1
			end
		end
		if #start_map ~= #clean then
			return nil
		end
		return start_map, end_map
	end

	if #raw ~= #clean then
		return nil
	end
	for ci = 0, #clean - 1 do
		add(ci, ci + 1)
	end
	return start_map, end_map
end

local function raw_range_to_source_ranges(info, rs, re)
	local ranges = {}
	if not rs or not re or re <= rs then
		return ranges
	end
	local raw_lines = vim.split(info.raw or "", "\n", { plain = true })
	local offset = 0
	for li, line in ipairs(raw_lines) do
		local line_start = offset
		local line_end = line_start + #line
		local cs = math.max(rs, line_start)
		local ce = math.min(re, line_end)
		if ce > cs then
			local row = info.start_row + li - 1
			local base_col = (li == 1) and info.start_col or 0
			ranges[#ranges + 1] = {
				row = row,
				col_start = base_col + (cs - line_start),
				col_end = base_col + (ce - line_start),
			}
		end
		offset = line_end + 1
	end
	return ranges
end

--- Map a clean pattern byte span [from, to) back to 0-based source buffer ranges.
-- Returns a list of { row, col_start, col_end } (end_col exclusive).
function M.pattern_span_to_source_ranges(info, from, to)
	if not info or not from or not to or to <= from then
		return {}
	end
	local start_map, end_map = build_clean_to_raw_map(info)
	if not start_map then
		return {}
	end
	local clean_len = #(info.text or "")
	if from < 0 then from = 0 end
	if to > clean_len then to = clean_len end
	if to <= from then
		return {}
	end
	local rs = start_map[from + 1]
	local re = end_map[to]
	if not rs or not re then
		return {}
	end
	return raw_range_to_source_ranges(info, rs, re)
end

--- Map a 0-based source (row, col) cursor position to a byte offset in info.text.
-- Returns nil when the position has no corresponding pattern character.
function M.cursor_to_pattern_offset(info, row, col)
	local off = raw_offset_for(info, row, col)
	if not off then
		return nil
	end
	local raw = info.raw
	local clean = info.text
	if info.processing == "delimited" then
		local clean_off = off - 1
		if clean_off < 0 then
			return 0
		end
		if clean_off >= #clean then
			return nil
		end
		return clean_off
	elseif info.processing == "string" then
		return string_offset(info, raw, clean, off)
	end
	return math.min(off, #clean)
end

return M
