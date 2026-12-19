local target = require("s2t.core.target")
local cmux = require("s2t.output.cmux")
local notify = require("s2t.ui.notify")
local receiver_manager = require("s2t.output.receiver_manager")
local log = require("s2t.util.log")

local M = {}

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

local function parse_line(line)
  if type(line) ~= "string" then
    return nil
  end
  return line:match("^(%S+)\t")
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
    return candidate.short_id
  end
  if type(candidate.surface_id) ~= "string" then
    return "?"
  end
  return candidate.surface_id:gsub("-", ""):lower():sub(1, 8)
end

local function state_badge(candidate)
  local delivery = candidate.delivery_status
  if delivery == "connected" then
    if candidate.visible == false then
      return "隐藏: " .. cmux.hidden_reason_text(candidate.reason or "hidden")
    end
    return "可发送"
  end
  if delivery == "hidden" then
    return "隐藏: " .. cmux.hidden_reason_text(candidate.delivery_reason or candidate.reason or "hidden")
  end
  if delivery == "capability_blocked" then
    return "阻塞: " .. tostring(candidate.delivery_reason or candidate.capability_reason or "capability_blocked")
  end
  if delivery then
    return tostring(candidate.delivery_status_text or delivery)
  end
  if candidate.receiver_status == "connected" then
    return "可发送"
  end
  if candidate.receiver_status then
    return tostring(candidate.receiver_status_text or candidate.receiver_status)
  end
  return nil
end

