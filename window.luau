-- Tern 简体中文设置中心与菜单插件 (window 入口)

local function load_module(name)
	local ok, mod = pcall(require, "./" .. name)
	if ok and type(mod) == "table" then
		return mod
	end
	local src = tern.fs.read(name .. ".luau")
	local fn, err = loadstring(src, name .. ".luau")
	if not fn then
		error("加载模块 " .. name .. " 失败: " .. tostring(err))
	end
	return fn()
end

local i18n_settings = load_module("i18n_settings")
local i18n_actions = load_module("i18n_actions")
local plugin_updater = load_module("plugin_updater")

local PAGE_SIZE = 20
local KV_OVERRIDE_KEY = "override_preferences"
local CELL_ADJUST_KEYS = {
	adjust_cell_height = true,
	adjust_cell_width = true,
}

local desc_cache = {}
local desc_warm_started = false
local themes_cache = nil
local bypass_override = false

local state = {
	pane = nil,
	tab = "settings", -- "settings" | "keybinds" | "plugins"
	category = "general",
	search = "",
	modified_only = false,
	keybind_search = "",
	open_dropdown = nil,
	page = 1,
}

local function is_null(v)
	return v == nil or v == tern.json.null
end

local function is_override_enabled()
	local v = tern.kv.get(KV_OVERRIDE_KEY)
	if v == nil then
		return false
	end
	return v == true
end

local function has_shift_mod(ev)
	if not ev or type(ev.mods) ~= "table" then
		return false
	end
	for _, m in ipairs(ev.mods) do
		if string.lower(tostring(m)) == "shift" then
			return true
		end
	end
	return false
end

local function is_inline_enum(key, desc)
	if not desc or desc.type ~= "enum" then
		return false
	end
	if key == "theme_dark" or key == "theme_light" then
		return false
	end
	return type(desc.enum) == "table" and #desc.enum >= 2 and #desc.enum <= 4
end

local function is_dropdown_setting(key, desc)
	if key == "theme_dark" or key == "theme_light" then
		return true
	end
	return desc ~= nil and desc.type == "enum" and type(desc.enum) == "table" and #desc.enum > 0 and not is_inline_enum(key, desc)
end

local function parse_percent_str(v)
	if type(v) ~= "string" then
		return nil
	end
	local num_s = string.match(v, "^%s*([%+%-]?%d+)%%%s*$")
	if not num_s then
		return nil
	end
	return tonumber(num_s)
end

local function is_steppable_setting(key, val, desc)
	if desc and (desc.type == "integer" or desc.type == "number") then
		return true
	end
	if CELL_ADJUST_KEYS[key] then
		return true
	end
	if desc and desc.type == "any" then
		if type(val) == "number" or type(desc.default) == "number" or parse_percent_str(val) ~= nil then
			return true
		end
	end
	return false
end

local function get_themes_cached(cx)
	if themes_cache then
		return themes_cache
	end
	local ok, list = pcall(function()
		return cx.settings:themes()
	end)
	if ok and type(list) == "table" then
		themes_cache = list
		return list
	end
	return {}
end

local function compute_step(desc, shift_held, key)
	if key and CELL_ADJUST_KEYS[key] then
		return shift_held and 5 or 1
	end
	local min_v = desc and desc.range and tonumber(desc.range.min) or nil
	local max_v = desc and desc.range and tonumber(desc.range.max) or nil
	local span = (min_v and max_v) and (max_v - min_v) or nil

	if not desc or desc.type == "integer" or desc.type == "any" then
		if shift_held then
			if span and span >= 1000 then
				return 100
			elseif (not span) or span >= 50 then
				return 10
			elseif span >= 10 then
				return 5
			end
		end
		return 1
	end

	-- number (float)
	if span and span <= 2.0 then
		return shift_held and 0.1 or 0.05
	elseif span and span <= 10.0 then
		return shift_held and 0.5 or 0.1
	else
		return shift_held and 5 or 1
	end
end

local function format_number_display(val)
	if is_null(val) then
		return "默认"
	end
	local n = tonumber(val)
	if not n then
		return tostring(val)
	end
	if math.floor(n) == n then
		return string.format("%d", n)
	end
	local s = string.format("%.3f", n)
	s = string.gsub(s, "0+$", "")
	s = string.gsub(s, "%.$", "")
	return s
end

local function get_desc(cx, key)
	local cached = desc_cache[key]
	if cached then
		return cached
	end
	local ok, desc = pcall(function()
		return cx.settings:describe(key)
	end)
	if ok and type(desc) == "table" then
		desc_cache[key] = desc
		return desc
	end
	return { type = "any", nullable = true, default = nil, doc = "" }
end

