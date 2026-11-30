-- Tern 已安装插件自动检查更新与选择性更新模块
-- 全部进程与网络调用均采用异步 API（tern.process.run / tern.fetch），不阻塞窗口 UI 线程

local M = {}

local KV_AUTO_CHECK = "updater_auto_check"
local KV_INTERVAL_HOURS = "updater_interval_hours"
local KV_PROXY = "updater_proxy"
local KV_LAST_CHECK = "updater_last_check"
local KV_SKIPPED = "updater_skipped"
local KV_CACHE = "updater_cache"

local INTERVAL_OPTIONS = {
	{ hours = 6, label = "6 小时" },
	{ hours = 12, label = "12 小时" },
	{ hours = 24, label = "24 小时" },
	{ hours = 0, label = "仅手动" },
}

local state = {
	plugins_dir = nil,
	checking = false,
	updating_all = false,
	check_gen = 0,
	last_check = 0,
	last_error = nil,
	items = {},
	initialized_from_cache = false,
}

local function now_sec()
	local ok, t = pcall(os.time)
	if ok and type(t) == "number" then
		return t
	end
	return math.floor(tern.now() / 1000)
end

local function trim(s)
	if type(s) ~= "string" then
		return ""
	end
	return string.match(s, "^%s*(.-)%s*$") or ""
end

local function join_path(a, b)
	local sep = (tern.runtime and tern.runtime.os == "windows") and "\\" or "/"
	local clean_a = string.gsub(a, "[/\\]+$", "")
	local clean_b = string.gsub(b, "^[/\\]+", "")
	return clean_a .. sep .. clean_b
end

local function short_commit(hash)
	if type(hash) ~= "string" or #hash == 0 then
		return ""
	end
	return string.sub(hash, 1, 7)
end

-- 配置读写（持久化到 tern.kv）
function M.is_auto_check()
	local v = tern.kv.get(KV_AUTO_CHECK)
	if v == nil then
		return true
	end
	return v == true
end

function M.set_auto_check(enabled)
	tern.kv.set(KV_AUTO_CHECK, enabled == true)
end

function M.get_interval_hours()
	local v = tern.kv.get(KV_INTERVAL_HOURS)
	if type(v) == "number" and (v == 0 or v == 6 or v == 12 or v == 24) then
		return v
	end
	return 12
end

function M.set_interval_hours(hours)
	if hours == 0 or hours == 6 or hours == 12 or hours == 24 then
		tern.kv.set(KV_INTERVAL_HOURS, hours)
	end
end

function M.get_proxy()
	local v = tern.kv.get(KV_PROXY)
	if type(v) == "string" then
		return trim(v)
	end
	return ""
end

function M.set_proxy(proxy)
	local clean = trim(proxy or "")
	tern.kv.set(KV_PROXY, clean ~= "" and clean or nil)
end

local function get_skipped_map()
	local v = tern.kv.get(KV_SKIPPED)
	if type(v) == "table" then
		return v
	end
	return {}
end

local function set_skipped(id, marker)
	local map = get_skipped_map()
	if marker == nil or marker == "" then
		map[id] = nil
	else
		map[id] = marker
	end
	tern.kv.set(KV_SKIPPED, map)
end

local function get_last_check_ts()
	if state.last_check > 0 then
		return state.last_check
	end
	local v = tern.kv.get(KV_LAST_CHECK)
	if type(v) == "number" and v > 0 then
		state.last_check = v
		return v
	end
	return 0
end

local function load_cache_once()
	if state.initialized_from_cache then
		return
	end
	state.initialized_from_cache = true
	state.last_check = get_last_check_ts()
	local cached = tern.kv.get(KV_CACHE)
	if type(cached) == "table" and #cached > 0 and #state.items == 0 then
		state.items = cached
	end
end

local function save_cache()
	local snapshot = {}
	for _, it in ipairs(state.items) do
		table.insert(snapshot, {
			id = it.id,
			name = it.name,
			version = it.version,
			description = it.description,
			loaded_status = it.loaded_status,
			kind = it.kind,
			dir_path = it.dir_path,
			origin_src = it.origin_src,
			repo_url = it.repo_url,
			web_url = it.web_url,
			subpath = it.subpath,
			remote_name = it.remote_name,
			local_commit = it.local_commit,
			remote_commit = it.remote_commit,
			remote_version = it.remote_version,
			commit_title = it.commit_title,
			commit_date = it.commit_date,
			status = it.status == "checking" and "pending" or it.status,
			status_detail = it.status_detail,
		})
	end
	pcall(tern.kv.set, KV_CACHE, snapshot)
end