local function candidate_line(candidate, ctx)
  ctx = ctx or {}
  local agent = candidate.agent or candidate.kind
  if type(agent) ~= "string" or agent == "" or agent == "unknown" then
    agent = "?"
  end
  local identity = agent .. " " .. short_surface_id(candidate)
  if ctx.caller_workspace_id ~= nil and candidate.workspace_id ~= nil
    and candidate.workspace_id ~= ctx.caller_workspace_id then
    identity = tostring(candidate.workspace_title or "?") .. " · " .. identity
  end
  local title = candidate.surface_title
  if type(title) ~= "string" or title == "" then
    title = "terminal"
  end
  local parts = { identity, title }
  local badge = state_badge(candidate)
  if badge then
    parts[#parts + 1] = badge
  end
  if candidate.visible == false and candidate.reason
    and not (badge and badge:find("^隐藏", 1, true)) then
    parts[#parts + 1] = "隐藏: " .. cmux.hidden_reason_text(candidate.reason)
  end
  local bound = ctx.binding and ctx.binding.surface_id == candidate.surface_id
  local prefix = bound and "● " or ""
  return string.format("%s\t%s%s", candidate.surface_id, prefix, table.concat(parts, " · "))
end

local function candidate_preview(candidate)
  local lines = {
    "客户端: " .. tostring(candidate.agent or "unknown"),
    "工作区: " .. tostring(candidate.workspace_title or ""),
    "终端: " .. tostring(candidate.surface_title or ""),
    "短标识: " .. tostring(candidate.short_id or ""),
    "类型: " .. tostring(candidate.agent or "unknown"),
    "会话短标识: " .. session_short(candidate.session_id),
  }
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
  if candidate.visible then
    lines[#lines + 1] = "可见性: 可见"
  else
    lines[#lines + 1] = "可见性: 隐藏（" .. cmux.hidden_reason_text(candidate.reason) .. "）"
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
      lines[#lines + 1] = "下一步: " .. tostring(candidate.delivery_next_step)
    end
  end
  lines[#lines + 1] = "完整 Surface UUID: " .. tostring(candidate.surface_id)
  lines[#lines + 1] = "完整 Workspace UUID: " .. tostring(candidate.workspace_id)
  return table.concat(lines, "\n")
end

function M.show()
  if not cmux.is_enabled() then
    local msg = "cmux integration is disabled (output.cmux.enabled=false)"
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
        local msg = "Failed to read cmux targets: " .. tostring(res.error or "unknown")
        echo_lines({ msg })
        notify.error(msg)
        return
      end
      local candidates = res.candidates or {}
      if #candidates == 0 then
        local msg = "No Claude Code / Pi / OMP cmux targets found"
        echo_lines({ msg })
        notify.warn(msg)
        return
      end
      local by_id = {}
      local lines = {}
      local line_ctx = {
        binding = target.get(origin_tab),
        caller_workspace_id = res.parsed and res.parsed.caller_workspace_id or nil,
      }
      for _, candidate in ipairs(candidates) do
        by_id[candidate.surface_id] = candidate
        lines[#lines + 1] = candidate_line(candidate, line_ctx)
      end
      if #lines == 0 then
        local msg = "No Claude Code / Pi / OMP cmux targets found"
        echo_lines({ msg })
        notify.warn(msg)
        return
      end
      fzf.fzf_exec(lines, {
      prompt = "S2T Target (● 当前绑定)> ",
      fzf_opts = {
        ["--with-nth"] = "2..",
        ["--delimiter"] = "\t",
        ["--no-multi"] = true,
      },
      preview = function(selected)
        local sid = parse_line(selected and selected[1])
        local candidate = sid and by_id[sid]
        if not candidate then
          return "No target"
        end
        return candidate_preview(candidate)
      end,
      actions = {
        ["default"] = function(selected)
          local sid = parse_line(selected and selected[1])
          local candidate = sid and by_id[sid]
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
          if not candidate.visible then
            suffix = string.format(" [隐藏：%s]", cmux.hidden_reason_text(candidate.reason))
          end
          local msg = "Bound cmux target: " .. bound.label .. suffix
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
  local visible = nil
  local hidden_reason = nil
  if refreshed then
    if refreshed.status == "ok" then
      visible = true
    elseif refreshed.status == "hidden" then
      visible = false
      hidden_reason = refreshed.reason
    elseif refreshed.status == "unbound" then
      return { "No cmux target bound for this tab" }
    end
  elseif binding then
    if binding.preview_status == "ok" then
      visible = true
    elseif binding.preview_status == "hidden" then
      visible = false
      hidden_reason = binding.preview_reason
    end
  end
  local merged = vim.deepcopy(binding or {})
  local readiness = receiver_manager.readiness_for_target(inspect or {}, merged)
  local display = receiver_manager.display_readiness(readiness, {
    visible = visible,
    hidden_reason = hidden_reason or (binding and binding.preview_reason),
  })
  local lines = {
    "S2T 目标信息",
    "标签: " .. tostring((refreshed and refreshed.label) or (binding and binding.label) or "-"),
    "客户端: " .. tostring((binding and (binding.agent or binding.kind)) or "unknown"),
    "Surface 短标识: " .. tostring((binding and binding.short_id) or "-"),
    "会话短标识: " .. session_short(binding and binding.session_id),
    "注册代次: " .. tostring((binding and binding.generation) or "-"),
    "可用动作: " .. actions_text(binding and binding.actions, binding and binding.capability_reason),
    "可见性: " .. (visible == true and "可见" or (visible == false and ("隐藏（" .. cmux.hidden_reason_text(hidden_reason or "hidden") .. "）") or "未刷新")),
    "接收状态: " .. tostring(display.status_text) .. " [" .. tostring(display.status) .. "]",
  }
  if display.reason and display.reason ~= "ok" then
    lines[#lines + 1] = "阻断原因: " .. tostring(display.reason)
  end
  lines[#lines + 1] = "下一步: " .. tostring(display.next_step)
  if inspect and inspect.health then
    local h = inspect.health
    lines[#lines + 1] = string.format("Hub: backend=%s protocol=%s port=%s managed=%s draining=%s",
      tostring(h.backend), tostring(h.protocol), tostring(h.port), tostring(h.managed), tostring(h.draining))
  elseif inspect and inspect.next_step then
    lines[#lines + 1] = "服务提示: " .. tostring(inspect.next_step)
  end
  return lines
end

function M.info(tabpage, opts)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  opts = opts or {}
  if not cmux.is_enabled() then
    local msg = "cmux integration is disabled (output.cmux.enabled=false)"
    echo_lines({ msg })
    notify.info(msg)
    return
  end
  local binding = target.get(tabpage)
  if not binding then
    local msg = "No cmux target bound for this tab"
    echo_lines({ msg })
    notify.info(msg)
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
  if not cmux.is_enabled() then
    local msg = "cmux integration is disabled (output.cmux.enabled=false)"
    echo_lines({ msg })
    notify.info(msg)
    return
  end
  local had = target.clear(tabpage)
  local msg
  if had then
    msg = "Cleared cmux target binding for this tab"
  else
    msg = "No cmux target bound for this tab"
  end
  echo_lines({ msg })
  notify.info(msg)
end

return M
