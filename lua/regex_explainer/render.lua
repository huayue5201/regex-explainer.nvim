-- Render a regex treesitter AST into readable English prose.
local M = {}

local INDENT = "  "

----------------------------------------------------------------------
-- Build component tree
----------------------------------------------------------------------

local SKIP_TYPES = {
	group_name = true,
}

local PUNCT_TYPES = {
	["("] = true,
	[")"] = true,
	["["] = true,
	["]"] = true,
	["{"] = true,
	["}"] = true,
	["|"] = true,
	["!"] = true,
	["="] = true,
	[">"] = true,
	["<"] = true,
	["^"] = true,
	["-"] = true,
	["?"] = true,
	["+"] = true,
	["*"] = true,
	["(?<"] = true,
	["(?:"] = true,
	["(?"] = true,
	["(?P<"] = true,
	["(?P="] = true,
	["(?#"] = true,
}

local function is_punctuation(node)
	local t = node:type()
	if SKIP_TYPES[t] or PUNCT_TYPES[t] then
		return true
	end
	-- Catch future group-prefix punctuation such as (?P<  (?P=  (?>  (?# ...
	return t:match("^%(%?") ~= nil
end

local function has_lazy(node)
	for child in node:iter_children() do
		if child:type() == "lazy" then
			return true
		end
	end
	return false
end

local function node_span(node)
	local sr, sc, er, ec = node:range()
	if sr == er then
		return { from = sc, to = ec }
	end
	return { from = sc, to = ec }
end

local function extend_span(prev, node)
	if not prev or not prev.span then
		return
	end
	local sp = node_span(node)
	if not sp then
		return
	end
	if sp.from < prev.span.from then
		prev.span.from = sp.from
	end
	if sp.to > prev.span.to then
		prev.span.to = sp.to
	end
end

local function apply_modifier(prev, node, bufnr)
	if not prev then
		return
	end
	extend_span(prev, node)
	local t = node:type()
	if t == "optional" then
		prev.optional = true
	elseif t == "zero_or_more" then
		prev.zero_or_more = true
	elseif t == "one_or_more" then
		prev.one_or_more = true
	elseif t == "count_quantifier" then
		prev.quantifier = vim.treesitter.get_node_text(node, bufnr):gsub("%?$", "")
	end
	if has_lazy(node) then
		prev.lazy = true
	end
end

local LEAF_TYPES = {
	start_assertion = true,
	end_assertion = true,
	boundary_assertion = true,
	character_class = true,
	character_class_escape = true,
	control_escape = true,
	control_letter_escape = true,
	identity_escape = true,
	decimal_escape = true,
	pattern_character = true,
	posix_character_class = true,
	inline_flags_group = true,
}

local MODIFIERS = {
	optional = true,
	zero_or_more = true,
	one_or_more = true,
	count_quantifier = true,
	lazy = true,
}

local build_list

local function build_node(node, bufnr, ctx, depth)
	local t = node:type()
	local text = vim.treesitter.get_node_text(node, bufnr)

	if t == "pattern" or t == "term" then
		return {
			type = "sequence",
			children = build_list(node, bufnr, ctx, depth),
			text = text,
			span = node_span(node),
		}
	end

	if t == "alternation" then
		return {
			type = "alternation",
			children = build_list(node, bufnr, ctx, depth),
			text = text,
			span = node_span(node),
		}
	end

	if t == "named_capturing_group" or t == "anonymous_capturing_group" or t == "non_capturing_group" then
		local capture_group
		if t ~= "non_capturing_group" then
			ctx.capture = ctx.capture + 1
			capture_group = ctx.capture
		end
		local group_name
		for child in node:iter_children() do
			if child:type() == "group_name" then
				group_name = vim.treesitter.get_node_text(child, bufnr)
				break
			end
		end
		return {
			type = "group",
			group_type = t,
			group_name = group_name,
			capture_group = capture_group,
			children = build_list(node, bufnr, ctx, depth + 1),
			text = text,
			span = node_span(node),
		}
	end

	if t == "lookaround_assertion" then
		local negative = text:find("?!", 1, true) or text:find("?<!", 1, true)
		local behind = text:find("?<=", 1, true) or text:find("?<!", 1, true)
		return {
			type = "lookaround",
			negative = not not negative,
			direction = behind and "behind" or "ahead",
			children = build_list(node, bufnr, ctx, depth + 1),
			text = text,
			span = node_span(node),
		}
	end

	if t == "character_class" or LEAF_TYPES[t] then
		return { type = t, text = text, span = node_span(node) }
	end

	if node:child_count() > 0 then
		return {
			type = "sequence",
			children = build_list(node, bufnr, ctx, depth),
			text = text,
			span = node_span(node),
		}
	end

	return { type = t, text = text, span = node_span(node) }
end

function build_list(parent, bufnr, ctx, depth)
	local out = {}
	local prev
	local iter = parent:iter_children()
	while true do
		local child = iter()
		if not child then
			break
		end
		local t = child:type()
		if t == "lazy" then
			if prev then
				prev.lazy = true
				extend_span(prev, child)
			end
		elseif MODIFIERS[t] then
			apply_modifier(prev, child, bufnr)
		elseif not is_punctuation(child) then
			local built = build_node(child, bufnr, ctx, depth)
			if built then
				out[#out + 1] = built
				prev = built
			end
		end
	end
	return out
end

--- Build the component tree (public API)
function M.build(pattern_node, bufnr)
	local ctx = { capture = 0 }
	-- count_quantifier text must be read from the original buffer
	local components = build_list(pattern_node, bufnr, ctx, 0)
	return components
end

----------------------------------------------------------------------
-- Describe leaf nodes
----------------------------------------------------------------------

local ESCAPE_NAMES = {
	d = "digit",
	D = "non-digit",
	w = "word character (letter, digit, underscore)",
	W = "non-word character",
	s = "whitespace character",
	S = "non-whitespace character",
	h = "horizontal whitespace",
	H = "non-horizontal whitespace",
	v = "vertical whitespace",
	V = "non-vertical whitespace",
	n = "newline",
	t = "tab",
	r = "carriage return",
	f = "form feed",
	a = "bell",
	e = "ESC escape",
}

local function escape_desc(seq)
	local c = seq:sub(2)
	if ESCAPE_NAMES[c] then
		return ESCAPE_NAMES[c]
	end
	if c:match("^[pP]") then
		return "Unicode property `" .. seq .. "`"
	end
	if c == "0" then
		return "null character"
	end
	if c == "c" then
		return "control character"
	end
	if c:match("^x%x%x$") or c:match("^u%x%x%x%x$") or c:match("^p{") or c:match("^P{") or c:match("^p%a$") then
		return "character escape `" .. seq .. "`"
	end
	return "`" .. c .. "`"
end

local function split_chars(s)
	local out = {}
	local i = 1
	local len = #s
	while i <= len do
		local b = s:byte(i)
		local n = 1
		if b >= 240 then
			n = 4
		elseif b >= 224 then
			n = 3
		elseif b >= 192 then
			n = 2
		end
		out[#out + 1] = s:sub(i, i + n - 1)
		i = i + n
	end
	return out
end

local POSIX_NAMES = {
	alpha = "letter",
	digit = "digit",
	alnum = "letter or digit",
	space = "whitespace",
	upper = "uppercase letter",
	lower = "lowercase letter",
	punct = "punctuation",
	xdigit = "hexadecimal digit",
	word = "word character",
	ascii = "ASCII character",
	blank = "space or tab",
	cntrl = "control character",
	graph = "visible character",
	print = "printable character",
}

local function describe_class(text)
	local body = text:sub(2, -2)
	local neg = false
	if body:sub(1, 1) == "^" then
		neg = true
		body = body:sub(2)
	end
	local chars = split_chars(body)
	local items = {}
	local i = 1
	local n = #chars
	while i <= n do
		local c = chars[i]
		if c == "[" and chars[i + 1] == ":" then
			local j = i + 2
			while j <= n and not (chars[j] == ":" and chars[j + 1] == "]") do
				j = j + 1
			end
			if j <= n then
				local name = table.concat(chars, "", i + 2, j - 1)
				items[#items + 1] = POSIX_NAMES[name] or ("POSIX class `" .. name .. "`")
				i = j + 2
			else
				items[#items + 1] = "`" .. c .. "`"
				i = i + 1
			end
		elseif c == "\\" and i < n then
			local nxt = chars[i + 1]
			if nxt == "b" then
				items[#items + 1] = "backspace"
			else
				items[#items + 1] = escape_desc("\\" .. nxt)
			end
			i = i + 2
		elseif chars[i + 1] == "-" and i + 2 <= n then
			local hi = chars[i + 2]
			items[#items + 1] = string.format("`%s`-`%s`", c, hi)
			i = i + 3
		else
			items[#items + 1] = string.format("`%s`", c)
			i = i + 1
		end
	end
	local prefix = neg and "**negated character class**: " or "**character class**: "
	if #items == 0 then
		return prefix .. "(empty)"
	end
	return prefix .. table.concat(items, ", ")
end

local function describe_leaf(node)
	local t = node.type
	local text = node.text or ""
	if t == "pattern_character" then
		return "`" .. text .. "`"
	elseif t == "character_class" then
		return describe_class(text)
	elseif t == "character_class_escape" then
		return escape_desc(text)
	elseif t == "identity_escape" then
		return escape_desc(text)
	elseif t == "control_escape" then
		local c = text:sub(2)
		if ESCAPE_NAMES[c] or c:match("^x%x%x$") or c:match("^u%x%x%x%x$") then
			return escape_desc(text)
		end
		return "**control character** `" .. text .. "`"
	elseif t == "control_letter_escape" then
		return "**control character** `" .. text .. "`"
	elseif t == "inline_flags_group" then
		local flags = text:match("^%(%?(.-)%)$") or text
		return "**inline flags** `(?" .. flags .. ")`"
	elseif t == "posix_character_class" then
		return "POSIX character class `" .. text .. "`"
	elseif t == "decimal_escape" then
		local num = tonumber(text:sub(2))
		if num and num > 0 then
			return "backreference to capture group " .. num
		end
		return "escape `" .. text .. "`"
	elseif t == "boundary_assertion" then
		if text == "\\b" then
			return "**word boundary**"
		elseif text == "\\B" then
			return "**non-word boundary**"
		end
		return "**boundary assertion** `" .. text .. "`"
	elseif t == "start_assertion" then
		return "**start of string/line** `^`"
	elseif t == "end_assertion" then
		return "**end of string/line** `$`"
	elseif t == "class_range" then
		local lo, hi = text:match("^(.)%-(.)$")
		if lo then
			return string.format("range `%s`-`%s`", lo, hi)
		end
		return "character range `" .. text .. "`"
	elseif t == "character_class_escape" then
		return escape_desc(text)
	elseif t == "escape" then
		return escape_desc(text)
	end
	return "`" .. text .. "`"
end

local function describe_count(q)
	local inner = q:gsub("^{", ""):gsub("}$", "")
	local m, n = inner:match("^(%d*),(%d*)$")
	if not m and not n then
		if inner:match("^%d+$") then
			return "exactly " .. inner .. " times"
		end
		return "repeat " .. q
	end
	if m == "" and n ~= "" then
		return "at most " .. n .. " times"
	elseif n == "" and m ~= "" then
		return "at least " .. m .. " times"
	elseif m == n then
		return "exactly " .. m .. " times"
	end
	return m .. " to " .. n .. " times"
end

local function quant_suffix(node)
	local parts = {}
	if node.optional then
		parts[#parts + 1] = "optional, 0 or 1 time"
	elseif node.zero_or_more then
		parts[#parts + 1] = "0 or more times"
	elseif node.one_or_more then
		parts[#parts + 1] = "1 or more times"
	elseif node.quantifier then
		parts[#parts + 1] = describe_count(node.quantifier)
	end
	if node.lazy then
		parts[#parts + 1] = "lazy"
	end
	if #parts == 0 then
		return ""
	end
	return " (_" .. table.concat(parts, ", ") .. "_)"
end

----------------------------------------------------------------------
-- Render
----------------------------------------------------------------------

local function indent(lines, prefix)
	local out = {}
	for i, line in ipairs(lines) do
		out[i] = prefix .. line
	end
	return out
end

local render_node
local render_list

local function record_region(ctx, span, line_start, line_end)
	if not span or not span.from or not span.to or line_end < line_start then
		return
	end
	ctx.regions[#ctx.regions + 1] = {
		span = { from = span.from, to = span.to },
		line_start = line_start,
		line_end = line_end,
	}
end

local function add_shifted_regions(ctx, regions, line_offset)
	for _, rg in ipairs(regions or {}) do
		ctx.regions[#ctx.regions + 1] = {
			span = { from = rg.span.from, to = rg.span.to },
			line_start = rg.line_start + line_offset,
			line_end = rg.line_end + line_offset,
		}
	end
end

local function render_list(nodes, ctx, prefix)
	prefix = prefix or ""
	local i = 1
	while i <= #nodes do
		local node = nodes[i]
		-- Merge consecutive literal characters
		if node.type == "pattern_character" then
			local text = node.text or ""
			local suffix = quant_suffix(node)
			local span
			if node.span then
				span = { from = node.span.from, to = node.span.to }
			end
			local j = i + 1
			-- Merge following unquantified pattern_character nodes into one literal
			while
				nodes[j]
				and nodes[j].type == "pattern_character"
				and not nodes[j].optional
				and not nodes[j].zero_or_more
				and not nodes[j].one_or_more
				and not nodes[j].quantifier
				and not nodes[j].lazy
			do
				text = text .. (nodes[j].text or "")
				if span and nodes[j].span and nodes[j].span.to > span.to then
					span.to = nodes[j].span.to
				end
				j = j + 1
			end
			local start_line = #ctx.out + 1
			ctx.out[#ctx.out + 1] = prefix .. "`" .. text .. "`" .. suffix
			record_region(ctx, span, start_line, #ctx.out)
			i = j
		else
			render_node(node, ctx, prefix)
			i = i + 1
		end
	end
end

local function render_group(node, ctx, prefix)
	prefix = prefix or ""
	local start_line = #ctx.out + 1
	local header
	if node.group_type == "named_capturing_group" then
		header = "named capture group"
		if node.capture_group then
			header = header .. " " .. node.capture_group
		end
		if node.group_name then
			header = header .. " `" .. node.group_name .. "`"
		end
	elseif node.group_type == "non_capturing_group" then
		header = "non-capturing group"
	else
		header = "capture group " .. tostring(node.capture_group or "?")
	end
	header = header .. quant_suffix(node) .. ":"
	ctx.out[#ctx.out + 1] = prefix .. header
	render_list(node.children or {}, ctx, prefix .. INDENT)
	record_region(ctx, node.span, start_line, #ctx.out)
end

local function capture_branch(node)
	local subctx = { out = {}, regions = {} }
	render_node(node, subctx, "")
	return subctx
end

local function render_alternation(node, ctx, prefix)
	prefix = prefix or ""
	local branches = {}
	local all_single = true
	for _, child in ipairs(node.children or {}) do
		local rendered = capture_branch(child)
		if #rendered.out ~= 1 then
			all_single = false
		end
		branches[#branches + 1] = rendered
	end
	local start_line = #ctx.out + 1
	if #branches == 0 then
		ctx.out[#ctx.out + 1] = prefix .. "Either" .. quant_suffix(node)
	elseif all_single then
		local parts = {}
		for idx, rendered in ipairs(branches) do
			local text = rendered.out[1]
			if idx == #branches and #branches > 1 then
				parts[#parts + 1] = "or " .. text
			else
				parts[#parts + 1] = text
			end
		end
		local sep = #branches == 2 and " " or ", "
		ctx.out[#ctx.out + 1] = prefix .. "Either " .. table.concat(parts, sep):gsub(", or ", ", or ")
		for _, rendered in ipairs(branches) do
			for _, rg in ipairs(rendered.regions) do
				ctx.regions[#ctx.regions + 1] = {
					span = { from = rg.span.from, to = rg.span.to },
					line_start = start_line,
					line_end = start_line,
				}
			end
		end
	else
		ctx.out[#ctx.out + 1] = prefix .. "Either" .. quant_suffix(node) .. ":"
		for _, rendered in ipairs(branches) do
			local branch_start = #ctx.out + 1
			for line_idx, line in ipairs(rendered.out) do
				if line_idx == 1 then
					ctx.out[#ctx.out + 1] = prefix .. INDENT .. "- " .. line
				else
					ctx.out[#ctx.out + 1] = prefix .. INDENT .. "  " .. line
				end
			end
			add_shifted_regions(ctx, rendered.regions, branch_start - 1)
		end
	end
	record_region(ctx, node.span, start_line, #ctx.out)
end

local function render_lookaround(node, ctx, prefix)
	prefix = prefix or ""
	local start_line = #ctx.out + 1
	local dir = node.direction == "behind" and "preceded by" or "followed by"
	local header = "**" .. (node.negative and "NOT " or "") .. dir .. "**" .. quant_suffix(node) .. ":"
	ctx.out[#ctx.out + 1] = prefix .. header
	render_list(node.children or {}, ctx, prefix .. INDENT)
	record_region(ctx, node.span, start_line, #ctx.out)
end

function render_node(node, ctx, prefix)
	prefix = prefix or ""
	local t = node.type
	if t == "sequence" then
		render_list(node.children or {}, ctx, prefix)
	elseif t == "group" then
		render_group(node, ctx, prefix)
	elseif t == "alternation" then
		render_alternation(node, ctx, prefix)
	elseif t == "lookaround" then
		render_lookaround(node, ctx, prefix)
	else
		local start_line = #ctx.out + 1
		ctx.out[#ctx.out + 1] = prefix .. describe_leaf(node) .. quant_suffix(node)
		record_region(ctx, node.span, start_line, #ctx.out)
	end
end

--- Describe a single leaf component without quantifier
function M.describe_leaf(node)
	return describe_leaf(node)
end

--- Render the component tree into text lines and source-span regions
function M.render(components)
	local ctx = { out = {}, regions = {} }
	render_list(components, ctx, "")
	if #ctx.out == 0 then
		ctx.out = { "(empty regex)" }
	end
	return ctx.out, ctx.regions
end

return M