-- 解析常见仓库地址，提取标准化 Git URL、GitHub owner/repo 与子路径
local function parse_repo_source(raw_src, explicit_subpath)
	local src = trim(raw_src or "")
	if src == "" then
		return nil, nil, nil, nil, nil
	end

	local repo_url = src
	local web_url = nil
	local gh_owner, gh_repo = nil, nil
	local subpath = trim(explicit_subpath or "")

	-- 形式 1：github.com/OWNER/REPO[/SUBPATH]
	local o1, r1, rest1 = string.match(src, "^github%.com/([^/%s]+)/([^/%s]+)(.*)$")
	if o1 and r1 then
		r1 = string.gsub(r1, "%.git$", "")
		gh_owner, gh_repo = o1, r1
		repo_url = "https://github.com/" .. o1 .. "/" .. r1 .. ".git"
		web_url = "https://github.com/" .. o1 .. "/" .. r1
		if subpath == "" and rest1 and rest1 ~= "" then
			subpath = string.gsub(rest1, "^/+", "")
			subpath = string.gsub(subpath, "/+$", "")
		end
		return repo_url, web_url, gh_owner, gh_repo, subpath
	end

	-- 形式 2：https://github.com/OWNER/REPO[.git][/...]
	local o2, r2, rest2 = string.match(src, "^https?://github%.com/([^/%s]+)/([^/%s#?]+)(.*)$")
	if o2 and r2 then
		r2 = string.gsub(r2, "%.git$", "")
		gh_owner, gh_repo = o2, r2
		repo_url = "https://github.com/" .. o2 .. "/" .. r2 .. ".git"
		web_url = "https://github.com/" .. o2 .. "/" .. r2
		if subpath == "" and rest2 and rest2 ~= "" then
			local sub = string.gsub(rest2, "^/tree/[^/]+/", "")
			sub = string.gsub(sub, "^/+", "")
			sub = string.gsub(sub, "/+$", "")
			if sub ~= "" and not string.match(sub, "^%.git$") then
				subpath = sub
			end
		end
		return repo_url, web_url, gh_owner, gh_repo, subpath
	end

	-- 形式 3：git@github.com:OWNER/REPO[.git] 或 ssh://git@github.com/OWNER/REPO[.git]
	local o3, r3 = string.match(src, "^git@github%.com:([^/%s]+)/([^/%s]+)$")
	if not o3 then
		o3, r3 = string.match(src, "^ssh://git@github%.com/([^/%s]+)/([^/%s]+)$")
	end
	if o3 and r3 then
		r3 = string.gsub(r3, "%.git$", "")
		gh_owner, gh_repo = o3, r3
		repo_url = "https://github.com/" .. o3 .. "/" .. r3 .. ".git"
		web_url = "https://github.com/" .. o3 .. "/" .. r3
		return repo_url, web_url, gh_owner, gh_repo, subpath
	end

	-- 其他常规 Git URL（GitLab / Gitee / 自建等）
	if string.match(src, "^https?://") then
		web_url = string.gsub(src, "%.git$", "")
	end
	return repo_url, web_url, nil, nil, subpath
end

local function parse_plugin_toml(text)
	if type(text) ~= "string" then
		return {}
	end
	local res = {}
	for line in string.gmatch(text, "[^\r\n]+") do
		local k, v = string.match(line, '^%s*([a-zA-Z0-9_%-]+)%s*=%s*"([^"]*)"')
		if k and v and not res[k] then
			res[k] = v
		end
	end
	return res
end

local function xml_unescape(s)
	if type(s) ~= "string" then
		return ""
	end
	s = string.gsub(s, "&amp;", "&")
	s = string.gsub(s, "&lt;", "<")
	s = string.gsub(s, "&gt;", ">")
	s = string.gsub(s, "&quot;", '"')
	s = string.gsub(s, "&#39;", "'")
	return s
end

local function parse_atom_latest_commit(xml)
	if type(xml) ~= "string" or xml == "" then
		return nil, nil
	end
	local entry = string.match(xml, "<entry[^>]*>(.-)</entry>")
	if not entry then
		return nil, nil
	end
	local title = string.match(entry, "<title[^>]*>(.-)</title>")
	local updated = string.match(entry, "<updated[^>]*>(.-)</updated>")
	if title then
		title = trim(xml_unescape(title))
		title = string.gsub(title, "%s+", " ")
		if #title > 64 then
			title = string.sub(title, 1, 61) .. "…"
		end
	end
	if updated then
		local ymd = string.match(updated, "(%d%d%d%d%-%d%d%-%d%d)")
		updated = ymd or trim(updated)
	end
	return title, updated
end

local function build_proxy_env()
	local env = { GIT_TERMINAL_PROMPT = "0" }
	local proxy = M.get_proxy()
	if proxy ~= "" then
		env.HTTP_PROXY = proxy
		env.HTTPS_PROXY = proxy
		env.http_proxy = proxy
		env.https_proxy = proxy
	end
	return env, proxy
end

local function build_git_ls_remote_argv(repo_url, proxy)
	local argv = { "git" }
	if proxy and proxy ~= "" then
		table.insert(argv, "-c")
		table.insert(argv, "http.proxy=" .. proxy)
		table.insert(argv, "-c")
		table.insert(argv, "https.proxy=" .. proxy)
	end
	table.insert(argv, "ls-remote")
	table.insert(argv, repo_url)
	table.insert(argv, "HEAD")
	return argv
end

-- 异步 HTTP GET：若用户已配置代理，优先走 proxied curl（避免直连超时等待），否则直接走 tern.fetch
local function fetch_text_async(url, cb)
	local proxy = M.get_proxy()
	local function run_direct_fetch(next_cb)
		local ok_fetch = pcall(tern.fetch, url, { timeout_ms = 10000 }, function(res, ncx)
			if res and not res.error and res.status >= 200 and res.status < 300 then
				next_cb(res.body or "", nil, ncx)
				return
			end
			local err = (res and (res.error or ("HTTP " .. tostring(res.status)))) or "网络请求失败"
			next_cb(nil, err, ncx)
		end)
		if not ok_fetch then
			next_cb(nil, "tern.fetch 调用失败", nil)
		end
	end

	if proxy ~= "" then
		local env = build_proxy_env()
		local ok = pcall(tern.process.run, {
			"curl",
			"-fsSL",
			"--max-time",
			"12",
			"-x",
			proxy,
			url,
		}, {
			env = env,
			timeout_ms = 14000,
		}, function(res, ncx)
			if res and res.status == 0 and res.stdout then
				cb(res.stdout, nil, ncx)
			else
				run_direct_fetch(cb)
			end
		end)
		if not ok then
			run_direct_fetch(cb)
		end
		return
	end

	run_direct_fetch(cb)
end