local function ensure_desc_warm(cx)
	if desc_warm_started then
		return
	end
	desc_warm_started = true
	local raw_list = cx.settings:list()
	local keys = {}
	for k in pairs(raw_list) do
		if not desc_cache[k] then
			table.insert(keys, k)
		end
	end
	local idx = 1
	local function warm_batch(ncx)
		local c = ncx or cx
		local stop = math.min(#keys, idx + 49)
		while idx <= stop do
			get_desc(c, keys[idx])
			idx += 1
		end
		if idx <= #keys then
			tern.timer(10, warm_batch)
		end
	end
	if #keys > 0 then
		tern.timer(10, warm_batch)
	end
end

local function values_equal(a, b)
	if is_null(a) and is_null(b) then
		return true
	end
	if is_null(a) or is_null(b) then
		return false
	end
	if type(a) ~= type(b) then
		return false
	end
	if type(a) == "table" then
		for k, v in pairs(a) do
			if not values_equal(v, b[k]) then
				return false
			end
		end
		for k, v in pairs(b) do
			if not values_equal(v, a[k]) then
				return false
			end
		end
		return true
	end
	return a == b
end

local function format_value_compact(key, val, desc)
	if is_null(val) then
		return "默认"
	end
	if desc and desc.type == "boolean" then
		return val and "已开启" or "已关闭"
	end
	if desc and (desc.type == "enum" or key == "theme_dark" or key == "theme_light") then
		local s = tostring(val)
		local item = i18n_settings.items[key]
		if item and item.enums and item.enums[s] then
			return item.enums[s]
		end
		if i18n_settings.common_enums[s] then
			return i18n_settings.common_enums[s]
		end
		return s
	end
	if type(val) == "table" then
		local ok, encoded = pcall(tern.json.encode, val)
		if ok then
			if #encoded > 28 then
				return string.sub(encoded, 1, 25) .. "…"
			end
			return encoded
		end
		return "[对象]"
	end
	if type(val) == "string" then
		if val == "" then
			return "（空）"
		end
		if #val > 28 then
			return string.sub(val, 1, 25) .. "…"
		end
		return val
	end
	return tostring(val)
end

local function format_editable_value(val)
	if is_null(val) then
		return ""
	end
	if type(val) == "table" then
		local ok, encoded = pcall(tern.json.encode, val)
		return ok and encoded or ""
	end
	return tostring(val)
end

local function collect_settings(cx)
	local raw_list = cx.settings:list()
	local all_keys = {}
	for k in pairs(raw_list) do
		table.insert(all_keys, k)
	end
	table.sort(all_keys)

	local cat_counts = {}
	for _, c in ipairs(i18n_settings.categories) do
		cat_counts[c.id] = 0
	end

	local total_count = #all_keys
	local modified_count = 0
	local tokens = i18n_settings.tokenize_query(state.search or "")
	local has_query = #tokens > 0
	local items = {}

	for _, key in ipairs(all_keys) do
		local val = raw_list[key]
		local meta = i18n_settings.get_meta(key)
		local cat = meta.cat or "other"
		if cat_counts[cat] == nil then
			cat = "other"
		end

		local desc = desc_cache[key]
		if not desc and (state.modified_only or has_query) then
			desc = get_desc(cx, key)
		end

		local is_mod = false
		if desc then
			is_mod = not values_equal(val, desc.default)
			if is_mod then
				modified_count += 1
			end
		end

		if (not state.modified_only) or is_mod then
			local score = 1
			if has_query then
				score = i18n_settings.match_setting(key, meta, desc, tokens)
			end

			if score > 0 then
				cat_counts[cat] = (cat_counts[cat] or 0) + 1
				if has_query or cat == state.category then
					table.insert(items, {
						key = key,
						val = val,
						desc = desc,
						meta = meta,
						cat = cat,
						modified = is_mod,
						score = score,
					})
				end
			end
		end
	end

	if has_query and #items > 1 then
		table.sort(items, function(a, b)
			if a.score ~= b.score then
				return a.score > b.score
			end
			return a.key < b.key
		end)
	end

	return {
		items = items,
		cat_counts = cat_counts,
		total_count = total_count,
		modified_count = modified_count,
		has_query = has_query,
	}
end

local function get_dropdown_options(cx, key, desc)
	local raw_opts = {}
	if key == "theme_dark" or key == "theme_light" then
		raw_opts = get_themes_cached(cx)
	elseif desc and type(desc.enum) == "table" then
		raw_opts = desc.enum
	end

	local items = {}
	if desc and desc.nullable then
		table.insert(items, {
			label = "跟随默认 / 清空",
			detail = "nil",
			is_nil = true,
		})
	end
	for _, opt in ipairs(raw_opts) do
		local raw_s = tostring(opt)
		table.insert(items, {
			label = format_value_compact(key, opt, desc),
			detail = raw_s,
			raw_val = opt,
		})
	end
	return items
end

local function build_setting_row(cx, entry, row_pos, page_len)
	local ui = tern.ui
	local key = entry.key
	local val = entry.val
	local desc = entry.desc
	local meta = entry.meta
	local title = meta.title or key
	local summary = meta.desc or (desc.doc ~= "" and desc.doc or "")
	local dd_open = (state.open_dropdown == key)

	local title_children = {}
	if entry.modified then
		table.insert(title_children, ui.el("span", { class = "zhcn-dot", title = "已修改（偏离默认值）" }))
	end
	table.insert(title_children, ui.el("span", { class = "zhcn-t", text = title }))
	table.insert(title_children, ui.el("span", { class = "zhcn-key", text = key }))

	local lbl_children = {
		ui.el("div", { class = "zhcn-t-line" }, title_children),
	}
	if summary ~= "" then
		table.insert(lbl_children, ui.el("div", { class = "zhcn-h", text = summary }))
	end

	local ctl_children = {}
	if desc.type == "boolean" then
		local is_on = val == true
		table.insert(
			ctl_children,
			ui.el("button", {
				class = is_on and "zhcn-sw on" or "zhcn-sw",
				title = is_on and "已开启，点击关闭" or "已关闭，点击开启",
				actions = { click = "toggle:" .. key },
			}, {
				ui.el("span", { class = "zhcn-sw-knob" }),
			})
		)
	elseif is_inline_enum(key, desc) then
		local seg_btns = {}
		local eff_val = is_null(val) and desc.default or val
		for idx, opt in ipairs(desc.enum) do
			local active = (not is_null(eff_val)) and tostring(eff_val) == tostring(opt)
			table.insert(
				seg_btns,
				ui.el("button", {
					class = active and "zhcn-seg-btn on" or "zhcn-seg-btn",
					text = format_value_compact(key, opt, desc),
					title = tostring(opt),
					actions = { click = "seg:" .. tostring(idx) .. ":" .. key },
				})
			)
		end
		table.insert(ctl_children, ui.el("div", { class = "zhcn-seg" }, seg_btns))
	elseif is_steppable_setting(key, val, desc) then
		local pct_num = parse_percent_str(val)
		local min_v = desc.range and tonumber(desc.range.min) or nil
		local max_v = desc.range and tonumber(desc.range.max) or nil
		local cur_num = pct_num or tonumber(val)
		if cur_num == nil and not is_null(desc.default) then
			cur_num = parse_percent_str(desc.default) or tonumber(desc.default)
		end
		local at_min = (pct_num == nil and cur_num ~= nil and min_v ~= nil and cur_num <= min_v)
		local at_max = (pct_num == nil and cur_num ~= nil and max_v ~= nil and cur_num >= max_v)
		local val_tip = "点击手动输入精确数值"
		if CELL_ADJUST_KEYS[key] then
			val_tip = "点击手动输入像素整数（如 2、-1）或百分比（如 20%）"
		elseif min_v ~= nil and max_v ~= nil then
			val_tip = string.format("点击手动输入（范围 %s ~ %s）", format_number_display(min_v), format_number_display(max_v))
		end
		local display_text
		if pct_num ~= nil then
			display_text = tostring(pct_num) .. "%"
		else
			local display_val = not is_null(val) and val or desc.default
			display_text = format_number_display(display_val)
		end
		table.insert(
			ctl_children,
			ui.el("div", { class = "zhcn-step" }, {
				ui.el("button", {
					class = at_min and "zhcn-step-btn disabled" or "zhcn-step-btn",
					text = "−",
					title = at_min and "已达最小值" or "减少（按住 Shift 加快步进）",
					actions = not at_min and { click = "step:-:" .. key } or nil,
				}),
				ui.el("button", {
					class = entry.modified and "zhcn-step-val modified" or "zhcn-step-val",
					text = display_text,
					title = val_tip,
					actions = { click = "edit:" .. key },
				}),
				ui.el("button", {
					class = at_max and "zhcn-step-btn disabled" or "zhcn-step-btn",
					text = "+",
					title = at_max and "已达最大值" or "增加（按住 Shift 加快步进）",
					actions = not at_max and { click = "step:+:" .. key } or nil,
				}),
			})
		)
	elseif is_dropdown_setting(key, desc) then
		local trig_cls = "zhcn-val-btn"
		if entry.modified then
			trig_cls ..= " modified"
		end
		if dd_open then
			trig_cls ..= " open"
		end
		local dd_children = {
			ui.el("button", {
				class = trig_cls,
				title = dd_open and "收起选项列表" or "点击展开行内选项列表",
				actions = { click = "dd_toggle:" .. key },
			}, {
				ui.el("span", { class = "zhcn-val-txt", text = format_value_compact(key, val, desc) }),
				ui.el("span", { class = "zhcn-chev", text = dd_open and "▴" or "▾" }),
			}),
		}
		if dd_open then
			local opts = get_dropdown_options(cx, key, desc)
			local eff_val = is_null(val) and desc.default or val
			local menu_items = {}
			for idx, opt in ipairs(opts) do
				local is_cur = (opt.is_nil and is_null(val))
					or (not opt.is_nil and not is_null(eff_val) and tostring(eff_val) == tostring(opt.raw_val))
				local item_children = {
					ui.el("span", { class = "zhcn-dd-main", text = opt.label }),
				}
				if opt.detail and opt.detail ~= opt.label then
					table.insert(item_children, ui.el("span", { class = "zhcn-dd-sub", text = opt.detail }))
				end
				table.insert(item_children, ui.el("span", { class = "zhcn-dd-chk", text = is_cur and "✓" or "" }))
				table.insert(
					menu_items,
					ui.el("button", {
						class = is_cur and "zhcn-dd-item on" or "zhcn-dd-item",
						actions = { click = "dd_pick:" .. tostring(idx) .. ":" .. key },
					}, item_children)
				)
			end
			local open_up = (page_len >= 6 and row_pos > page_len - 5)
			table.insert(
				dd_children,
				ui.el("div", { class = open_up and "zhcn-dd-menu up" or "zhcn-dd-menu" }, menu_items)
			)
		end
		table.insert(ctl_children, ui.el("div", { class = "zhcn-dd-wrap" }, dd_children))
	else
		local tip = "点击输入新值"
		if desc.type == "array" or desc.type == "table" then
			tip = "点击编辑 JSON 配置"
		elseif desc.nullable then
			tip = "点击输入文本或路径（留空恢复默认）"
		end
		table.insert(
			ctl_children,
			ui.el("button", {
				class = entry.modified and "zhcn-val-btn modified" or "zhcn-val-btn",
				title = tip,
				actions = { click = "edit:" .. key },
			}, {
				ui.el("span", { class = "zhcn-val-txt", text = format_value_compact(key, val, desc) }),
			})
		)
	end

	if entry.modified then
		table.insert(
			ctl_children,
			ui.el("button", {
				class = "zhcn-reset-btn",
				text = "重置",
				title = "恢复默认值：" .. format_value_compact(key, desc.default, desc),
				actions = { click = "reset:" .. key },
			})
		)
	end

	return ui.el("div", { class = dd_open and "zhcn-row dd-open" or "zhcn-row" }, {
		ui.el("div", { class = "zhcn-lbl" }, lbl_children),
		ui.el("div", { class = "zhcn-ctl" }, ctl_children),
	}), dd_open
end

local function build_pager(total_pages, total_items, unit)
	local ui = tern.ui
	if total_pages <= 1 then
		return nil
	end
	return ui.el("div", { class = "zhcn-pager" }, {
		ui.el("button", {
			class = state.page <= 1 and "zhcn-page-btn disabled" or "zhcn-page-btn",
			text = "上一页",
			actions = state.page > 1 and { click = "page:" .. tostring(state.page - 1) } or nil,
		}),
		ui.el("span", {
			class = "zhcn-page-info",
			text = string.format("第 %d / %d 页 · 共 %d %s", state.page, total_pages, total_items, unit),
		}),
		ui.el("button", {
			class = state.page >= total_pages and "zhcn-page-btn disabled" or "zhcn-page-btn",
			text = "下一页",
			actions = state.page < total_pages and { click = "page:" .. tostring(state.page + 1) } or nil,
		}),
	})
end

local function build_settings_content(cx, data)
	local ui = tern.ui
	local total_items = #data.items
	local total_pages = math.max(1, math.ceil(total_items / PAGE_SIZE))
	if state.page > total_pages then
		state.page = total_pages
	end
	if state.page < 1 then
		state.page = 1
	end

	local head_title = "常规与窗口"
	local head_desc = ""
	if data.has_query then
		head_title = string.format("搜索结果 · 共 %d 项", total_items)
		head_desc = string.format("关键词「%s」 · 已按相关度排序（支持同义词与多词筛选）", state.search)
	else
		for _, c in ipairs(i18n_settings.categories) do
			if c.id == state.category then
				head_title = c.label
				head_desc = c.desc
				break
			end
		end
		if state.modified_only then
			head_desc = "仅显示已修改项 · " .. head_desc
		end
	end

	local body_children = {}
	if total_items == 0 then
		local acts = {
			ui.el("button", {
				class = "zhcn-val-btn modified",
				text = "重新搜索…",
				actions = { click = "search" },
			}),
		}
		if state.search ~= "" then
			table.insert(
				acts,
				ui.el("button", {
					class = "zhcn-val-btn",
					text = "清除搜索",
					actions = { click = "clear_search" },
				})
			)
		end
		if state.modified_only then
			table.insert(
				acts,
				ui.el("button", {
					class = "zhcn-val-btn",
					text = "显示全部设置",
					actions = { click = "toggle_modified" },
				})
			)
		end
		table.insert(
			body_children,
			ui.el("div", { class = "zhcn-empty" }, {
				ui.el("div", {
					class = "zhcn-empty-t",
					text = state.search ~= "" and ("未找到匹配「" .. state.search .. "」的设置项") or "当前分类暂无已修改项",
				}),
				ui.el("div", {
					class = "zhcn-empty-s",
					text = "支持空格组合多关键词（如「窗格 位置」「字体 大小」）与中英文别名搜索。",
				}),
				ui.el("div", { class = "zhcn-empty-acts" }, acts),
			})
		)
	else
		local start_idx = (state.page - 1) * PAGE_SIZE + 1
		local end_idx = math.min(total_items, start_idx + PAGE_SIZE - 1)
		local page_len = end_idx - start_idx + 1
		local row_nodes = {}
		local dd_rendered = false
		for i = start_idx, end_idx do
			local entry = data.items[i]
			if not entry.desc then
				entry.desc = get_desc(cx, entry.key)
				entry.modified = not values_equal(entry.val, entry.desc.default)
			end
			local row_node, is_dd = build_setting_row(cx, entry, i - start_idx + 1, page_len)
			if is_dd then
				dd_rendered = true
			end
			table.insert(row_nodes, row_node)
		end
		table.insert(body_children, ui.el("div", { class = "zhcn-rows" }, row_nodes))
		local pager = build_pager(total_pages, total_items, "项")
		if pager then
			table.insert(body_children, pager)
		end
		return head_title, head_desc, body_children, dd_rendered
	end

	return head_title, head_desc, body_children, false
end

local function build_keybinds_content(cx)
	local ui = tern.ui
	local actions = cx.actions:list()
	local tokens = i18n_settings.tokenize_query(state.keybind_search or "")
	local has_query = #tokens > 0
	local filtered = {}

	local group_labels = {}
	for _, g in ipairs(i18n_actions.groups) do
		group_labels[g.id] = g.label
	end

	for _, a in ipairs(actions) do
		local grp_id, zh_label = i18n_actions.get_action_info(a.id, a.label)
		local grp_label = group_labels[grp_id] or a.group or "其他"
		local keys_str = (a.keys and #a.keys > 0) and table.concat(a.keys, ", ") or ""
		if not has_query then
			table.insert(filtered, { a = a, zh = zh_label, grp = grp_label, keys = keys_str, score = 1 })
		else
			local primary = table.concat({ zh_label, a.id, string.gsub(a.id, "[%._:%-]+", " "), grp_label }, "\n")
			local secondary = table.concat({ a.label or "", keys_str }, "\n")
			local score = i18n_settings.match_query(primary, secondary, tokens)
			if score > 0 then
				table.insert(filtered, { a = a, zh = zh_label, grp = grp_label, keys = keys_str, score = score })
			end
		end
	end

	if has_query and #filtered > 1 then
		table.sort(filtered, function(x, y)
			if x.score ~= y.score then
				return x.score > y.score
			end
			return x.a.id < y.a.id
		end)
	end

	local total_items = #filtered
	local total_pages = math.max(1, math.ceil(total_items / PAGE_SIZE))
	if state.page > total_pages then
		state.page = total_pages
	end
	if state.page < 1 then
		state.page = 1
	end

	local head_title = has_query and string.format("快捷键搜索 · 共 %d 条", total_items) or "快捷键管理"
	local head_desc = has_query
			and ("关键词「" .. state.keybind_search .. "」 · 点击右侧快捷键可直接绑定或覆盖")
		or "点击右侧键位可绑定/覆盖快捷键（如 ctrl+shift+p），变更即时写入 settings.json"

	local body_children = {}
	if total_items == 0 then
		table.insert(
			body_children,
			ui.el("div", { class = "zhcn-empty" }, {
				ui.el("div", { class = "zhcn-empty-t", text = "未找到匹配的命令或快捷键" }),
				ui.el("div", { class = "zhcn-empty-acts" }, {
					ui.el("button", { class = "zhcn-val-btn", text = "清除搜索", actions = { click = "kb_clear" } }),
				}),
			})
		)
	else
		local start_idx = (state.page - 1) * PAGE_SIZE + 1
		local end_idx = math.min(total_items, start_idx + PAGE_SIZE - 1)
		local row_nodes = {}
		for i = start_idx, end_idx do
			local item = filtered[i]
			local a = item.a
			local has_keys = item.keys ~= ""
			table.insert(
				row_nodes,
				ui.el("div", { class = "zhcn-row" }, {
					ui.el("div", { class = "zhcn-lbl" }, {
						ui.el("div", { class = "zhcn-t-line" }, {
							ui.el("span", { class = "zhcn-t", text = item.zh }),
							ui.el("span", { class = "zhcn-key", text = a.id }),
						}),
						ui.el("div", { class = "zhcn-h", text = item.grp }),
					}),
					ui.el("div", { class = "zhcn-ctl" }, {
						ui.el("button", {
							class = has_keys and "zhcn-val-btn modified" or "zhcn-val-btn",
							text = has_keys and item.keys or "绑定按键…",
							title = "点击绑定或覆盖快捷键",
							actions = { click = "kb_bind:" .. a.id },
						}),
						ui.el("button", {
							class = "zhcn-reset-btn",
							text = "执行",
							title = "立即执行该命令",
							actions = { click = "kb_run:" .. a.id },
						}),
					}),
				})
			)
		end
		table.insert(body_children, ui.el("div", { class = "zhcn-rows" }, row_nodes))
		local pager = build_pager(total_pages, total_items, "条")
		if pager then
			table.insert(body_children, pager)
		end
	end

	return head_title, head_desc, body_children, total_items
end

local function build_view(cx)
	local ui = tern.ui
	local data = collect_settings(cx)
	local override_on = is_override_enabled()
	local in_keybinds = state.tab == "keybinds"
	local in_plugins = state.tab == "plugins"
	local upd_count = plugin_updater.get_update_count()

	local active_query = in_keybinds and state.keybind_search or state.search
	local search_act = in_keybinds and "kb_search" or "search"
	local clear_act = in_keybinds and "kb_clear" or "clear_search"
	local search_placeholder = in_keybinds and "搜索命令或快捷键…" or "搜索设置（中/英文）…"

	local search_children = {
		ui.el("button", {
			class = active_query ~= "" and "zhcn-search-btn has-q" or "zhcn-search-btn",
			title = "点击输入搜索关键词（支持空格多词与同义词）",
			actions = { click = search_act },
		}, {
			ui.el("span", { class = "zhcn-search-ic" }),
			ui.el("span", {
				class = "zhcn-search-txt",
				text = active_query ~= "" and active_query or search_placeholder,
			}),
		}),
	}
	if active_query ~= "" then
		table.insert(
			search_children,
			ui.el("button", {
				class = "zhcn-search-x",
				text = "×",
				title = "清除搜索",
				actions = { click = clear_act },
			})
		)
	end

	-- 左侧分类导航列表
	local nav_items = {}
	for _, c in ipairs(i18n_settings.categories) do
		local cnt = data.cat_counts[c.id] or 0
		if c.id ~= "other" or cnt > 0 then
			local active = (not in_keybinds) and (not in_plugins) and (not data.has_query) and (state.category == c.id)
			table.insert(
				nav_items,
				ui.el("button", {
					class = active and "zhcn-nav-row on" or "zhcn-nav-row",
					actions = { click = "cat:" .. c.id },
				}, {
					ui.el("span", { class = "zhcn-nav-lbl", text = c.label }),
					ui.el("span", { class = "zhcn-nav-cnt", text = tostring(cnt) }),
				})
			)
		end
	end

	table.insert(nav_items, ui.el("div", { class = "zhcn-nav-sep" }))
	table.insert(
		nav_items,
		ui.el("button", {
			class = in_keybinds and "zhcn-nav-row on" or "zhcn-nav-row",
			actions = { click = "tab:keybinds" },
		}, {
			ui.el("span", { class = "zhcn-nav-lbl", text = "快捷键管理" }),
		})
	)

	local upd_nav_children = {
		ui.el("span", { class = "zhcn-nav-lbl", text = "插件更新" }),
	}
	if upd_count > 0 then
		table.insert(upd_nav_children, ui.el("span", { class = "zhcn-nav-badge", text = tostring(upd_count) }))
	end
	table.insert(
		nav_items,
		ui.el("button", {
			class = in_plugins and "zhcn-nav-row on" or "zhcn-nav-row",
			actions = { click = "tab:plugins" },
		}, upd_nav_children)
	)

	-- 侧栏底部紧凑次要工具区
	local mod_label = data.modified_count > 0
			and string.format("仅看已修改 (%d)", data.modified_count)
		or "仅看已修改"
	local nav_foot = ui.el("div", { class = "zhcn-nav-foot" }, {
		ui.el("button", {
			class = state.modified_only and "zhcn-tool-btn on" or "zhcn-tool-btn",
			actions = { click = "toggle_modified" },
		}, {
			ui.el("span", { class = "zhcn-tool-lbl", text = mod_label }),
			ui.el("span", { class = "zhcn-tool-val", text = state.modified_only and "开" or "关" }),
		}),
		ui.el("button", {
			class = override_on and "zhcn-tool-btn on" or "zhcn-tool-btn",
			title = "默认关闭：Ctrl+, 仍打开 Tern 原生设置",
			actions = { click = "toggle_override" },
		}, {
			ui.el("span", { class = "zhcn-tool-lbl", text = "接管 Ctrl+," }),
			ui.el("span", { class = "zhcn-tool-val", text = override_on and "开" or "关" }),
		}),
		ui.el("button", {
			class = "zhcn-tool-btn",
			title = "直达 Tern 原生设置弹窗",
			actions = { click = "open_native_prefs" },
		}, {
			ui.el("span", { class = "zhcn-tool-lbl", text = "打开原生设置" }),
			ui.el("span", { class = "zhcn-tool-val", text = "↗" }),
		}),
	})

	local sidebar = ui.el("aside", { class = "zhcn-nav" }, {
		ui.el("div", { class = "zhcn-brand" }, {
			ui.el("span", { class = "zhcn-brand-mark", text = "中" }),
			ui.el("span", { class = "zhcn-brand-t", text = "中文设置" }),
		}),
		ui.el("div", { class = "zhcn-search" }, search_children),
		ui.el("nav", { class = "zhcn-nav-list" }, nav_items),
		nav_foot,
	})

	-- 右侧主内容区
	local head_title, head_desc, body_children, dd_rendered
	if in_keybinds then
		head_title, head_desc, body_children = build_keybinds_content(cx)
		dd_rendered = false
	elseif in_plugins then
		head_title, head_desc, body_children = plugin_updater.build_updater_content(cx)
		dd_rendered = false
	else
		head_title, head_desc, body_children, dd_rendered = build_settings_content(cx, data)
	end

	local main_head = ui.el("header", { class = "zhcn-head" }, {
		ui.el("div", { class = "zhcn-head-txt" }, {
			ui.el("h1", { class = "zhcn-title", text = head_title }),
			ui.el("p", { class = "zhcn-lead", text = head_desc }),
		}),
		ui.el("button", {
			class = "zhcn-close",
			text = "×",
			title = "关闭中文设置标签页",
			actions = { click = "close_panel" },
		}),
	})

	local main_panel = ui.el("main", { class = "zhcn-main" }, {
		main_head,
		ui.el("div", { class = "zhcn-scroll" }, body_children),
	})

	local app_children = { sidebar, main_panel }
	if dd_rendered then
		table.insert(
			app_children,
			ui.el("button", {
				class = "zhcn-dd-backdrop",
				title = "点击收起下拉列表",
				actions = { click = "dd_close" },
			})
		)
	end

	return ui.col({
		ui.el("div", { class = "zhcn-app" }, app_children),
	})
end

local function close_panel(cx)
	local p = state.pane
	state.pane = nil
	state.open_dropdown = nil
	if p ~= nil then
		pcall(function()
			cx.layout:close(p)
		end)
	end
end

-- 若插件热重载导致内存中的 state.pane 丢失，自动从 cx.canvas:list() 找回已打开的中文设置中心标签页
local function adopt_existing_pane(cx)
	if state.pane ~= nil or not cx then
		return
	end
	local ok, list = pcall(function()
		return cx.canvas:list()
	end)
	if ok and type(list) == "table" then
		for _, info in ipairs(list) do
			if info and info.pane and info.title == "中文设置中心" then
				state.pane = info.pane
				return
			end
		end
	end
end

local function refresh_canvas(cx, opts)
	ensure_desc_warm(cx)
	adopt_existing_pane(cx)
	local view = build_view(cx)
	local focus_existing = opts and opts.focus == true

	if state.pane ~= nil then
		local ok_get, existing = pcall(function()
			return cx.canvas:get(state.pane)
		end)
		if ok_get and existing then
			local ok_set = pcall(function()
				cx.canvas:set(state.pane, {
					title = "中文设置中心",
					view = view,
				})
			end)
			if ok_set then
				if focus_existing then
					pcall(function()
						cx.layout:focus(state.pane)
					end)
				end
				return true
			end
		end
		state.pane = nil
	end

	-- 使用独立全宽标签页 ("tab")：窗口缩放/点外部/展开下拉框绝不误退，且不受其他标签分屏挤压
	local pane_id, err = cx.canvas:open({
		title = "中文设置中心",
		about = "Tern 简体中文设置中心：仿原生双栏设置面板，支持中英文多关键词与同义词搜索",
		view = view,
		how = "tab",
		focus = true,
	})
	if pane_id then
		state.pane = pane_id
		return true
	end
	cx:toast("error", "无法打开中文设置中心", tostring(err))
	return false
end

-- 仅当设置中心标签页处于打开状态时原地刷新，绝不在后台静默检查时主动弹出新标签
local function refresh_if_open(cx)
	if not cx or state.pane == nil then
		return
	end
	local ok_get, existing = pcall(function()
		return cx.canvas:get(state.pane)
	end)
	if ok_get and existing then
		refresh_canvas(cx)
	end
end

local function open_native_preferences(cx)
	state.open_dropdown = nil
	bypass_override = true
	local ok, err = pcall(function()
		cx:command("preferences")
	end)
	bypass_override = false
	if not ok then
		cx:toast("error", "打开原生设置失败", tostring(err))
	end
end

local function prompt_search_settings(cx)
	ensure_desc_warm(cx)
	cx:prompt({
		value = state.search,
		placeholder = "输入中文/英文/空格多关键词（如：窗格 位置、字体 大小、tabs）…",
		action = "搜索",
	}):next(function(text, err, ncx)
		if err or text == nil or not ncx then
			return
		end
		state.tab = "settings"
		state.open_dropdown = nil
		state.search = string.match(text, "^%s*(.-)%s*$") or ""
		state.page = 1
		refresh_canvas(ncx, { focus = true })
	end)
end

local function open_chinese_menu(cx)
	local actions = cx.actions:list()
	local by_group = {}
	for _, g in ipairs(i18n_actions.groups) do
		by_group[g.id] = {}
	end
	by_group["other"] = {}

	for _, a in ipairs(actions) do
		local grp_id, zh_label = i18n_actions.get_action_info(a.id, a.label)
		if not by_group[grp_id] then
			grp_id = "other"
		end
		local keys_str = (a.keys and #a.keys > 0) and ("  [" .. table.concat(a.keys, ", ") .. "]") or ""
		local detail = a.id .. keys_str
		table.insert(by_group[grp_id], {
			label = zh_label,
			detail = detail,
			group = nil,
			action_id = a.id,
		})
	end

	local items = {}
	for _, g in ipairs(i18n_actions.groups) do
		local list = by_group[g.id]
		if list and #list > 0 then
			for _, it in ipairs(list) do
				it.group = g.label
				table.insert(items, it)
			end
		end
	end
	for _, it in ipairs(by_group["other"]) do
		it.group = "其他功能"
		table.insert(items, it)
	end

	cx:pick({
		items = items,
		placeholder = "输入中文或英文命令名称筛选菜单操作…",
		action = "执行",
	}):next(function(choice, err, ncx)
		if err then
			if ncx then
				ncx:toast("error", "打开中文菜单失败", tostring(err))
			end
			return
		end
		if not choice or not ncx then
			return
		end
		if choice.action_id == "preferences" then
			open_native_preferences(ncx)
			return
		end
		local ok, run_err = pcall(function()
			ncx.actions:run(choice.action_id)
		end)
		if not ok then
			ncx:toast("error", "执行命令失败: " .. choice.label, tostring(run_err))
		end
	end)
end

local function parse_input_value(raw, desc)
	local trimmed = string.match(raw, "^%s*(.-)%s*$")
	if trimmed == "" and desc.nullable then
		return true, nil
	end
	if desc.type == "integer" or desc.type == "number" then
		local num = tonumber(trimmed)
		if not num then
			return false, "请输入有效的数字"
		end
		if desc.type == "integer" then
			num = math.floor(num + 0.5)
		end
		if desc.range then
			local min_v = tonumber(desc.range.min)
			local max_v = tonumber(desc.range.max)
			if min_v ~= nil and num < min_v then
				return false, string.format("数值不能小于 %s", format_number_display(min_v))
			end
			if max_v ~= nil and num > max_v then
				return false, string.format("数值不能大于 %s", format_number_display(max_v))
			end
		end
		return true, num
	end
	if desc.type == "array" or desc.type == "table" then
		local ok, decoded = pcall(tern.json.decode, trimmed)
		if not ok then
			return false, "请输入合法的 JSON 格式: " .. tostring(decoded)
		end
		return true, decoded
	end
	if desc.type == "any" then
		local num = tonumber(trimmed)
		if num ~= nil and tostring(num) == trimmed then
			return true, num
		end
		if trimmed == "true" then
			return true, true
		elseif trimmed == "false" then
			return true, false
		elseif string.sub(trimmed, 1, 1) == "[" or string.sub(trimmed, 1, 1) == "{" then
			local ok, decoded = pcall(tern.json.decode, trimmed)
			if ok then
				return true, decoded
			end
		end
		return true, raw
	end
	return true, raw
end

local function handle_edit_setting(cx, key)
	local ok, desc = pcall(function()
		return cx.settings:describe(key)
	end)
	if not ok then
		cx:toast("error", "读取设置描述失败", tostring(desc))
		return
	end
	local cur = cx.settings:get(key)
	local meta = i18n_settings.get_meta(key)
	local hint = "输入新值"
	if CELL_ADJUST_KEYS[key] then
		hint = "输入像素整数（如 2、-1）或百分比（如 20%）"
	elseif desc.type == "array" or desc.type == "table" then
		hint = "输入 JSON 格式（如 [] 或 {}）"
	elseif desc.type == "integer" or desc.type == "number" then
		if desc.range then
			hint = string.format(
				"输入精确数值（%s ~ %s）",
				format_number_display(desc.range.min),
				format_number_display(desc.range.max)
			)
		else
			hint = "输入精确数值"
		end
	elseif desc.nullable then
		hint = "输入文本或路径（留空恢复默认）"
	end

	cx:prompt({
		value = format_editable_value(cur),
		placeholder = (meta.title or key) .. " · " .. hint,
		action = "保存",
	}):next(function(text, err, ncx)
		if err or text == nil or not ncx then
			return
		end
		local parse_ok, parsed = parse_input_value(text, desc)
		if not parse_ok then
			ncx:toast("error", "格式错误", tostring(parsed))
			return
		end
		local set_ok, set_err = pcall(function()
			ncx.settings:set(key, parsed)
		end)
		if set_ok then
			ncx:toast("info", "已保存设置", (meta.title or key) .. " 已更新")
			refresh_canvas(ncx)
		else
			ncx:toast("error", "保存失败: " .. key, tostring(set_err))
		end
	end)
end

-- 监听标签页关闭，及时清空 pane ID 与展开状态
tern.on("pane_closed", function(ev)
	if state.pane ~= nil and ev and ev.pane == state.pane then
		state.pane = nil
		state.open_dropdown = nil
	end
end)

-- 处理 Canvas 内所有交互事件（热重载后自动重新接管已打开的本插件标签页）
tern.on("canvas_action", function(ev, cx)
	if not ev or not ev.pane then
		return false
	end
	if state.pane == nil then
		state.pane = ev.pane
	elseif ev.pane ~= state.pane then
		return false
	end
	local act = ev.act or ""

	if act == "close_panel" then
		close_panel(cx)
		return true
	elseif act == "dd_close" then
		if state.open_dropdown ~= nil then
			state.open_dropdown = nil
			refresh_canvas(cx)
		end
		return true
	elseif string.sub(act, 1, 10) == "dd_toggle:" then
		local key = string.sub(act, 11)
		if state.open_dropdown == key then
			state.open_dropdown = nil
		else
			state.open_dropdown = key
		end
		refresh_canvas(cx)
		return true
	elseif string.sub(act, 1, 8) == "dd_pick:" then
		local idx_str, key = string.match(act, "^dd_pick:(%d+):(.+)$")
		local idx = idx_str and tonumber(idx_str) or nil
		state.open_dropdown = nil
		if idx and key then
			local desc = get_desc(cx, key)
			local opts = get_dropdown_options(cx, key, desc)
			local choice = opts[idx]
			if choice then
				local target = choice.is_nil and nil or choice.raw_val
				local set_ok, set_err = pcall(function()
					cx.settings:set(key, target)
				end)
				if not set_ok then
					cx:toast("error", "设置失败: " .. key, tostring(set_err))
				end
			end
		end
		refresh_canvas(cx)
		return true
	end

	-- 任何非下拉操作均自动收起当前下拉菜单
	state.open_dropdown = nil

	if act == "tab:settings" then
		state.tab = "settings"
		state.page = 1
		refresh_canvas(cx)
		return true
	elseif act == "tab:keybinds" then
		state.tab = "keybinds"
		state.page = 1
		refresh_canvas(cx)
		return true
	elseif act == "tab:plugins" then
		state.tab = "plugins"
		refresh_canvas(cx)
		if not plugin_updater.has_items() and not plugin_updater.is_checking() then
			plugin_updater.check_updates(cx, {
				force = true,
				silent = false,
				on_change = refresh_if_open,
			})
		end
		return true
	elseif string.sub(act, 1, 4) == "upd_" then
		return plugin_updater.handle_action(act, cx, refresh_if_open)
	elseif act == "open_native_prefs" then
		open_native_preferences(cx)
		return true
	elseif act == "toggle_modified" then
		state.tab = "settings"
		state.modified_only = not state.modified_only
		state.page = 1
		refresh_canvas(cx)
		return true
	elseif act == "clear_search" then
		state.search = ""
		state.page = 1
		refresh_canvas(cx)
		return true
	elseif act == "search" then
		prompt_search_settings(cx)
		return true
	elseif act == "toggle_override" then
		local next_val = not is_override_enabled()
		tern.kv.set(KV_OVERRIDE_KEY, next_val)
		cx:toast(
			"info",
			next_val and "已开启接管 Ctrl+," or "已关闭接管 Ctrl+,",
			next_val and "按下设置快捷键将打开中文设置中心" or "按下设置快捷键将打开 Tern 原生设置"
		)
		refresh_canvas(cx)
		return true
	elseif act == "kb_search" then
		cx:prompt({
			value = state.keybind_search,
			placeholder = "搜索命令中文名、英文 ID 或快捷键…",
			action = "筛选",
		}):next(function(text, err, ncx)
			if err or text == nil or not ncx then
				return
			end
			state.tab = "keybinds"
			state.keybind_search = string.match(text, "^%s*(.-)%s*$") or ""
			state.page = 1
			refresh_canvas(ncx)
		end)
		return true
	elseif act == "kb_clear" then
		state.keybind_search = ""
		state.page = 1
		refresh_canvas(cx)
		return true
	elseif string.sub(act, 1, 4) == "cat:" then
		state.tab = "settings"
		state.category = string.sub(act, 5)
		state.search = ""
		state.page = 1
		refresh_canvas(cx)
		return true
	elseif string.sub(act, 1, 5) == "page:" then
		local p = tonumber(string.sub(act, 6))
		if p then
			state.page = p
			refresh_canvas(cx)
		end
		return true
	elseif string.sub(act, 1, 7) == "toggle:" then
		local key = string.sub(act, 8)
		local cur = cx.settings:get(key)
		local set_ok, set_err = pcall(function()
			cx.settings:set(key, not cur)
		end)
		if set_ok then
			refresh_canvas(cx)
		else
			cx:toast("error", "切换失败: " .. key, tostring(set_err))
		end
		return true
	elseif string.sub(act, 1, 4) == "seg:" then
		local idx_str, key = string.match(act, "^seg:(%d+):(.+)$")
		local idx = idx_str and tonumber(idx_str) or nil
		if idx and key then
			local desc = get_desc(cx, key)
			local opt = desc and desc.enum and desc.enum[idx]
			if opt ~= nil then
				local cur = cx.settings:get(key)
				if not is_null(cur) and tostring(cur) == tostring(opt) then
					return true
				end
				local set_ok, set_err = pcall(function()
					cx.settings:set(key, opt)
				end)
				if set_ok then
					refresh_canvas(cx)
				else
					cx:toast("error", "设置失败: " .. key, tostring(set_err))
				end
			end
		end
		return true
	elseif string.sub(act, 1, 5) == "step:" then
		local dir_str, key = string.match(act, "^step:([%+%-]):(.+)$")
		if dir_str and key then
			local desc = get_desc(cx, key)
			local dir = dir_str == "+" and 1 or -1
			local shift = has_shift_mod(ev)
			local cur = cx.settings:get(key)
			local pct = parse_percent_str(cur)
			local next_val
			if pct ~= nil then
				local pct_step = shift and 5 or 1
				next_val = tostring(pct + dir * pct_step) .. "%"
			else
				local step = compute_step(desc, shift, key)
				local cur_num = tonumber(cur)
				if cur_num == nil and not is_null(desc.default) then
					cur_num = tonumber(desc.default)
				end
				if cur_num == nil then
					cur_num = (desc.range and tonumber(desc.range.min)) or 0
				end
				next_val = cur_num + dir * step
				if desc.type == "integer" or desc.type == "any" or CELL_ADJUST_KEYS[key] then
					next_val = math.floor(next_val + 0.5)
				else
					next_val = math.floor(next_val * 1000 + 0.5) / 1000
				end
				if desc.range then
					local min_v = tonumber(desc.range.min)
					local max_v = tonumber(desc.range.max)
					if min_v ~= nil and next_val < min_v then
						next_val = min_v
					end
					if max_v ~= nil and next_val > max_v then
						next_val = max_v
					end
				end
			end
			if values_equal(cur, next_val) then
				return true
			end
			local set_ok, set_err = pcall(function()
				cx.settings:set(key, next_val)
			end)
			if set_ok then
				refresh_canvas(cx)
			else
				cx:toast("error", "调整数值失败: " .. key, tostring(set_err))
			end
		end
		return true
	elseif string.sub(act, 1, 5) == "edit:" then
		handle_edit_setting(cx, string.sub(act, 6))
		return true
	elseif string.sub(act, 1, 6) == "reset:" then
		local key = string.sub(act, 7)
		local ok, desc = pcall(function()
			return cx.settings:describe(key)
		end)
		if ok then
			local target = is_null(desc.default) and nil or desc.default
			local set_ok, set_err = pcall(function()
				cx.settings:set(key, target)
			end)
			if set_ok then
				cx:toast("info", "已恢复默认", key)
				refresh_canvas(cx)
			else
				cx:toast("error", "恢复失败: " .. key, tostring(set_err))
			end
		end
		return true
	elseif string.sub(act, 1, 8) == "kb_bind:" then
		local aid = string.sub(act, 9)
		cx:prompt({
			value = "",
			placeholder = "输入要绑定的快捷键组合（例如 ctrl+shift+p 或 alt+k）",
			action = "绑定",
		}):next(function(chord, err, ncx)
			if err or chord == nil or not ncx then
				return
			end
			local trimmed = string.match(chord, "^%s*(.-)%s*$")
			if trimmed == "" then
				return
			end
			local bind_ok, bind_err = pcall(function()
				ncx.settings:bind(trimmed, aid)
			end)
			if bind_ok then
				ncx:toast("info", "快捷键已绑定", trimmed .. " -> " .. aid)
				refresh_canvas(ncx)
			else
				ncx:toast("error", "绑定失败", tostring(bind_err))
			end
		end)
		return true
	elseif string.sub(act, 1, 7) == "kb_run:" then
		local aid = string.sub(act, 8)
		if aid == "preferences" then
			open_native_preferences(cx)
			return true
		end
		local run_ok, run_err = pcall(function()
			cx.actions:run(aid)
		end)
		if not run_ok then
			cx:toast("error", "执行失败", tostring(run_err))
		end
		return true
	end

	return false
end)

-- 注册核心中文入口命令
tern.command({
	id = "open_settings",
	title = "中文设置中心",
	group = "中文界面",
	run = function(cx)
		state.tab = "settings"
		state.open_dropdown = nil
		refresh_canvas(cx, { focus = true })
	end,
})

tern.command({
	id = "search_settings",
	title = "中文搜索设置…",
	group = "中文界面",
	run = function(cx)
		prompt_search_settings(cx)
	end,
})

tern.command({
	id = "menu",
	title = "中文菜单：全部功能…",
	group = "中文界面",
	run = function(cx)
		open_chinese_menu(cx)
	end,
})

tern.command({
	id = "keybinds",
	title = "中文快捷键管理",
	group = "中文界面",
	run = function(cx)
		state.tab = "keybinds"
		state.open_dropdown = nil
		state.page = 1
		refresh_canvas(cx, { focus = true })
	end,
})

tern.command({
	id = "check_plugin_updates",
	title = "检查 Tern 插件更新",
	group = "中文界面",
	run = function(cx)
		state.tab = "plugins"
		state.open_dropdown = nil
		refresh_canvas(cx, { focus = true })
		plugin_updater.check_updates(cx, {
			force = true,
			silent = false,
			on_change = refresh_if_open,
		})
	end,
})

tern.command({
	id = "toggle_override",
	title = "切换中文设置接管 (Ctrl+,)",
	group = "中文界面",
	run = function(cx)
		local next_val = not is_override_enabled()
		tern.kv.set(KV_OVERRIDE_KEY, next_val)
		cx:toast("info", next_val and "已开启接管 Ctrl+," or "已关闭接管 Ctrl+,")
		if state.pane then
			local ok_get, existing = pcall(function()
				return cx.canvas:get(state.pane)
			end)
			if ok_get and existing then
				refresh_canvas(cx)
			end
		end
	end,
})

tern.command({
	id = "open_native_settings",
	title = "打开原生设置",
	group = "中文界面",
	run = function(cx)
		open_native_preferences(cx)
	end,
})

-- 在原生命令面板全量注册全部内置命令的中文直达入口
local group_labels = {}
for _, g in ipairs(i18n_actions.groups) do
	group_labels[g.id] = g.label
end

local action_ids = {}
for aid in pairs(i18n_actions.actions) do
	if aid ~= "preferences" then
		table.insert(action_ids, aid)
	end
end
table.sort(action_ids)

for _, aid in ipairs(action_ids) do
	local info = i18n_actions.actions[aid]
	local cmd_id = "zh_" .. string.gsub(aid, "[^a-zA-Z0-9_%-]", "_")
	local grp_title = "中文 · " .. (group_labels[info.group] or "其他")
	tern.command({
		id = cmd_id,
		title = info.label,
		group = grp_title,
		run = function(cx)
			local ok, err = pcall(function()
				cx.actions:run(aid)
			end)
			if not ok then
				cx:toast("error", "执行失败: " .. info.label, tostring(err))
			end
		end,
	})
end

-- 接管 Ctrl+, / Cmd+, 打开设置命令（默认关闭；显式打开原生设置时强制放行）
tern.override("preferences", function(cx)
	if bypass_override or not is_override_enabled() then
		return false
	end
	state.tab = "settings"
	state.open_dropdown = nil
	refresh_canvas(cx, { focus = true })
	return true
end)

-- 窗口启动 5 秒后按冷却策略在后台静默检查插件更新（不阻塞启动，绝不未经确认自动更新）
tern.on("window_start", function()
	tern.timer(5000, function(ncx)
		if ncx then
			plugin_updater.maybe_auto_check(ncx, refresh_if_open)
		end
	end)
end)
