-- Pure-text Unicode railroad diagram renderer.
local M = {}

local compact = false

local function display_width(s)
	return vim.fn.strdisplaywidth(s)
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

local function pad_right(s, width)
	local w = display_width(s)
	if w >= width then
		return s
	end
	return s .. string.rep(" ", width - w)
end

local function new_block(lines, rail, regions)
	local width = 0
	for _, line in ipairs(lines) do
		local w = display_width(line)
		if w > width then
			width = w
		end
	end
	local padded = {}
	for i, line in ipairs(lines) do
		padded[i] = pad_right(line, width)
	end
	return { lines = padded, rail = rail, width = width, height = #padded, regions = regions or {} }
end

local function shift_regions(regions, row_offset, col_offset)
	local out = {}
	for _, rg in ipairs(regions or {}) do
		out[#out + 1] = {
			span = { from = rg.span.from, to = rg.span.to },
			row_start = rg.row_start + row_offset,
			row_end = rg.row_end + row_offset,
			col_start = rg.col_start + col_offset,
			col_end = rg.col_end + col_offset,
		}
	end
	return out
end

local function add_full_region(block, span)
	if not span or not span.from or not span.to then
		return block
	end
	block.regions[#block.regions + 1] = {
		span = { from = span.from, to = span.to },
		row_start = 1,
		row_end = block.height,
		col_start = 0,
		col_end = block.width,
	}
	return block
end

local function quant_raw(node)
	return ""
end

local function has_quant(node)
	return node.optional or node.zero_or_more or node.one_or_more or node.quantifier or node.lazy
end

local function blank_cells(width)
	local out = {}
	for i = 1, width do
		out[i] = " "
	end
	return out
end

local render_node

local function leaf_block(label)
	return new_block({ " " .. label .. " " }, 1)
end

local function render_sequence(children)
	local blocks = {}
	local list = children or {}
	local i = 1
	while i <= #list do
		local child = list[i]
		if child.type == "pattern_character" and not has_quant(child) then
			local text = child.text or ""
			local span
			if child.span then
				span = { from = child.span.from, to = child.span.to }
			end
			local j = i + 1
			while j <= #list and list[j].type == "pattern_character" and not has_quant(list[j]) do
				text = text .. (list[j].text or "")
				if span and list[j].span and list[j].span.to > span.to then
					span.to = list[j].span.to
				end
				j = j + 1
			end
			local b = leaf_block(text)
			if span then
				add_full_region(b, span)
			end
			blocks[#blocks + 1] = b
			i = j
		else
			local b = render_node(child)
			if b.width > 0 then
				blocks[#blocks + 1] = b
			end
			i = i + 1
		end
	end
	if #blocks == 0 then
		return new_block({ " " }, 1)
	end
	local acc = blocks[1]
	for k = 2, #blocks do
		local b = blocks[k]
		local rail = math.max(acc.rail, b.rail)
		local height = math.max(rail + acc.height - acc.rail, rail + b.height - b.rail)
		local lines = {}
		for r = 1, height do
			local a_idx = r - (rail - acc.rail)
			local b_idx = r - (rail - b.rail)
			local left = (a_idx >= 1 and a_idx <= acc.height) and acc.lines[a_idx] or string.rep(" ", acc.width)
			local right = (b_idx >= 1 and b_idx <= b.height) and b.lines[b_idx] or string.rep(" ", b.width)
			local conn = (r == rail) and "─" or " "
			lines[r] = pad_right(left, acc.width) .. conn .. pad_right(right, b.width)
		end
		local regions = {}
		for _, rg in ipairs(shift_regions(acc.regions, rail - acc.rail, 0)) do
			regions[#regions + 1] = rg
		end
		for _, rg in ipairs(shift_regions(b.regions, rail - b.rail, acc.width + 1)) do
			regions[#regions + 1] = rg
		end
		acc = new_block(lines, rail, regions)
	end
	return acc
end

local function render_alternation(children)
	local blocks = {}
	for _, child in ipairs(children or {}) do
		blocks[#blocks + 1] = render_node(child)
	end
	if #blocks == 0 then
		return new_block({ " " }, 1)
	end
	if #blocks == 1 then
		return blocks[1]
	end

	local maxw = 0
	for _, b in ipairs(blocks) do
		if b.width > maxw then
			maxw = b.width
		end
	end

	local starts = {}
	local rails = {}
	local y = 1
	for i, b in ipairs(blocks) do
		starts[i] = y
		rails[i] = y + b.rail - 1
		y = y + b.height
	end
	local total_rows = y - 1
	local main_row = rails[1]
	local last_rail = rails[#blocks]
	local full_width = maxw + 4

	local grid = {}
	for r = 1, total_rows do
		grid[r] = blank_cells(full_width)
	end

	for r = main_row, last_rail do
		grid[r][1] = "│"
		grid[r][full_width] = "│"
	end

	for i, b in ipairs(blocks) do
		for j, line in ipairs(b.lines) do
			local r = starts[i] + j - 1
			local cells = split_chars(line)
			for c = 1, maxw do
				grid[r][2 + c] = cells[c] or " "
			end
		end
		local rr = rails[i]
		local top = i == 1
		local bottom = i == #blocks
		grid[rr][1] = top and "┬" or (bottom and "└" or "├")
		grid[rr][2] = "─"
		grid[rr][3 + maxw] = "─"
		grid[rr][full_width] = top and "┬" or (bottom and "┘" or "┤")
	end

	local lines = {}
	for r = 1, total_rows do
		lines[r] = table.concat(grid[r])
	end
	local regions = {}
	for i, b in ipairs(blocks) do
		for _, rg in ipairs(shift_regions(b.regions, starts[i] - 1, 2)) do
			regions[#regions + 1] = rg
		end
	end
	return new_block(lines, main_row, regions)
end

local function box_wrap(child, label)
	local label_w = label and display_width(label) or 0
	local width = math.max(child.width + 4, label_w + 3)
	local inner_w = width - 2
	local top
	if label and label ~= "" then
		local fill = math.max(0, width - label_w - 3)
		top = "╭─" .. label .. string.rep("─", fill) .. "╮"
	else
		top = "╭" .. string.rep("─", inner_w) .. "╮"
	end
	local bottom = "╰" .. string.rep("─", inner_w) .. "╯"

	local lines = { top }
	for j, line in ipairs(child.lines) do
		if j == child.rail then
			local body = line .. string.rep("─", math.max(0, inner_w - 2 - display_width(line)))
			lines[j + 1] = "┼─" .. body .. "─┼"
		else
			lines[j + 1] = "│ " .. pad_right(line, inner_w - 2) .. " │"
		end
	end
	lines[#lines + 1] = bottom
	return new_block(lines, 1 + child.rail, shift_regions(child.regions, 1, 2))
end

local function wrap_quant(block, has_bypass, has_loop, label)
	local W = math.max(block.width, label and #label or 0)
	local H = block.height
	local offset = has_bypass and 1 or 0
	local total = offset + H + (has_loop and 1 or 0)
	local main_row = offset + block.rail

	local function branch_row(left_corner, right_corner, text)
		local inner = W + 2
		if text and #text <= inner - 2 then
			local left = math.floor((inner - #text) / 2)
			local right = inner - #text - left
			return left_corner .. string.rep("─", left) .. text .. string.rep("─", right) .. right_corner
		end
		return left_corner .. string.rep("─", inner) .. right_corner
	end

	local main_left, main_right
	if has_bypass and has_loop then
		main_left, main_right = "┼", "┼"
	elseif has_bypass then
		main_left, main_right = "┴", "┴"
	else
		main_left, main_right = "┬", "┬"
	end

	local lines = {}
	for r = 1, total do
		if has_bypass and r == 1 then
			lines[r] = branch_row("╭", "╮", nil)
		elseif has_loop and r == total then
			lines[r] = branch_row("╰", "╯", label)
		else
			local j = r - offset
			local body = pad_right(block.lines[j] or "", W)
			if r == main_row then
				lines[r] = main_left .. "─" .. body .. "─" .. main_right
			else
				local active = (has_bypass and r <= main_row) or (has_loop and r >= main_row)
				if active then
					lines[r] = "│ " .. body .. " │"
				else
					lines[r] = "  " .. body .. "  "
				end
			end
		end
	end
	return new_block(lines, main_row, shift_regions(block.regions, offset, 2))
end

local function quant_suffix(node)
	if node.optional then
		return node.lazy and "??" or "?"
	elseif node.zero_or_more then
		return node.lazy and "*?" or "*"
	elseif node.one_or_more then
		return node.lazy and "+?" or "+"
	elseif node.quantifier then
		return node.quantifier .. (node.lazy and "?" or "")
	end
	return ""
end

local function apply_quant(node, block)
	if node.optional then
		return wrap_quant(block, true, false, node.lazy and "?" or nil)
	elseif node.zero_or_more then
		return wrap_quant(block, true, true, node.lazy and "?" or nil)
	elseif node.one_or_more then
		return wrap_quant(block, false, true, node.lazy and "?" or nil)
	elseif node.quantifier then
		local inner = node.quantifier:gsub("^{", ""):gsub("}$", "")
		local min = inner:match("^(%d*)")
		local zero_allowed = min == "" or tonumber(min) == 0
		local label = node.quantifier .. (node.lazy and "?" or "")
		return wrap_quant(block, zero_allowed, true, label)
	end
	return block
end

local function group_label(node)
	local label
	if node.group_type == "named_capturing_group" then
		label = "#" .. tostring(node.capture_group or "?")
		if node.group_name then
			label = label .. " " .. node.group_name
		end
	elseif node.group_type == "non_capturing_group" then
		label = "?:"
	else
		label = "#" .. tostring(node.capture_group or "?")
	end
	return label .. quant_raw(node)
end

local function lookaround_label(node)
	local prefix
	if node.direction == "behind" then
		prefix = node.negative and "?<!" or "?<="
	else
		prefix = node.negative and "?!" or "?="
	end
	return prefix .. quant_raw(node)
end

function render_node(node)
	local t = node.type
	local q = compact and quant_suffix(node) or ""
	local block
	if t == "sequence" then
		block = render_sequence(node.children)
	elseif t == "alternation" then
		block = render_alternation(node.children)
	elseif t == "group" then
		local inner = render_sequence(node.children)
		block = box_wrap(inner, group_label(node) .. q)
	elseif t == "lookaround" then
		local inner = render_sequence(node.children)
		block = box_wrap(inner, lookaround_label(node) .. q)
	else
		local label = (node.text or "") .. quant_raw(node) .. q
		block = leaf_block(label)
	end
	if compact and (t == "group" or t == "lookaround" or (t ~= "sequence" and t ~= "alternation")) then
		return add_full_region(block, node.span)
	end
	block = apply_quant(node, block)
	if t ~= "sequence" then
		add_full_region(block, node.span)
	end
	return block
end

--- Render components into railroad diagram lines and source-span regions.
function M.render(components, opts)
	local prev_compact = compact
	compact = type(opts) == "table" and opts.style == "compact"
	local block = render_sequence(components)
	local lines = {}
	for i, line in ipairs(block.lines) do
		lines[i] = line:gsub(" +$", "")
	end
	compact = prev_compact
	return lines, block.regions
end

return M