-- 异步获取远程 plugin.toml 版本号与最新提交摘要（不走 api.github.com，防 403 限流）
local function fetch_github_metadata(item, cb)
	if not item.gh_owner or not item.gh_repo then
		cb(nil)
		return
	end
	local sub = (item.subpath and item.subpath ~= "") and (item.subpath .. "/") or ""
	local toml_url = string.format(
		"https://raw.githubusercontent.com/%s/%s/HEAD/%splugin.toml",
		item.gh_owner,
		item.gh_repo,
		sub
	)
	local atom_url = string.format(
		"https://github.com/%s/%s/commits/HEAD.atom",
		item.gh_owner,
		item.gh_repo
	)

	local remaining = 2
	local last_cx = nil
	local function done_one(ncx)
		if ncx then
			last_cx = ncx
		end
		remaining -= 1
		if remaining <= 0 then
			cb(last_cx)
		end
	end

	fetch_text_async(toml_url, function(body, err, ncx)
		if body and not err then
			local parsed = parse_plugin_toml(body)
			if parsed.version and parsed.version ~= "" then
				item.remote_version = parsed.version
			end
		end
		done_one(ncx)
	end)

	fetch_text_async(atom_url, function(body, err, ncx)
		if body and not err then
			local title, dt = parse_atom_latest_commit(body)
			if title and title ~= "" then
				item.commit_title = title
			end
			if dt and dt ~= "" then
				item.commit_date = dt
			end
		end
		done_one(ncx)
	end)
end

-- 异步执行 git ls-remote，返回 commit hash
local function run_ls_remote(repo_url, cb)
	local env, proxy = build_proxy_env()
	local argv = build_git_ls_remote_argv(repo_url, proxy)
	local ok = pcall(tern.process.run, argv, {
		env = env,
		timeout_ms = 16000,
	}, function(res, ncx)
		if res and res.status == 0 then
			local hash = string.match(res.stdout or "", "^([0-9a-fA-F]+)%s+")
			if hash and #hash >= 7 then
				cb(string.lower(hash), nil, ncx)
				return
			end
			cb(nil, "未解析到远端 HEAD 提交", ncx)
			return
		end
		local err_msg = res and trim(res.stderr or "") or "git ls-remote 失败"
		if res and res.timed_out then
			err_msg = "连接远端超时"
		elseif err_msg == "" then
			err_msg = "git ls-remote 返回状态 " .. tostring(res and res.status or -1)
		elseif #err_msg > 90 then
			err_msg = string.sub(err_msg, 1, 87) .. "…"
		end
		if proxy == "" and (string.find(err_msg, "SSL") or string.find(err_msg, "TLS") or string.find(err_msg, "timed out") or string.find(err_msg, "Could not resolve")) then
			err_msg = err_msg .. "（可在上方配置代理）"
		end
		cb(nil, err_msg, ncx)
	end)
	if not ok then
		cb(nil, "无法执行 git 命令（请确认已安装 git）", nil)
	end
end

local function check_remote_item(item, cb)
	if not item.repo_url or item.repo_url == "" then
		item.status = "error"
		item.status_detail = "来源信息缺少仓库地址"
		cb(nil)
		return
	end

	run_ls_remote(item.repo_url, function(remote_hash, err, ncx)
		if not remote_hash then
			item.status = "error"
			item.status_detail = err or "无法检查远端更新"
			cb(ncx)
			return
		end

		item.remote_commit = remote_hash
		if item.local_commit and item.local_commit ~= "" and string.lower(item.local_commit) == remote_hash then
			item.status = "up_to_date"
			item.status_detail = "当前已是最新提交"
			cb(ncx)
			return
		end

		-- commit 变化或缺少本地 commit：进一步拉取远程 plugin.toml 版本与最新提交摘要
		fetch_github_metadata(item, function(ncx2)
			local skipped_map = get_skipped_map()
			local skipped_marker = skipped_map[item.id]
			if skipped_marker and (skipped_marker == remote_hash or (item.remote_version and skipped_marker == item.remote_version)) then
				item.status = "skipped"
				item.status_detail = "已跳过此版本"
			else
				item.status = "update_available"
				item.status_detail = "发现新版本，可点击右侧更新"
			end
			cb(ncx2 or ncx)
		end)
	end)
end

local function check_linked_item(item, cb)
	if not item.dir_path or item.dir_path == "" then
		item.status = "local_only"
		item.status_detail = "本地链接插件（路径未知）"
		cb(nil)
		return
	end

	local env = build_proxy_env()
	-- 第 1 步：读取本地 HEAD
	local ok_head = pcall(tern.process.run, { "git", "-C", item.dir_path, "rev-parse", "HEAD" }, {
		env = env,
		timeout_ms = 5000,
	}, function(res_h, ncx_h)
		if not res_h or res_h.status ~= 0 then
			item.status = "local_only"
			item.status_detail = "本地开发目录（非 Git 仓库，保护不覆盖）"
			cb(ncx_h)
			return
		end
		item.local_commit = string.lower(trim(res_h.stdout or ""))

		-- 第 2 步：读取远端列表（优先检查自己的 origin，没有 origin 时再回退到 upstream）
		local ok_rem = pcall(tern.process.run, { "git", "-C", item.dir_path, "remote", "-v" }, {
			env = env,
			timeout_ms = 5000,
		}, function(res_r, ncx_r)
			if not res_r or res_r.status ~= 0 then
				item.status = "local_only"
				item.status_detail = "本地 Git 仓库（未配置远端）"
				cb(ncx_r)
				return
			end
			local remotes = {}
			for line in string.gmatch(res_r.stdout or "", "[^\r\n]+") do
				local rname, rurl = string.match(line, "^(%S+)%s+(%S+)%s+%(fetch%)")
				if rname and rurl then
					remotes[rname] = rurl
				end
			end
			local pick_name = remotes.origin and "origin" or (remotes.upstream and "upstream" or nil)
			if not pick_name then
				item.status = "local_only"
				item.status_detail = "本地 Git 仓库（未配置 origin / upstream）"
				cb(ncx_r)
				return
			end

			item.remote_name = pick_name
			local r_url, w_url, g_own, g_repo, g_sub = parse_repo_source(remotes[pick_name], "")
			item.repo_url = r_url
			item.web_url = w_url
			item.gh_owner = g_own
			item.gh_repo = g_repo
			item.subpath = g_sub

			-- 第 3 步：只读检查远端 HEAD
			run_ls_remote(r_url, function(remote_hash, err, ncx_ls)
				if not remote_hash then
					item.status = "error"
					item.status_detail = "检查 " .. pick_name .. " 失败：" .. tostring(err)
					cb(ncx_ls)
					return
				end
				item.remote_commit = remote_hash
				if remote_hash == item.local_commit then
					item.status = "up_to_date"
					item.status_detail = "与 " .. pick_name .. " 同步（本地链接受保护）"
					cb(ncx_ls)
					return
				end

				-- 第 4 步：检查远端 commit 是否已是本地 HEAD 祖先（防止个人魔改领先 upstream 时误报）
				local ok_anc = pcall(tern.process.run, {
					"git",
					"-C",
					item.dir_path,
					"merge-base",
					"--is-ancestor",
					remote_hash,
					"HEAD",
				}, {
					env = env,
					timeout_ms = 5000,
				}, function(res_a, ncx_a)
					if res_a and res_a.status == 0 then
						item.status = "up_to_date"
						item.status_detail = "已包含 " .. pick_name .. " 最新提交（本地开发分支领先）"
						cb(ncx_a)
						return
					end
					-- 远端确实存在未合并的新提交：只读提示，绝不自动覆盖
					fetch_github_metadata(item, function(ncx_m)
						item.status = "upstream_ahead"
						item.status_detail = pick_name .. " 有新提交（本地链接受保护，请手动 git fetch/merge）"
						cb(ncx_m or ncx_a)
					end)
				end)
				if not ok_anc then
					item.status = "upstream_ahead"
					item.status_detail = pick_name .. " 有新提交（本地链接受保护）"
					cb(ncx_ls)
				end
			end)
		end)
		if not ok_rem then
			item.status = "local_only"
			item.status_detail = "本地链接插件"
			cb(ncx_h)
		end
	end)
	if not ok_head then
		item.status = "local_only"
		item.status_detail = "本地链接插件（受保护）"
		cb(nil)
	end
