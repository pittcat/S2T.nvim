local target = require("s2t.core.target")
local cmux = require("s2t.output.cmux")
local notify = require("s2t.ui.notify")
local receiver_manager = require("s2t.output.receiver_manager")
local log = require("s2t.util.log")

local M = {}

local info_seq = {}

local function echo_lines(lines)
  if type(lines) == "string" then
    lines = { lines }
  end
  if not lines or #lines == 0 then
    return
  end
  vim.api.nvim_echo({ { table.concat(lines, "\n"), "Normal" } }, true, {})
end

local function has_fzf()
  return pcall(require, "fzf-lua")
end

local function cmux_configured()
  if type(cmux) == "table" and type(cmux.is_enabled) == "function" then
    local ok, enabled = pcall(cmux.is_enabled)
    return ok and enabled == true
  end
  return false
end

--- Explain why no target provider is available, reflecting the actual
--- configuration and the current terminal environment instead of assuming
--- both switches are off.
local function disabled_message(providers)
  providers = type(providers) == "table" and providers or {}
  local runtime = providers.runtime or "none"
  local reasons = {}
  if cmux_configured() then
    if runtime == "tmux" then
      reasons[#reasons + 1] = "cmux targets are hidden inside tmux (output.cmux.enabled=true)"
    end
  else
    reasons[#reasons + 1] = "output.cmux.enabled=false"
  end
  if providers.tmux == true then
    if runtime == "cmux" then
      reasons[#reasons + 1] = "local tmux targets are hidden inside cmux (output.tmux.enabled=true)"
    elseif providers.tmux_local ~= true and providers.tmux_remote ~= true then
      reasons[#reasons + 1] = "no local tmux or SSH hosts available"
    end
  else
    reasons[#reasons + 1] = "output.tmux.enabled=false"
  end
  if #reasons == 0 then
    reasons[1] = "no provider available"
  end
  return "target integration is disabled (" .. table.concat(reasons, "; ") .. ")"
end

local function parse_line(line)
  if type(line) ~= "string" then
    return nil
  end
  -- Stable target keys may contain a localized server start string with
  -- spaces; the tab is the field separator between key and display text.
  return line:match("^([^\t]+)\t")
end

local function normalize_actions(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local out = { fill = false, submit = false }
  for k, v in pairs(raw) do
    if type(k) == "number" and type(v) == "string" then
      if v == "fill" or v == "submit" then
        out[v] = true
      end
    elseif (k == "fill" or k == "submit") and v == true then
      out[k] = true
    end
  end
  return out
end

local function sanitize_text(value)
  if type(value) ~= "string" then
    return ""
  end
  local cleaned = value:gsub("[%c]", " "):gsub("%s+", " ")
  return vim.trim(cleaned)
end

local function candidate_source(candidate)
  if type(candidate) ~= "table" then
    return "cmux"
  end
  if candidate.source == "tmux" or candidate.source == "ssh" then
    return candidate.source
  end
  if type(candidate.location) == "table" and candidate.location.type == "ssh_tty" then
    return "ssh"
  end
  if type(candidate.location) == "table" and candidate.location.type == "tmux" then
    return candidate.host and "ssh" or "tmux"
  end
  return "cmux"
end

local function target_identity_key(target)
  if type(target) ~= "table" then
    return "?"
  end
  local source = candidate_source(target)
  if source == "cmux" then
    return table.concat({
      "cmux", tostring(target.workspace_id or ""), tostring(target.surface_id or ""),
      tostring(target.session_id or ""), tostring(target.agent or target.kind or ""),
      tostring(target.generation or ""),
    }, "|")
  end
  local loc = type(target.location) == "table" and target.location or {}
  if loc.type == "ssh_tty" then
    return table.concat({
      "ssh_tty", tostring(target.host or ""), tostring(loc.location_id or ""),
      tostring(target.session_id or ""), tostring(target.agent or target.kind or ""),
      tostring(target.generation or ""),
    }, "|")
  end
  return table.concat({
    source, tostring(target.host or "local"), tostring(loc.socket or ""),
    tostring(loc.server_pid or ""), tostring(loc.server_start or ""),
    tostring(loc.pane_id or target.pane_id or ""), tostring(target.session_id or ""),
    tostring(target.agent or target.kind or ""), tostring(target.generation or ""),
  }, "|")
end

local function candidate_key(candidate)
  return target_identity_key(candidate)
end

local function host_text(candidate)
  local source = candidate_source(candidate)
  if source == "cmux" then
    return "cmux"
  end
  local host = candidate.host_label or candidate.host
  if type(host) == "string" and host ~= "" then
    return sanitize_text(host)
  end
  return "本机"
end

local function terminal_text(candidate)
  if candidate_source(candidate) == "cmux" then
    local ws = sanitize_text(candidate.workspace_title or "")
    local title = sanitize_text(candidate.surface_title or "terminal")
    if ws ~= "" then
      return ws .. " · " .. title
    end
    return title
  end
  local loc = type(candidate.location) == "table" and candidate.location or {}
  if loc.type == "ssh_tty" then
    local tty = sanitize_text(tostring(loc.tty or candidate.tty or "?"):gsub("^/dev/", ""))
    return "SSH · " .. tty .. "（普通 SSH 终端）"
  end
  local session = sanitize_text(candidate.session_name or candidate.session_title or "?")
  local window = sanitize_text(candidate.window_name or candidate.window_title or "?")
  local pane = sanitize_text(loc.pane_id or candidate.pane_id or "?")
  return string.format("%s:%s.%s", session, window, pane)
end

local function reason_text(reason)
  local map = {
    detached = "已分离",
    window_background = "后台窗口",
    pane_background = "后台窗格",
  }
  return map[reason] or cmux.hidden_reason_text(reason)
end

local function actions_text(actions, capability_reason)
  local norm = normalize_actions(actions)
  if norm then
    local names = {}
    if norm.fill then
      names[#names + 1] = "填入(Ctrl-S)"
    end
    if norm.submit then
      names[#names + 1] = "提交(Enter)"
    end
    if #names > 0 then
      return table.concat(names, ", ")
    end
    return "无（" .. tostring(capability_reason or "no_verified_action") .. "）"
  end
  return "无（未提供动作证据）"
end

local function session_short(value)
  if type(value) ~= "string" or value == "" then
    return "-"
  end
  local compact = value:gsub("[^%w]", "")
  return compact:sub(1, 8)
end

local function short_surface_id(candidate)
  if type(candidate.short_id) == "string" and candidate.short_id ~= "" then
    return sanitize_text(candidate.short_id)
  end
  if type(candidate.surface_id) == "string" and candidate.surface_id ~= "" then
    return candidate.surface_id:gsub("-", ""):lower():sub(1, 8)
  end
  local loc = type(candidate.location) == "table" and candidate.location or {}
  if type(loc.pane_id) == "string" and loc.pane_id ~= "" then
    return loc.pane_id
  end
  return "?"
end

local function state_badge(candidate, bound)
  local function connected_badge()
    -- tmux delivers to background/detached panes; only cmux treats
    -- invisibility as blocking, so the row can keep its ready badge and the
    -- caller appends the background marker separately.
    if candidate.visible == false and candidate_source(candidate) == "cmux" then
      return "隐藏: " .. reason_text(candidate.reason or "hidden")
    end
    -- Receiver readiness is not the same as this tab's binding: an unbound
    -- candidate stays selectable but must not claim it is already sendable.
    return bound and "可发送" or "可绑定"
  end
  local delivery = candidate.delivery_status
  if delivery == "connected" then
    return connected_badge()
  end
  if delivery == "hidden" then
    return "隐藏: " .. reason_text(candidate.delivery_reason or candidate.reason or "hidden")
  end
  if delivery == "capability_blocked" then
    return "阻塞: " .. tostring(candidate.delivery_reason or candidate.capability_reason or "capability_blocked")
  end
  if delivery then
    return tostring(candidate.delivery_status_text or delivery)
  end
  if candidate.receiver_status == "connected" then
    return connected_badge()
  end
  if candidate.receiver_status then
    return tostring(candidate.receiver_status_text or candidate.receiver_status)
  end
  return nil
end

local function short_path(path, max_len)
  local value = sanitize_text(path or "")
  if value == "" then
    return ""
  end
  local home = type(vim.env.HOME) == "string" and vim.env.HOME or ""
  if home ~= "" then
    if value == home then
      value = "~"
    elseif value:sub(1, #home + 1) == home .. "/" then
      value = "~" .. value:sub(#home + 1)
    end
  end
  max_len = max_len or 44
  if #value > max_len then
    value = "…" .. value:sub(-(max_len - 1))
  end
  return value
end

local function candidate_line(candidate, ctx)
  ctx = ctx or {}
  local agent = sanitize_text(candidate.agent or candidate.kind or "")
  if agent == "" or agent == "unknown" then
    agent = "?"
  end
  local source = candidate_source(candidate)
  local host = host_text(candidate)
  local short = short_surface_id(candidate)
  local cwd_short = short_path(candidate.cwd or "")
  local bound = false
  if ctx.binding then
    if ctx.binding_key then
      bound = ctx.binding_key == candidate_key(candidate)
    else
      bound = ctx.binding.surface_id ~= nil and ctx.binding.surface_id == candidate.surface_id
    end
  end
  local badge = state_badge(candidate, bound)
  local parts
  if ctx.narrow then
    -- Narrow windows prioritize host and short id over long titles.
    parts = { host, agent, short }
    if cwd_short ~= "" then
      parts[#parts + 1] = short_path(candidate.cwd or "", 24)
    end
    if badge then
      parts[#parts + 1] = sanitize_text(badge)
    end
  else
    local label
    local label_has_agent = false
    if source == "cmux" then
      label = sanitize_text(candidate.label or "")
      if label == "" then
        label = sanitize_text(cmux.format_label(candidate))
      end
    elseif type(candidate.location) == "table" and candidate.location.type == "ssh_tty" then
      local loc = candidate.location
      local tty = sanitize_text(tostring(loc.tty or candidate.tty or "?"):gsub("^/dev/", ""))
      local agent_name = ({ claude = "Claude", pi = "Pi", omp = "OMP" })[candidate.agent or ""]
        or agent
      label = string.format("%s · SSH · %s · %s · %s",
        host, tty, agent_name, session_short(candidate.session_id))
      label_has_agent = true
    else
      local session = sanitize_text(candidate.session_name or candidate.session_title or "?")
      local window = sanitize_text(candidate.window_name or candidate.window_title or "?")
      label = string.format("%s · %s · %s · %s", host, session, window, short)
    end
    if label == "" then
      label = "terminal"
    end
    parts = { label }
    if agent ~= "?" and not label_has_agent then
      parts[#parts + 1] = agent
    end
    if cwd_short ~= "" and not label:find(cwd_short, 1, true) then
      parts[#parts + 1] = cwd_short
    end
    if badge then
      parts[#parts + 1] = sanitize_text(badge)
    end
  end
  if candidate.out_of_scope then
    parts[#parts + 1] = "范围外（当前绑定）"
  end
  if candidate.visible == false and candidate.reason
    and not (badge and (badge:find("隐藏", 1, true) or badge:find("后台", 1, true))) then
    parts[#parts + 1] = "后台: " .. reason_text(candidate.reason)
  end
  local prefix = bound and "● " or ""
  return string.format("%s\t%s%s", candidate_key(candidate), prefix,
    table.concat(parts, " · "))
end

local function candidate_preview(candidate, bound)
  local source = candidate_source(candidate)
  local loc = type(candidate.location) == "table" and candidate.location or {}
  local tty_loc = loc.type == "ssh_tty"
  local lines = {
    "主机: " .. host_text(candidate),
    "来源: " .. source,
    "终端类型: " .. (tty_loc and "普通 SSH 终端（ssh_tty）" or source == "cmux" and "cmux 终端" or "tmux 窗格"),
    "终端位置: " .. terminal_text(candidate),
    "工作目录: " .. (sanitize_text(candidate.cwd or "") ~= "" and sanitize_text(candidate.cwd) or "-"),
    "客户端: " .. (sanitize_text(candidate.agent or "") ~= "" and sanitize_text(candidate.agent) or "unknown"),
  }
  if tty_loc then
    lines[#lines + 1] = "TTY: " .. sanitize_text(tostring(loc.tty or candidate.tty or "?"))
    if type(loc.location_id) == "string" and loc.location_id ~= "" then
      lines[#lines + 1] = "位置标识: " .. sanitize_text(loc.location_id)
    end
  elseif source == "cmux" then
    lines[#lines + 1] = "工作区: " .. sanitize_text(candidate.workspace_title or "")
    lines[#lines + 1] = "终端: " .. sanitize_text(candidate.surface_title or "")
  else
    local loc = type(candidate.location) == "table" and candidate.location or {}
    local tmux_session = sanitize_text(candidate.session_name or candidate.session_title or "")
    local tmux_window = sanitize_text(candidate.window_name or candidate.window_title or "")
    if tmux_session ~= "" then
      lines[#lines + 1] = "tmux 会话: " .. tmux_session
    end
    if tmux_window ~= "" then
      lines[#lines + 1] = "tmux 窗口: " .. tmux_window
    end
    if type(loc.pane_id) == "string" and loc.pane_id ~= "" then
      lines[#lines + 1] = "tmux 窗格: " .. sanitize_text(loc.pane_id)
    end
  end
  lines[#lines + 1] = "短标识: " .. short_surface_id(candidate)
  lines[#lines + 1] = "类型: " .. sanitize_text(candidate.agent or "unknown")
  lines[#lines + 1] = "会话短标识: " .. session_short(candidate.session_id)
  if candidate.session_id then
    lines[#lines + 1] = "会话标识: " .. tostring(candidate.session_id)
  end
  if candidate.generation ~= nil then
    lines[#lines + 1] = "注册代次: " .. tostring(candidate.generation)
  end
  if candidate.session_status then
    lines[#lines + 1] = "会话状态: " .. tostring(candidate.session_status)
  end
  if candidate.receiver_status == "connected" or candidate.actions ~= nil then
    lines[#lines + 1] = "可用动作: " .. actions_text(candidate.actions, candidate.capability_reason)
  end
  if candidate.capability_reason then
    lines[#lines + 1] = "动作阻塞原因: " .. tostring(candidate.capability_reason)
  end
  if tty_loc then
    lines[#lines + 1] = "预览方式: 元数据（普通 SSH 无屏幕预览，不代表会话丢失）"
  elseif candidate.visible then
    lines[#lines + 1] = "可见性: 可见"
  elseif source == "cmux" then
    lines[#lines + 1] = "可见性: 隐藏（" .. cmux.hidden_reason_text(candidate.reason) .. "）"
  else
    lines[#lines + 1] = "可见性: 后台（" .. reason_text(candidate.reason or "detached") .. "）"
  end
  if candidate.delivery_status then
    lines[#lines + 1] = "接收状态: " .. tostring(candidate.delivery_status_text or candidate.delivery_status)
      .. " [" .. tostring(candidate.delivery_status) .. "]"
    if candidate.receiver_status and candidate.receiver_status ~= candidate.delivery_status then
      lines[#lines + 1] = "会话接收状态: "
        .. tostring(candidate.receiver_status_text or candidate.receiver_status)
        .. " [" .. tostring(candidate.receiver_status) .. "]"
    end
    if candidate.delivery_reason and candidate.delivery_reason ~= "ok" then
      lines[#lines + 1] = "阻断原因: " .. tostring(candidate.delivery_reason)
    end
    if candidate.delivery_next_step then
      if candidate.delivery_status == "connected" and not bound then
        lines[#lines + 1] = "下一步: 按 Enter 绑定此目标（绑定后可 Ctrl+S 填入 / Enter 提交）"
      else
        lines[#lines + 1] = "下一步: " .. tostring(candidate.delivery_next_step)
      end
    end
  end
  if type(candidate.surface_id) == "string" and candidate.surface_id ~= "" then
    lines[#lines + 1] = "完整 Surface UUID: " .. sanitize_text(candidate.surface_id)
  end
  if type(candidate.workspace_id) == "string" and candidate.workspace_id ~= "" then
    lines[#lines + 1] = "完整 Workspace UUID: " .. sanitize_text(candidate.workspace_id)
  end
  return table.concat(lines, "\n")
end

function M.show()
  local providers = target.providers()
  if not providers.any then
    local msg = disabled_message(providers)
    echo_lines({ msg })
    notify.info(msg)
    return
  end
  if not has_fzf() then
    local msg = "fzf-lua not installed"
    echo_lines({ msg })
    notify.error(msg)
    return
  end
  local fzf = require("fzf-lua")
  local origin_tab = vim.api.nvim_get_current_tabpage()

  local function open_target_list()
    target.list_candidates({ tabpage = origin_tab }, function(res)
      if not res.ok then
        local msg = "Failed to read targets: " .. tostring(res.error or "unknown")
        echo_lines({ msg })
        notify.error(msg)
        return
      end
      local candidates = res.candidates or {}
      local hidden_scope = tonumber(res.scope_hidden_count) or 0
      local function no_targets_message()
        if hidden_scope > 0 then
          return string.format(
            "当前工作区/目录没有可用的 Claude Code / Pi / OMP 目标（另有 %d 个范围外目标已隐藏；设置 output.target_scope = \"all\" 可显示全部）",
            hidden_scope)
        end
        return "No Claude Code / Pi / OMP targets found"
      end
      if #candidates == 0 then
        local msg = no_targets_message()
        echo_lines({ msg })
        notify.warn(msg)
        return
      end
      local by_id = {}
      local lines = {}
      local binding = target.get(origin_tab)
      local line_ctx = {
        binding = binding,
        binding_key = binding and target_identity_key(binding) or nil,
        caller_workspace_id = res.parsed and res.parsed.caller_workspace_id or nil,
        narrow = vim.o.columns < 100,
      }
      for _, candidate in ipairs(candidates) do
        local key = candidate_key(candidate)
        by_id[key] = candidate
        lines[#lines + 1] = candidate_line(candidate, line_ctx)
      end
      if #lines == 0 then
        local msg = no_targets_message()
        echo_lines({ msg })
        notify.warn(msg)
        return
      end
      local fzf_opts = {
        ["--with-nth"] = "2..",
        ["--delimiter"] = "\t",
        ["--no-multi"] = true,
        ["--preview-window"] = "down:50%",
      }
      if hidden_scope > 0 then
        fzf_opts["--header"] = string.format(
          "已隐藏 %d 个范围外目标（仅显示当前 workspace / 同目录；output.target_scope = \"all\" 显示全部）",
          hidden_scope)
      end
      fzf.fzf_exec(lines, {
      prompt = "S2T Target (● 当前绑定)> ",
      fzf_opts = fzf_opts,
      preview = function(selected)
        local key = parse_line(selected and selected[1])
        local candidate = key and by_id[key]
        if not candidate then
          return "No target"
        end
        local bound = line_ctx.binding_key ~= nil and line_ctx.binding_key == key
        return candidate_preview(candidate, bound)
      end,
      actions = {
        ["default"] = function(selected)
          local key = parse_line(selected and selected[1])
          local candidate = key and by_id[key]
          if not candidate then
            return
          end
          if candidate.receiver_status and candidate.receiver_status ~= "connected" then
            local msg = string.format(
              "接收端不可用，已阻止误发：%s（%s）。下一步：%s",
              tostring(candidate.delivery_status_text or candidate.receiver_status_text or candidate.receiver_status),
              tostring(candidate.delivery_reason or candidate.receiver_reason or candidate.receiver_status),
              tostring(candidate.delivery_next_step or candidate.receiver_next_step or "-")
            )
            echo_lines({ msg })
            notify.error(msg)
            return
          end
          local action_names = actions_text(candidate.actions, candidate.capability_reason)
          local action_norm = normalize_actions(candidate.actions)
          if action_norm and not action_norm.fill and not action_norm.submit then
            local msg = string.format(
              "接收端动作已禁用：%s。阻塞原因：%s。下一步：%s",
              action_names,
              tostring(candidate.capability_reason or candidate.receiver_reason or "-"),
              tostring(candidate.receiver_next_step or "-")
            )
            echo_lines({ msg })
            notify.error(msg)
            return
          end
          local bound, err = target.bind(origin_tab, candidate)
          if not bound then
            local msg = "Failed to bind target: " .. tostring(err or "invalid_target")
            echo_lines({ msg })
            notify.error(msg)
            return
          end
          local suffix = ""
          if candidate_source(candidate) == "cmux" then
            if not candidate.visible then
              suffix = string.format(" [隐藏：%s]", cmux.hidden_reason_text(candidate.reason))
            end
          elseif not candidate.visible then
            suffix = string.format(" [后台：%s]", reason_text(candidate.reason or "detached"))
          end
          local prefix = candidate_source(candidate) == "cmux" and "Bound cmux target: " or "Bound target: "
          local msg = prefix .. sanitize_text(bound.label) .. suffix
          echo_lines({ msg })
          notify.info(msg)
          end,
        },
      })
    end)
  end

  -- On-demand first-use start: :S2TTarget is the user's "check targets" entry, so inspect
  -- the receiver only after attempting to start/verify the shared hub once. Diagnostics
  -- (:S2TDoctor/:S2TTargetInfo) remain read-only.
  local function refresh_claude_async()
    local ok_ci, claude_install = pcall(require, "s2t.core.claude_install")
    if not ok_ci or not claude_install or type(claude_install.auto_refresh) ~= "function" then
      return
    end
    pcall(claude_install.auto_refresh, {}, function(res)
      if type(res) ~= "table" then
        return
      end
      if res.updated then
        local msg = string.format(
          "已自动刷新 Claude 接收插件（%s → %s）；请重启已有 Claude 会话后生效",
          tostring(res.from_version or "?"), tostring(res.to_version or "?")
        )
        echo_lines({ msg })
        notify.info(msg)
      elseif res.ok == false then
        notify.warn("Claude 接收插件自动刷新失败：" .. tostring(res.error or "unknown_error"))
      end
    end)
  end

  if not providers.local_hub then
    open_target_list()
    return
  end

  receiver_manager.ensure_ready({}, function(ready)
    if not ready or not ready.ok then
      local code = tostring((ready and ready.error) or "hub_unavailable")
      local reason = tostring((ready and ready.reason) or code)
      local msg = string.format(
        "S2T 接收端未就绪：%s（%s）。下一步：%s",
        tostring(receiver_manager.status_text(code)),
        reason,
        tostring((ready and ready.message) or receiver_manager.next_step(code))
      )
      echo_lines({ msg })
      notify.warn(msg)
    end

    local function after_agent_refresh()
      open_target_list()
      refresh_claude_async()
    end

    local ok_ae, agent_extensions = pcall(require, "s2t.core.agent_extensions")
    if ok_ae and agent_extensions and type(agent_extensions.auto_refresh) == "function" then
      local ok_call, err = pcall(agent_extensions.auto_refresh, {}, function(res)
        if type(res) == "table" then
          if type(res.updated) == "table" and #res.updated > 0 then
            local names = {}
            for _, item in ipairs(res.updated) do
              names[#names + 1] = tostring(item.label or item.agent)
            end
            local msg = "已自动刷新接收扩展：" .. table.concat(names, "、")
              .. "；请重启对应客户端会话后生效"
            echo_lines({ msg })
            notify.info(msg)
          elseif type(res.results) == "table" then
            for _, item in ipairs(res.results) do
              if type(item) == "table" and item.error then
                notify.warn(string.format("%s 接收扩展自动刷新失败：%s",
                  tostring(item.agent), tostring(item.error)))
              end
            end
          end
        end
        after_agent_refresh()
      end)
      if not ok_call then
        log.debug("Target", "agent extension auto refresh failed", { error = tostring(err) })
        after_agent_refresh()
      end
    else
      after_agent_refresh()
    end
  end)
end

local function info_report(binding, refreshed, inspect)
  local source = candidate_source(binding)
  local visible = nil
  local background_reason = nil
  if refreshed then
    if refreshed.status == "ok" then
      if source == "cmux" then
        visible = true
      else
        visible = refreshed.visible == true
        if not visible then
          background_reason = refreshed.reason or "detached"
        end
      end
    elseif refreshed.status == "hidden" then
      visible = false
      background_reason = refreshed.reason
    elseif refreshed.status == "unbound" then
      return { "No target bound for this tab" }
    end
  elseif binding then
    if binding.preview_status == "ok" then
      if source == "cmux" then
        visible = true
      else
        visible = binding.visible ~= false
        if not visible then
          background_reason = binding.preview_reason
        end
      end
    elseif binding.preview_status == "hidden" then
      visible = false
      background_reason = binding.preview_reason
    end
  end
  local merged = vim.deepcopy(binding or {})
  local readiness = receiver_manager.readiness_for_target(inspect or {}, merged)
  local display
  if source == "cmux" or readiness.status ~= "connected" then
    display = receiver_manager.display_readiness(readiness, {
      visible = source == "cmux" and visible or true,
      hidden_reason = background_reason or (binding and binding.preview_reason),
    })
  else
    display = {
      status = readiness.status,
      status_text = receiver_manager.status_text(readiness.status),
      reason = readiness.reason or "ok",
      next_step = readiness.next_step or "可发送 Ctrl+S 填入 / Enter 提交",
      receiver_status = readiness.status,
      receiver_ready = readiness.receiver_ready == true,
      actions = readiness.actions,
      generation = readiness.generation,
      capability_reason = readiness.capability_reason,
    }
  end
  local visibility_line
  if visible == true then
    visibility_line = "可见"
  elseif visible == false then
    if source == "cmux" then
      visibility_line = "隐藏（" .. cmux.hidden_reason_text(background_reason or "hidden") .. "）"
    else
      visibility_line = "后台（" .. reason_text(background_reason or "detached") .. "）"
    end
  else
    visibility_line = "未刷新"
  end
  local host = host_text(binding or {})
  local client = sanitize_text((binding and (binding.agent or binding.kind)) or "unknown")
  local lines = {
    "S2T 目标信息",
    "标签: " .. sanitize_text((refreshed and refreshed.label) or (binding and binding.label) or "-"),
    "主机: " .. host,
    "来源: " .. source,
    "终端位置: " .. terminal_text(binding or {}),
    "客户端: " .. client,
    "Surface 短标识: " .. short_surface_id(binding or {}),
    "会话短标识: " .. session_short(binding and binding.session_id),
    "注册代次: " .. tostring((binding and binding.generation) or "-"),
    "可用动作: " .. actions_text(binding and binding.actions, binding and binding.capability_reason),
    "可见性: " .. visibility_line,
    "接收状态: " .. tostring(display.status_text) .. " [" .. tostring(display.status) .. "]",
  }
  if display.reason and display.reason ~= "ok" then
    lines[#lines + 1] = "阻断原因: " .. sanitize_text(tostring(display.reason))
  end
  lines[#lines + 1] = "下一步: " .. sanitize_text(tostring(display.next_step))
  if inspect and inspect.health then
    local h = inspect.health
    lines[#lines + 1] = string.format("Hub: backend=%s protocol=%s port=%s managed=%s draining=%s",
      tostring(h.backend), tostring(h.protocol), tostring(h.port), tostring(h.managed), tostring(h.draining))
  elseif inspect and inspect.next_step then
    lines[#lines + 1] = "服务提示: " .. sanitize_text(tostring(inspect.next_step))
  end
  return lines
end

local SSH_INFO_STATUS_TEXT = {
  ok = "已连接（远端 Hub 已核验）",
  backgrounded = "后台暂停（目标仍在，输入框暂不在前台）",
  offline = "离线 / 未连接",
  unregistered = "未注册",
  identity_stale = "身份过期 / 已替换",
  target_missing = "目标已消失",
  capability_blocked = "版本或能力不支持",
  upgrade_required = "远端组件版本过旧",
  error = "状态查询失败",
}

local function ssh_info_report(info, fallback_binding)
  info = type(info) == "table" and info or {}
  if info.stale == true or info.reason == "stale_refresh" or info.status == "stale" then
    return {
      "S2T 目标信息",
      "标签: " .. sanitize_text((fallback_binding and fallback_binding.label) or info.label or "-"),
      "状态: 绑定已变化或已有更新查询，本次远端状态结果已过期，请重新执行 :S2TTargetInfo",
    }
  end
  if info.bound == false or info.status == "unbound" then
    return { "No target bound for this tab" }
  end
  local binding = info.binding or fallback_binding or {}
  local status = tostring(info.status or "unknown")
  local tty_loc = type(binding.location) == "table" and binding.location.type == "ssh_tty"
  local status_text = SSH_INFO_STATUS_TEXT[status] or tostring(status)
  local actions_line
  if status == "offline" then
    actions_line = "未知（远端 Hub 离线或不可达）"
  elseif type(info.actions) == "table" then
    actions_line = actions_text(info.actions, info.capability_reason)
  else
    actions_line = "未知（本次查询未返回动作）"
  end
  local lines = {
    "S2T 目标信息",
    "标签: " .. sanitize_text(info.label or binding.label or "-"),
    "主机: " .. host_text(binding),
    "来源: " .. tostring(candidate_source(binding)),
    "终端类型: " .. (tty_loc and "普通 SSH 终端（ssh_tty）" or "tmux 窗格"),
    "终端位置: " .. terminal_text(binding),
    "客户端: " .. sanitize_text(binding.agent or binding.kind or "unknown"),
  }
  if tty_loc then
    if type(binding.location) == "table" and binding.location.location_id then
      lines[#lines + 1] = "位置标识: " .. sanitize_text(binding.location.location_id)
    end
  else
    lines[#lines + 1] = "Pane: " .. tostring(binding.pane_id or binding.location and binding.location.pane_id or "-")
  end
  lines[#lines + 1] = "会话短标识: " .. session_short(binding.session_id)
  lines[#lines + 1] = "注册代次: " .. tostring(info.generation or binding.generation or "-")
  if info.observed_generation ~= nil
    and tostring(info.observed_generation) ~= tostring(info.generation or binding.generation) then
    lines[#lines + 1] = "远端当前代次: " .. tostring(info.observed_generation)
  end
  lines[#lines + 1] = "可用动作: " .. actions_line
  if tty_loc then
    lines[#lines + 1] = "预览方式: 元数据（普通 SSH 无屏幕预览，不代表会话丢失）"
    if info.foreground == false then
      lines[#lines + 1] = "前台状态: 当前不在前台（投递已暂停，切回前台后恢复）"
    end
  else
    lines[#lines + 1] = "可见性: " .. (info.visible == true and "可见" or "后台或未确认")
  end
  lines[#lines + 1] = "接收状态: " .. status_text .. " [" .. status .. "]"
  if info.reason and info.reason ~= "ok" then
    local text = cmux.hidden_reason_text(info.reason)
    lines[#lines + 1] = "阻断原因: " .. sanitize_text(text)
  end
  local next_step = info.next_step
  if (next_step == nil or next_step == "") and info.capability_reason then
    next_step = cmux.hidden_reason_text(info.capability_reason)
  end
  if next_step ~= nil and next_step ~= "" then
    lines[#lines + 1] = "下一步: " .. sanitize_text(tostring(next_step))
  elseif status == "ok" then
    lines[#lines + 1] = "下一步: 可发送 Ctrl+S 填入 / Enter 提交"
  end
  if type(info.hub) == "table" and info.hub_online ~= false then
    lines[#lines + 1] = string.format("远端 Hub: backend=%s version=%s",
      tostring(info.hub.backend or "-"), tostring(info.hub.version or "-"))
  end
  return lines
end

M.ssh_info_report = ssh_info_report

function M.info(tabpage, opts)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  opts = opts or {}
  local providers = target.providers()
  if not providers.any then
    local msg = disabled_message(providers)
    echo_lines({ msg })
    notify.info(msg)
    return
  end
  local binding = target.get(tabpage)
  if not binding then
    local msg = "No target bound for this tab"
    echo_lines({ msg })
    notify.info(msg)
    return
  end
  if candidate_source(binding) == "ssh" then
    info_seq[tabpage] = (info_seq[tabpage] or 0) + 1
    local my_seq = info_seq[tabpage]
    local bound_version = binding.version
    local function handle_ssh(info)
      if info_seq[tabpage] ~= my_seq or (info and info.stale == true)
        or (info and info.reason == "stale_refresh") then
        return
      end
      local current = target.get(tabpage)
      if not current or current.version ~= bound_version then
        return
      end
      local lines = ssh_info_report(info, binding)
      echo_lines(lines)
      pcall(notify.info, table.concat(lines, " | "))
    end
    if opts.ssh_status ~= nil then
      if type(opts.ssh_status) == "function" then
        opts.ssh_status(handle_ssh)
      else
        vim.schedule(function() handle_ssh(opts.ssh_status) end)
      end
      return
    end
    if opts.no_refresh then
      handle_ssh({
        bound = true, status = binding.preview_status or "unknown",
        binding = binding, label = binding.label,
        actions = binding.actions, generation = binding.generation,
        capability_reason = binding.capability_reason,
        reason = binding.preview_reason or "no_refresh",
        metadata_only = type(binding.location) == "table" and binding.location.type == "ssh_tty",
      })
      return
    end
    target.refresh(tabpage, opts.refresh_opts or {}, handle_ssh)
    return
  end
  local function with_receiver(refreshed)
    local function handle(inspect)
      local lines = info_report(binding, refreshed, inspect)
      echo_lines(lines)
      pcall(notify.info, table.concat(lines, " | "))
    end
    if opts.receiver_inspect ~= nil then
      if type(opts.receiver_inspect) == "function" then
        opts.receiver_inspect(handle)
      else
        vim.schedule(function()
          handle(opts.receiver_inspect)
        end)
      end
      return
    end
    receiver_manager.inspect({
      timeout_ms = opts.probe_timeout_ms,
      status_timeout_ms = opts.status_timeout_ms,
    }, handle)
  end
  if opts.no_refresh then
    with_receiver(nil)
  else
    target.refresh(tabpage, opts.refresh_opts or {}, function(info)
      with_receiver(info)
    end)
  end
end

function M.clear(tabpage)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  local providers = target.providers()
  if not providers.any then
    local msg = disabled_message(providers)
    echo_lines({ msg })
    notify.info(msg)
    return
  end
  local existing = target.get(tabpage)
  local source = candidate_source(existing or {})
  local had = target.clear(tabpage)
  local msg
  if had then
    msg = source == "cmux" and "Cleared cmux target binding for this tab"
      or "Cleared target binding for this tab"
  else
    msg = "No target bound for this tab"
  end
  echo_lines({ msg })
  notify.info(msg)
end

return M