end

-- 解析 .tern-origin.json（兼容各字段命名）
local function read_origin_json(plugin_dir)
	local p = join_path(plugin_dir, ".tern-origin.json")
	if not tern.fs.exists(p) then
		return nil
	end
	local ok_read, raw = pcall(tern.fs.read, p, 65536)
	if not ok_read or type(raw) ~= "string" then
		return nil
	end
	local ok_dec, data = pcall(tern.json.decode, raw)
	if not ok_dec or type(data) ~= "table" then
		return nil
	end
	local src = data.source or data.src or data.from or data.url or data.repo or data.remote
	if type(src) ~= "string" or trim(src) == "" then
		return nil
	end
	local commit = data.commit or data.rev or data.sha or data.head or ""
	local subpath = data.subpath or data.path or data.subdir or ""
	return {
		source = trim(src),
		commit = type(commit) == "string" and trim(commit) or "",
		subpath = type(subpath) == "string" and trim(subpath) or "",
	}
end

local function read_local_manifest(plugin_dir)
	local p = join_path(plugin_dir, "plugin.toml")
	if not tern.fs.exists(p) then
		return {}
	end
	local ok, raw = pcall(tern.fs.read, p, 65536)
	if not ok or type(raw) ~= "string" then
		return {}
	end
	return parse_plugin_toml(raw)
end

local function sort_items(list)
	local rank = {
		update_available = 1,
		upstream_ahead = 2,
		checking = 3,
		error = 4,
		skipped = 5,
		up_to_date = 6,
		local_only = 7,
		pending = 8,
	}
	table.sort(list, function(a, b)
		local ra = rank[a.status] or 9
		local rb = rank[b.status] or 9
		if ra ~= rb then
			return ra < rb
		end
		return (a.id or "") < (b.id or "")
	end)
end

local function discover_plugins(plugins_dir, loaded_list)
	local by_id = {}
	for _, p in ipairs(loaded_list or {}) do
		if type(p) == "table" and type(p.id) == "string" and p.id ~= "" then
			by_id[p.id] = {
				id = p.id,
				name = p.name or p.id,
				version = p.version or "",
				description = p.description or "",
				loaded_status = p.status or "ready",
				kind = "local",
				status = "pending",
			}
		end
	end

	local ok_list, entries = pcall(tern.fs.list, plugins_dir)
	if ok_list and type(entries) == "table" then
		for _, entry in ipairs(entries) do
			if string.sub(entry, 1, 1) ~= "." then
				local path_id = string.match(entry, "^(.+)%.path$")
				if path_id then
					local path_file = join_path(plugins_dir, entry)
					local ok_r, raw_target = pcall(tern.fs.read, path_file, 4096)
					local target_dir = ok_r and trim(raw_target or "") or ""
					local rec = by_id[path_id]
					if not rec then
						local mf = target_dir ~= "" and read_local_manifest(target_dir) or {}
						rec = {
							id = mf.id or path_id,
							name = mf.name or path_id,
							version = mf.version or "",
							description = mf.description or "",
							loaded_status = "unloaded",
							status = "pending",
						}
						by_id[rec.id] = rec
					end
					rec.kind = "linked"
					rec.dir_path = target_dir
				else
					local sub_dir = join_path(plugins_dir, entry)
					local manifest_path = join_path(sub_dir, "plugin.toml")
					if tern.fs.exists(manifest_path) then
						local mf = read_local_manifest(sub_dir)
						local pid = mf.id or entry
						local rec = by_id[pid]
						if not rec then
							rec = {
								id = pid,
								name = mf.name or pid,
								version = mf.version or "",
								description = mf.description or "",
								loaded_status = "unloaded",
								status = "pending",
							}
							by_id[pid] = rec
						end
						-- 若该 id 已被标记为 linked，则保留 linked 保护
						if rec.kind ~= "linked" then
							rec.dir_path = sub_dir
							local origin = read_origin_json(sub_dir)
							if origin then
								rec.kind = "remote"
								rec.origin_src = origin.source
								rec.local_commit = origin.commit
								local r_url, w_url, g_own, g_repo, g_sub = parse_repo_source(origin.source, origin.subpath)
								rec.repo_url = r_url
								rec.web_url = w_url
								rec.gh_owner = g_own
								rec.gh_repo = g_repo
								rec.subpath = g_sub
							else
								rec.kind = "local"
							end
						end
					end
				end
			end
		end
	end

	local result = {}
	for _, rec in pairs(by_id) do
		if rec.kind == "local" then
			rec.status = "local_only"
			rec.status_detail = "本地插件（无远程源）"
		else
			rec.status = "checking"
			rec.status_detail = "正在检查远端提交…"
		end
		table.insert(result, rec)
	end
	sort_items(result)
	return result
end

function M.get_update_count()
	load_cache_once()
	local n = 0
	for _, it in ipairs(state.items) do
		if it.status == "update_available" or it.status == "upstream_ahead" then
			n += 1
		end
	end
	return n
end

function M.get_remote_updateable_items()
	local list = {}
	for _, it in ipairs(state.items) do
		if it.kind == "remote" and it.status == "update_available" and it.origin_src then
			table.insert(list, it)
		end
	end
	return list
end

function M.has_items()
	load_cache_once()
	return #state.items > 0
end

function M.is_checking()
	return state.checking
end

local function format_time_ago(ts)
	if not ts or ts <= 0 then
		return "尚未检查"
	end
	local diff = now_sec() - ts
	if diff < 60 then
		return "刚刚"
	elseif diff < 3600 then
		return string.format("%d 分钟前", math.floor(diff / 60))
	elseif diff < 86400 then
		return string.format("%d 小时前", math.floor(diff / 3600))
	else
		return string.format("%d 天前", math.floor(diff / 86400))
	end
end

local function notify_background_updates(cx)
	if not cx then
		return
	end
	local avail = {}
	local upstream = {}
	for _, it in ipairs(state.items) do
		if it.status == "update_available" then
			local ver_part = ""
			if it.version ~= "" and it.remote_version and it.remote_version ~= "" and it.remote_version ~= it.version then
				ver_part = string.format(" (%s → %s)", it.version, it.remote_version)
			elseif it.remote_commit then
				ver_part = " (" .. short_commit(it.remote_commit) .. ")"
			end
			table.insert(avail, (it.id or it.name) .. ver_part)
		elseif it.status == "upstream_ahead" then
			table.insert(upstream, it.id or it.name)
		end
	end

	if #avail > 0 then
		local summary = table.concat(avail, "、")
		cx:toast(
			"info",
			string.format("发现 %d 个 Tern 插件有新版本", #avail),
			summary .. "，可在「中文设置中心 → 插件更新」中选择更新"
		)
	elseif #upstream > 0 then
		cx:toast(
			"info",
			string.format("%d 个本地开发插件的上游有新提交", #upstream),
			table.concat(upstream, "、") .. "，可在「中文设置中心 → 插件更新」查看"
		)
	end
end

-- 核心异步扫描与更新检查流程
function M.check_updates(cx, opts)
	load_cache_once()
	local force = opts and opts.force == true
	local silent = opts and opts.silent == true
	local on_change = opts and opts.on_change

	if state.checking then
		return false
	end

	if not force then
		if not M.is_auto_check() then
			return false
		end
		local interval_h = M.get_interval_hours()
		if interval_h <= 0 then
			return false
		end
		local last_ts = get_last_check_ts()
		if last_ts > 0 and (now_sec() - last_ts) < interval_h * 3600 then
			return false
		end
	end

	state.checking = true
	state.last_error = nil
	state.check_gen += 1
	local gen = state.check_gen
	if on_change and cx then
		on_change(cx)
	end

	local env = build_proxy_env()
	local function fail_check(msg, ncx)
		if gen ~= state.check_gen then
			return
		end
		state.checking = false
		state.last_error = msg
		if not silent and ncx then
			ncx:toast("error", "检查插件更新失败", msg)
		end
		if on_change and ncx then
			on_change(ncx)
		end
	end

	-- 1. 异步获取插件目录
	local ok_dir = pcall(tern.process.run, { "tern", "plugin", "dir" }, {
		env = env,
		timeout_ms = 8000,
	}, function(res_dir, ncx_dir)
		if gen ~= state.check_gen then
			return
		end
		if not res_dir or res_dir.status ~= 0 then
			fail_check("无法获取 Tern 插件目录（tern plugin dir 失败）", ncx_dir)
			return
		end
		local plugins_dir = trim(res_dir.stdout or "")
		if plugins_dir == "" then
			fail_check("Tern 插件目录为空", ncx_dir)
			return
		end
		state.plugins_dir = plugins_dir

		-- 2. 异步获取已加载插件列表
		local ok_list = pcall(tern.process.run, { "tern", "plugin", "list", "--json" }, {
			env = env,
			timeout_ms = 10000,
		}, function(res_list, ncx_list)
			if gen ~= state.check_gen then
				return
			end
			local loaded = {}
			if res_list and res_list.status == 0 and res_list.stdout and res_list.stdout ~= "" then
				local ok_j, decoded = pcall(tern.json.decode, res_list.stdout)
				if ok_j and type(decoded) == "table" and type(decoded.plugins) == "table" then
					loaded = decoded.plugins
				end
			end

			state.items = discover_plugins(plugins_dir, loaded)
			if on_change and ncx_list then
				on_change(ncx_list)
			end

			-- 3. 逐个异步检查远端状态
			local to_check = {}
			for _, it in ipairs(state.items) do
				if it.kind == "remote" or it.kind == "linked" then
					table.insert(to_check, it)
				end
			end

			if #to_check == 0 then
				state.checking = false
				state.last_check = now_sec()
				pcall(tern.kv.set, KV_LAST_CHECK, state.last_check)
				save_cache()
				if on_change and ncx_list then
					on_change(ncx_list)
				end
				return
			end

			local remaining = #to_check
			local function on_one_done(ncx_one)
				if gen ~= state.check_gen then
					return
				end
				remaining -= 1
				sort_items(state.items)
				if remaining > 0 then
					if on_change and ncx_one then
						on_change(ncx_one)
					end
					return
				end
				state.checking = false
				state.last_check = now_sec()
				pcall(tern.kv.set, KV_LAST_CHECK, state.last_check)
				save_cache()
				if on_change and ncx_one then
					on_change(ncx_one)
				end
				if silent then
					notify_background_updates(ncx_one)
				end
			end

			for _, it in ipairs(to_check) do
				if it.kind == "remote" then
					check_remote_item(it, on_one_done)
				else
					check_linked_item(it, on_one_done)
				end
			end
		end)
		if not ok_list then
			fail_check("无法执行 tern plugin list --json", ncx_dir)
		end
	end)
	if not ok_dir then
		fail_check("无法执行 tern plugin dir", cx)
		return false
	end
	return true
end

function M.maybe_auto_check(cx, on_change)
	M.check_updates(cx, {
		force = false,
		silent = true,
		on_change = on_change,
	})
end

local function find_item(id)
	for _, it in ipairs(state.items) do
		if it.id == id then
			return it
		end
	end
	return nil
end

-- 选择性更新单个远程插件（严格拒绝覆盖 linked/local 插件）
function M.update_plugin(cx, id, on_change, done_cb)
	local item = find_item(id)
	if not item then
		if done_cb then
			done_cb(false, cx)
		end
		return
	end
	if item.kind ~= "remote" or not item.origin_src or item.origin_src == "" then
		cx:toast("error", "禁止覆盖本地插件", (item.name or id) .. " 为本地开发或无远程源插件，已受保护")
		if done_cb then
			done_cb(false, cx)
		end
		return
	end
	if item.updating then
		return
	end

	item.updating = true
	if on_change then
		on_change(cx)
	end

	local env = build_proxy_env()
	local ok = pcall(tern.process.run, {
		"tern",
		"plugin",
		"install",
		item.origin_src,
		"--force",
	}, {
		env = env,
		timeout_ms = 60000,
	}, function(res, ncx)
		item.updating = false
		if res and res.status == 0 then
			set_skipped(id, nil)
			-- 更新后触发重载，确保新版本立刻生效
			pcall(tern.process.run, { "tern", "plugin", "reload" }, {
				env = env,
				timeout_ms = 10000,
			}, function(_, ncx2)
				local c = ncx2 or ncx
				if not done_cb then
					if c then
						c:toast("success", "插件更新成功", (item.name or id) .. " 已更新并重载")
					end
					M.check_updates(c, { force = true, silent = false, on_change = on_change })
				else
					done_cb(true, c)
				end
			end)
		else
			local err_msg = res and trim(res.stderr or res.stdout or "") or "安装进程失败"
			if err_msg == "" then
				err_msg = "退出码 " .. tostring(res and res.status or -1)
			end
			if ncx and not done_cb then
				ncx:toast("error", "更新失败：" .. (item.name or id), err_msg)
			end
			if on_change and ncx then
				on_change(ncx)
			end
			if done_cb then
				done_cb(false, ncx)
			end
		end
	end)
	if not ok then
		item.updating = false
		cx:toast("error", "无法启动更新进程", id)
		if on_change then
			on_change(cx)
		end
		if done_cb then
			done_cb(false, cx)
		end
	end
end

-- 串行更新全部可更新的远程插件（自动跳过 linked / local / skipped）
function M.update_all_plugins(cx, on_change)
	if state.updating_all then
		return
	end
	local targets = M.get_remote_updateable_items()
	if #targets == 0 then
		cx:toast("info", "暂无可自动更新的远程插件")
		return
	end

	state.updating_all = true
	if on_change then
		on_change(cx)
	end

	local idx = 1
	local ok_count = 0
	local fail_count = 0

	local function step(cur_cx)
		if idx > #targets then
			state.updating_all = false
			if cur_cx then
				if fail_count == 0 then
					cur_cx:toast("success", "批量更新完成", string.format("已成功更新 %d 个插件并重载", ok_count))
				else
					cur_cx:toast("info", "批量更新结束", string.format("成功 %d 个，失败 %d 个", ok_count, fail_count))
				end
			end
			M.check_updates(cur_cx, { force = true, silent = false, on_change = on_change })
			return
		end
		local target = targets[idx]
		idx += 1
		M.update_plugin(cur_cx, target.id, on_change, function(success, next_cx)
			if success then
				ok_count += 1
			else
				fail_count += 1
			end
			step(next_cx or cur_cx)
		end)
	end

	step(cx)
end

-- 构建「插件更新」页面视图（复用中文设置中心原生双栏卡片视觉规范）
function M.build_updater_content(cx)
	load_cache_once()
	local ui = tern.ui
	local auto_on = M.is_auto_check()
	local interval_h = M.get_interval_hours()
	local proxy = M.get_proxy()
	local remote_avail = M.get_remote_updateable_items()

	local head_title = "插件更新"
	local head_desc = "自动检测已安装 Tern 插件的新版本，支持按需选择更新，并保护本地开发链接不被覆盖"

	local body_children = {}

	-- 1. 顶部操作工具栏
	local bar_btns = {
		ui.el("button", {
			class = state.checking and "zhcn-val-btn disabled" or "zhcn-btn-primary",
			text = state.checking and "正在检查更新…" or "立即检查更新",
			title = "通过 git ls-remote 实时对比全部已安装插件（不消耗 GitHub API 额度）",
			actions = not state.checking and { click = "upd_check" } or nil,
		}),
	}
	if #remote_avail > 0 then
		table.insert(
			bar_btns,
			ui.el("button", {
				class = state.updating_all and "zhcn-val-btn disabled" or "zhcn-val-btn modified",
				text = state.updating_all
						and "正在批量更新…"
					or string.format("更新全部可更新项 (%d)", #remote_avail),
				title = "依次更新全部可更新的远程插件（自动跳过本地开发链接与已跳过项）",
				actions = not state.updating_all and { click = "upd_all" } or nil,
			})
		)
	end

	local meta_text = "上次检查：" .. format_time_ago(get_last_check_ts())
	if state.last_error then
		meta_text = "上次检查出错：" .. state.last_error
	elseif state.plugins_dir then
		meta_text = meta_text .. " · 共扫描 " .. tostring(#state.items) .. " 个插件"
	end

	table.insert(
		body_children,
		ui.el("div", { class = "zhcn-upd-bar" }, {
			ui.el("div", { class = "zhcn-upd-acts" }, bar_btns),
			ui.el("span", { class = "zhcn-upd-meta", text = meta_text }),
		})
	)

	-- 2. 自动检查与网络代理设置卡片（全行内操作）
	local seg_btns = {}
	for _, opt in ipairs(INTERVAL_OPTIONS) do
		table.insert(
			seg_btns,
			ui.el("button", {
				class = (interval_h == opt.hours) and "zhcn-seg-btn on" or "zhcn-seg-btn",
				text = opt.label,
				actions = { click = "upd_interval:" .. tostring(opt.hours) },
			})
		)
	end

	local proxy_ctl = {
		ui.el("button", {
			class = proxy ~= "" and "zhcn-val-btn modified" or "zhcn-val-btn",
			title = "点击设置 HTTP/HTTPS 代理（如 http://127.0.0.1:7890），留空则走系统环境",
			actions = { click = "upd_proxy" },
		}, {
			ui.el("span", {
				class = "zhcn-val-txt",
				text = proxy ~= "" and proxy or "系统默认（未设置）",
			}),
		}),
	}
	if proxy ~= "" then
		table.insert(
			proxy_ctl,
			ui.el("button", {
				class = "zhcn-reset-btn",
				text = "清除",
				title = "清除自定义代理，恢复系统默认网络",
				actions = { click = "upd_proxy_clear" },
			})
		)
	end

	table.insert(body_children, ui.el("div", { class = "zhcn-sec-label", text = "检查策略与网络" }))
	table.insert(
		body_children,
		ui.el("div", { class = "zhcn-rows" }, {
			ui.el("div", { class = "zhcn-row" }, {
				ui.el("div", { class = "zhcn-lbl" }, {
					ui.el("div", { class = "zhcn-t-line" }, {
						ui.el("span", { class = "zhcn-t", text = "启动时静默检查更新" }),
					}),
					ui.el("div", {
						class = "zhcn-h",
						text = "打开 Tern 5 秒后在后台异步检测更新，仅弹提示通知，绝不未经确认自动覆盖",
					}),
				}),
				ui.el("div", { class = "zhcn-ctl" }, {
					ui.el("button", {
						class = auto_on and "zhcn-sw on" or "zhcn-sw",
						title = auto_on and "已开启自动检查" or "已关闭自动检查",
						actions = { click = "upd_toggle_auto" },
					}, {
						ui.el("span", { class = "zhcn-sw-knob" }),
					}),
				}),
			}),
			ui.el("div", { class = "zhcn-row" }, {
				ui.el("div", { class = "zhcn-lbl" }, {
					ui.el("div", { class = "zhcn-t-line" }, {
						ui.el("span", { class = "zhcn-t", text = "自动检查频率" }),
					}),
					ui.el("div", {
						class = "zhcn-h",
						text = "冷却时间内不会重复发起网络请求；选「仅手动」则只在点击检查按钮时联网",
					}),
				}),
				ui.el("div", { class = "zhcn-ctl" }, {
					ui.el("div", { class = "zhcn-seg" }, seg_btns),
				}),
			}),
			ui.el("div", { class = "zhcn-row" }, {
				ui.el("div", { class = "zhcn-lbl" }, {
					ui.el("div", { class = "zhcn-t-line" }, {
						ui.el("span", { class = "zhcn-t", text = "可选网络代理" }),
					}),
					ui.el("div", {
						class = "zhcn-h",
						text = "执行 git ls-remote 与 tern plugin install 时传入 HTTP_PROXY / HTTPS_PROXY（如 http://127.0.0.1:7890）",
					}),
				}),
				ui.el("div", { class = "zhcn-ctl" }, proxy_ctl),
			}),
		})
	)

	-- 3. 已安装插件列表
	table.insert(body_children, ui.el("div", { class = "zhcn-sec-label", text = "已安装插件" }))

	if #state.items == 0 then
		table.insert(
			body_children,
			ui.el("div", { class = "zhcn-empty" }, {
				ui.el("div", {
					class = "zhcn-empty-t",
					text = state.checking and "正在扫描已安装的 Tern 插件…" or "尚未扫描插件列表",
				}),
				ui.el("div", {
					class = "zhcn-empty-s",
					text = "点击上方「立即检查更新」即可扫描本地已安装及链接的插件并对比远端最新版本。",
				}),
			})
		)
	else
		local rows = {}
		for _, it in ipairs(state.items) do
			local kind_badge_txt, kind_badge_cls
			if it.kind == "remote" then
				kind_badge_txt, kind_badge_cls = "远程插件", "zhcn-badge remote"
			elseif it.kind == "linked" then
				kind_badge_txt, kind_badge_cls = "本地开发", "zhcn-badge linked"
			else
				kind_badge_txt, kind_badge_cls = "无远程源", "zhcn-badge local"
			end

			local st_txt, st_cls
			if it.updating then
				st_txt, st_cls = "更新中…", "zhcn-badge checking"
			elseif it.status == "update_available" then
				st_txt, st_cls = "有新版本", "zhcn-badge avail"
			elseif it.status == "upstream_ahead" then
				st_txt, st_cls = "上游有新提交", "zhcn-badge upstream"
			elseif it.status == "up_to_date" then
				st_txt, st_cls = "已是最新", "zhcn-badge ok"
			elseif it.status == "skipped" then
				st_txt, st_cls = "已跳过", "zhcn-badge muted"
			elseif it.status == "checking" then
				st_txt, st_cls = "检查中…", "zhcn-badge checking"
			elseif it.status == "error" then
				st_txt, st_cls = "检查失败", "zhcn-badge err"
			else
				st_txt, st_cls = "本地插件", "zhcn-badge muted"
			end

			local cur_ver_str = (it.version and it.version ~= "") and ("v" .. it.version) or "未知版本"
			if it.local_commit and it.local_commit ~= "" then
				cur_ver_str ..= " (" .. short_commit(it.local_commit) .. ")"
			end

			local info_parts = { "当前：" .. cur_ver_str }
			if it.status == "update_available" or it.status == "upstream_ahead" or it.status == "skipped" then
				local rem_str = (it.remote_version and it.remote_version ~= "") and ("v" .. it.remote_version) or "新提交"
				if it.remote_commit and it.remote_commit ~= "" then
					rem_str ..= " (" .. short_commit(it.remote_commit) .. ")"
				end
				table.insert(info_parts, "远端：" .. rem_str)
				if it.commit_title and it.commit_title ~= "" then
					local dt = (it.commit_date and it.commit_date ~= "") and (" · " .. it.commit_date) or ""
					table.insert(info_parts, it.commit_title .. dt)
				end
			elseif it.status_detail and it.status_detail ~= "" then
				table.insert(info_parts, it.status_detail)
			end

			local ctl_btns = {}
			if it.kind == "remote" and it.status == "update_available" then
				table.insert(
					ctl_btns,
					ui.el("button", {
						class = it.updating and "zhcn-val-btn disabled" or "zhcn-btn-primary sm",
						text = it.updating and "更新中…" or "更新",
						title = "执行 tern plugin install " .. tostring(it.origin_src) .. " --force 并重载",
						actions = not it.updating and { click = "upd_one:" .. it.id } or nil,
					})
				)
				table.insert(
					ctl_btns,
					ui.el("button", {
						class = "zhcn-reset-btn",
						text = "跳过此版本",
						title = "忽略当前远端版本，直到下次有更新的提交",
						actions = { click = "upd_skip:" .. it.id },
					})
				)
			elseif it.kind == "remote" and it.status == "skipped" then
				table.insert(
					ctl_btns,
					ui.el("button", {
						class = "zhcn-val-btn",
						text = "取消跳过",
						actions = { click = "upd_unskip:" .. it.id },
					})
				)
				table.insert(
					ctl_btns,
					ui.el("button", {
						class = "zhcn-reset-btn",
						text = "仍要更新",
						actions = { click = "upd_one:" .. it.id },
					})
				)
			end

			if it.web_url and it.web_url ~= "" then
				table.insert(
					ctl_btns,
					ui.el("button", {
						class = "zhcn-reset-btn",
						text = "仓库 ↗",
						title = "打开仓库页面：" .. it.web_url,
						actions = { click = "upd_open:" .. it.id },
					})
				)
			end

			table.insert(
				rows,
				ui.el("div", { class = "zhcn-row" }, {
					ui.el("div", { class = "zhcn-lbl" }, {
						ui.el("div", { class = "zhcn-t-line" }, {
							ui.el("span", { class = "zhcn-t", text = it.name or it.id }),
							ui.el("span", { class = "zhcn-key", text = it.id }),
							ui.el("span", { class = kind_badge_cls, text = kind_badge_txt }),
							ui.el("span", { class = st_cls, text = st_txt }),
						}),
						ui.el("div", { class = "zhcn-h", text = table.concat(info_parts, " · ") }),
					}),
					ui.el("div", { class = "zhcn-ctl" }, ctl_btns),
				})
			)
		end
		table.insert(body_children, ui.el("div", { class = "zhcn-rows" }, rows))
	end

	return head_title, head_desc, body_children
end

-- 统一处理 upd_* 事件，返回是否消费
function M.handle_action(act, cx, on_change)
	if act == "upd_check" then
		M.check_updates(cx, { force = true, silent = false, on_change = on_change })
		return true
	elseif act == "upd_all" then
		M.update_all_plugins(cx, on_change)
		return true
	elseif act == "upd_toggle_auto" then
		M.set_auto_check(not M.is_auto_check())
		if on_change then
			on_change(cx)
		end
		return true
	elseif string.sub(act, 1, 13) == "upd_interval:" then
		local h = tonumber(string.sub(act, 14))
		if h ~= nil then
			M.set_interval_hours(h)
			if on_change then
				on_change(cx)
			end
		end
		return true
	elseif act == "upd_proxy" then
		cx:prompt({
			value = M.get_proxy(),
			placeholder = "输入代理地址（例如 http://127.0.0.1:7890），留空则走系统默认",
			action = "保存",
		}):next(function(text, err, ncx)
			if err or text == nil or not ncx then
				return
			end
			M.set_proxy(text)
			local cur = M.get_proxy()
			ncx:toast("info", cur ~= "" and "已保存更新代理" or "已清除自定义代理", cur ~= "" and cur or "恢复使用系统默认网络")
			if on_change then
				on_change(ncx)
			end
		end)
		return true
	elseif act == "upd_proxy_clear" then
		M.set_proxy("")
		cx:toast("info", "已清除自定义代理", "恢复使用系统默认网络")
		if on_change then
			on_change(cx)
		end
		return true
	elseif string.sub(act, 1, 8) == "upd_one:" then
		local id = string.sub(act, 9)
		M.update_plugin(cx, id, on_change)
		return true
	elseif string.sub(act, 1, 9) == "upd_skip:" then
		local id = string.sub(act, 10)
		local it = find_item(id)
		if it then
			local marker = it.remote_commit or it.remote_version or "skipped"
			set_skipped(id, marker)
			it.status = "skipped"
			it.status_detail = "已跳过此版本"
			sort_items(state.items)
			save_cache()
			if on_change then
				on_change(cx)
			end
		end
		return true
	elseif string.sub(act, 1, 11) == "upd_unskip:" then
		local id = string.sub(act, 12)
		local it = find_item(id)
		if it then
			set_skipped(id, nil)
			if it.remote_commit and it.remote_commit ~= it.local_commit then
				it.status = "update_available"
				it.status_detail = "发现新版本，可点击右侧更新"
			end
			sort_items(state.items)
			save_cache()
			if on_change then
				on_change(cx)
			end
		end
		return true
	elseif string.sub(act, 1, 9) == "upd_open:" then
		local id = string.sub(act, 10)
		local it = find_item(id)
		if it and it.web_url and it.web_url ~= "" then
			pcall(function()
				cx:open(it.web_url)
			end)
		end
		return true
	end
	return false
end

return M
