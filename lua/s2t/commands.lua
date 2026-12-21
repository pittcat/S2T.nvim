local log = require("s2t.util.log")

local M = {}

local registered = false

local function echo_visible(lines)
  if type(lines) == "string" then
    lines = { lines }
  end
  if type(lines) ~= "table" or #lines == 0 then
    return
  end
  vim.api.nvim_echo({ { table.concat(lines, "\n"), "Normal" } }, true, {})
end

local function sanitize_line(value)
  return vim.trim(tostring(value or ""):gsub("[%c]", " "):gsub("%s+", " "))
end

local function configured_hosts()
  local ok, target_mod = pcall(require, "s2t.core.target")
  if not ok or type(target_mod.tmux_hosts) ~= "function" then
    return {}
  end
  return target_mod.tmux_hosts()
end

local function remote_host_complete(arg_lead)
  local out = {}
  for _, host in ipairs(configured_hosts()) do
    if host.ssh:sub(1, #arg_lead) == arg_lead then
      out[#out + 1] = host.ssh
    end
  end
  return out
end

local function format_remote_result(op, res)
  local host = sanitize_line(res and (res.host_alias or res.ssh or "") or "")
  if not res or res.ok ~= true then
    local code = sanitize_line(res and (res.code or res.error) or "unknown_error")
    local err = sanitize_line(res and res.error or "")
    local msg = string.format("S2T 远端%s失败（%s）：%s", op, host ~= "" and host or "?", code)
    if err ~= "" and err ~= code then
      msg = msg .. " — " .. err
    end
    if res and res.rolled_back then
      msg = msg .. "；已恢复上一版本"
    end
    return { msg }
  end
  if op == "doctor" then
    local sys = res.system or {}
    local inst = res.installed or {}
    local lines = {
      "S2T 远端诊断（只读）：" .. (host ~= "" and host or sanitize_line(res.host or "?")),
      string.format("系统: %s/%s Python=%s tmux=%s",
        sanitize_line(sys.platform or "?"), sanitize_line(sys.machine or "?"),
        sanitize_line(sys.python or "?"), sanitize_line(sys.tmux or "未检测到")),
      string.format("接收端安装: %s 模板=%s 扩展=%s 包摘要=%s",
        inst.installed and "已安装" or "未安装", sanitize_line(inst.template_version or "-"),
        sanitize_line(inst.extension_version or "-"), sanitize_line(inst.package_digest or "-")),
      string.format("文件与权限: 私有=%s helper=%s hub_binary=%s",
        inst.files_private and "是" or "否",
        inst.helper_present and "存在" or "缺失",
        inst.hub_binary_present and "存在" or "缺失"),
      string.format("Hub: 状态文件=%s 健康=%s 后端=%s 能力=%s",
        inst.hub_state_present and "存在" or "缺失",
        inst.hub_healthy and "可达" or "未运行",
        sanitize_line(inst.hub_backend or "-"),
        sanitize_line(type(inst.hub_capabilities) == "table" and table.concat(inst.hub_capabilities, ",") or "无")),
      string.format("客户端: Claude插件=%s Pi扩展=%s OMP扩展=%s 需重启=%s",
        inst.claude_plugin and "已安装" or "未安装",
        inst.pi_extension and "已安装" or "未安装",
        inst.omp_extension and "已安装" or "未安装",
        res.restart_required and "是" or "否"),
    }
    return lines
  end
  if op == "uninstall" then
    if res.uninstalled == false then
      return { string.format("S2T 远端卸载：%s 未安装", host ~= "" and host or "?") }
    end
    local lines = {
      string.format("S2T 远端卸载完成：%s", host ~= "" and host or "?"),
      string.format("状态保留=%s 凭据保留=%s Hub已停止=%s",
        res.state_preserved and "是" or "否",
        res.credentials_preserved and "是" or "否",
        res.hub_shutdown and "是" or "否"),
    }
    if type(res.warnings) == "table" and #res.warnings > 0 then
      lines[#lines + 1] = "警告: " .. sanitize_line(table.concat(res.warnings, ","))
    end
    return lines
  end
  local label = op == "install" and "安装" or "更新"
  local lines = {
    string.format("S2T 远端%s成功：%s", label, host ~= "" and host or "?"),
    string.format("模板=%s 扩展=%s 平台=%s/%s 包摘要=%s",
      sanitize_line(res.template_version or "-"), sanitize_line(res.extension_version or "-"),
      sanitize_line(res.platform or "-"), sanitize_line(res.arch or "-"),
      sanitize_line(res.package_digest or "-")),
    string.format("凭据复用=%s 需重启客户端会话=%s",
      res.secrets_preserved and "是" or "否", res.restart_required and "是" or "否"),
  }
  if res.updated_from and res.updated_from ~= "" then
    lines[#lines + 1] = "更新自: " .. sanitize_line(res.updated_from)
  end
  return lines
end

local function split_command_args(raw)
  local args = {}
  local current = {}
  local quote = nil
  local escaped = false
  for i = 1, #(raw or "") do
    local ch = raw:sub(i, i)
    if escaped then
      table.insert(current, ch)
      escaped = false
    elseif ch == "\\" then
      escaped = true
    elseif quote then
      if ch == quote then
        quote = nil
      else
        table.insert(current, ch)
      end
    elseif ch == "'" or ch == '"' then
      quote = ch
    elseif ch:match("%s") then
      if #current > 0 then
        table.insert(args, table.concat(current))
        current = {}
      end
    else
      table.insert(current, ch)
    end
  end
  if #current > 0 then
    table.insert(args, table.concat(current))
  end
  return args
end

local function clean_value(value)
  if value == nil or value == vim.NIL then
    return ""
  end
  return sanitize_line(value)
end

local function format_rule_line(rule)
  return string.format("- %s  [%s] rev=%s  %s -> %s",
    clean_value(rule.id), clean_value(rule.state), clean_value(rule.revision),
    clean_value(rule.source), clean_value(rule.target))
end

local function format_feedback(feedback)
  if type(feedback) ~= "table" then
    return "-"
  end
  return string.format("kept=%s reverted=%s competing=%s unknown=%s",
    clean_value(feedback.kept), clean_value(feedback.reverted),
    clean_value(feedback.competing), clean_value(feedback.unknown))
end

local function format_policy(policy)
  if type(policy) ~= "table" then
    return "policy=?"
  end
  local text = string.format("mode=%s version=%s",
    clean_value(policy.mode), clean_value(policy.version))
  if policy.auto_confirmed_version ~= nil and policy.auto_confirmed_version ~= vim.NIL then
    text = text .. " auto_confirmed=" .. clean_value(policy.auto_confirmed_version)
  end
  return text
end

local function format_memory_result(action, argv, res)
  res = res or {}
  if action == "list" or action == "review" then
    if type(res.groups) == "table" then
      local groups = res.groups
      if #groups == 0 then
        return { "S2T memory: 没有待审分组" }
      end
      local lines = { string.format("S2T memory 待审分组 (%d)：", #groups) }
      for _, group in ipairs(groups) do
        lines[#lines + 1] = string.format("- %s%s  票=%s 出现=%s 天数=%s",
          clean_value(group.target), group.risk and " [风险]" or "",
          clean_value(group.total_votes), clean_value(group.total_occurrences),
          clean_value(group.max_days))
        for _, alias in ipairs(type(group.aliases) == "table" and group.aliases or {}) do
          local reasons = type(alias.risk_reasons) == "table" and #alias.risk_reasons > 0
            and table.concat(alias.risk_reasons, ",") or ""
          local suffix = reasons ~= "" and (" 风险=" .. sanitize_line(reasons)) or ""
          lines[#lines + 1] = string.format("  · %s  [%s] rev=%s id=%s%s",
            clean_value(alias.source), clean_value(alias.state), clean_value(alias.revision),
            clean_value(alias.id), suffix)
        end
      end
      return lines
    end
    local rules = type(res.rules) == "table" and res.rules or {}
    if #rules == 0 then
      return { "S2T memory: 没有规则" }
    end
    local lines = { string.format("S2T memory (%d)：", #rules) }
    for _, rule in ipairs(rules) do
      lines[#lines + 1] = format_rule_line(rule)
    end
    return lines
  end
  if action == "init" then
    local text = string.format("S2T memory 已就绪：schema=%s generation=%s",
      clean_value(res.schema_version), clean_value(res.db_generation))
    if res.policy_version ~= nil and res.policy_version ~= vim.NIL then
      text = text .. " policy_version=" .. clean_value(res.policy_version)
    end
    return { text }
  end
  if action == "export" then
    return { string.format("S2T memory 已导出 %s 条规则到 %s",
      clean_value(res.rules), clean_value(res.path)) }
  end
  if action == "export-hotwords" then
    return { string.format("S2T memory 已导出 %s 个热词到 %s",
      clean_value(res.terms), clean_value(res.path)) }
  end
  if action == "import" then
    local duplicates = type(res.duplicates) == "table" and #res.duplicates or 0
    local conflicts = type(res.conflicts) == "table" and #res.conflicts or 0
    return { string.format("S2T memory 导入%s：可导入=%s 已导入=%s 重复=%d 冲突=%d",
      res.applied and "已应用（待审）" or "预览",
      clean_value(res.to_import), clean_value(res.imported), duplicates, conflicts) }
  end
  if action == "clear" then
    return { "S2T memory 已清空，库代次=" .. clean_value(res.db_generation) }
  end
  if action == "cleanup" then
    return { string.format(
      "S2T memory 清理完成：未审规则=%s 证据=%s 观察=%s 竞争=%s 反馈=%s 去重记录=%s",
      clean_value(res.removed_pending), clean_value(res.removed_evidence),
      clean_value(res.removed_observations), clean_value(res.removed_competitions),
      clean_value(res.removed_feedback), clean_value(res.removed_commits)) }
  end
  if action == "approve-batch" then
    local approved = type(res.approved) == "table" and res.approved or {}
    if #approved == 0 then
      return { "S2T memory: 没有批准任何规则" }
    end
    local lines = { string.format("S2T memory 已批准 %d 条规则：", #approved) }
    for _, rule in ipairs(approved) do
      lines[#lines + 1] = format_rule_line(rule)
    end
    return lines
  end
  if action == "policy" then
    local lines = { "S2T memory policy：" .. format_policy(res.policy) }
    if type(res.demoted) == "number" and res.demoted > 0 then
      lines[#lines + 1] = string.format("退回 pending 的自动规则=%d", res.demoted)
    end
    if res.notice ~= nil and res.notice ~= vim.NIL then
      lines[#lines + 1] = "提示：" .. clean_value(res.notice)
    end
    return lines
  end
  if action == "stats" then
    local window = type(res.window) == "table" and res.window or {}
    local rules = type(res.rules) == "table" and res.rules or {}
    local observations = type(res.observations) == "table" and res.observations or {}
    return {
      string.format("S2T memory 统计（窗口 %s 天）：%s",
        clean_value(window.days), format_policy(res.policy)),
      string.format("录音=%s 观察票=%s 出现=%s 词对=%s",
        clean_value(res.recordings), clean_value(observations.votes),
        clean_value(observations.occurrences), clean_value(observations.pairs)),
      "反馈：" .. format_feedback(res.feedback),
      string.format("规则：pending=%s active=%s paused=%s rejected=%s disabled=%s",
        clean_value(rules.pending), clean_value(rules.active), clean_value(rules.paused),
        clean_value(rules.rejected), clean_value(rules.disabled)),
    }
  end
  if action == "evaluate" then
    local window = type(res.window) == "table" and res.window or {}
    local lines = {
      string.format("S2T memory 评估（窗口 %s 天）：%s 录音=%s",
        clean_value(window.days), format_policy(res.active_policy), clean_value(res.recordings)),
      "反馈：" .. format_feedback(res.feedback),
    }
    for _, strategy in ipairs(type(res.strategies) == "table" and res.strategies or {}) do
      lines[#lines + 1] = string.format(
        "- %s%s: decided=%s consistent=%s conflict=%s unknown=%s coverage=%s qualified=%s",
        clean_value(strategy.strategy), strategy.active and " *" or "",
        clean_value(strategy.decided), clean_value(strategy.consistent),
        clean_value(strategy.conflict), clean_value(strategy.unknown),
        clean_value(strategy.coverage), strategy.has_qualified_category and "yes" or "no")
    end
    return lines
  end
  if action == "observations" then
    local window = type(res.window) == "table" and res.window or {}
    local items = type(res.observations) == "table" and res.observations or {}
    if #items == 0 then
      return { string.format("S2T memory 观察（窗口 %s 天）：无记录", clean_value(window.days)) }
    end
    local lines = {
      string.format("S2T memory 观察（窗口 %s 天，显示词形=%s）：",
        clean_value(window.days), res.show_words and "是" or "否"),
    }
    for _, item in ipairs(items) do
      local label = ""
      if item.source ~= nil and item.source ~= vim.NIL
        and item.target ~= nil and item.target ~= vim.NIL then
        label = string.format("%s -> %s ", clean_value(item.source), clean_value(item.target))
      end
      lines[#lines + 1] = string.format("- %s%s [%s] votes=%s occurrences=%s days=%s",
        label, clean_value(item.category), clean_value(item.state),
        clean_value(item.votes), clean_value(item.occurrences), clean_value(item.days))
    end
    return lines
  end
  if action == "explain" then
    local lines = {
      string.format("S2T memory 解释：%s status=%s %s",
        clean_value(res.source), clean_value(res.status), format_policy(res.policy)),
    }
    if type(res.reasons) == "table" and #res.reasons > 0 then
      lines[#lines + 1] = "原因：" .. sanitize_line(table.concat(res.reasons, ","))
    end
    for _, pair in ipairs(type(res.pairs) == "table" and res.pairs or {}) do
      local rule = type(pair.rule) == "table" and pair.rule or {}
      local rule_text = ""
      if next(rule) ~= nil then
        rule_text = string.format(" rule=%s[%s] rev=%s",
          clean_value(rule.id), clean_value(rule.state), clean_value(rule.revision))
      end
      lines[#lines + 1] = string.format("- -> %s [%s] votes=%s occurrences=%s days=%s%s",
        clean_value(pair.target), clean_value(pair.category),
        clean_value(pair.votes), clean_value(pair.occurrences), clean_value(pair.days), rule_text)
    end
    if type(res.competing_targets) == "table" and #res.competing_targets > 0 then
      lines[#lines + 1] = "竞争目标：" .. sanitize_line(table.concat(res.competing_targets, ","))
    end
    return lines
  end
  if res.rule then
    if action == "confirm" then
      return { "S2T memory 已确认 " .. format_rule_line(res.rule) }
    end
    return { string.format("S2T memory: %s -> %s [%s] rev=%s",
      clean_value(res.rule.source), clean_value(res.rule.target),
      clean_value(res.rule.state), clean_value(res.rule.revision)) }
  end
  return { "S2T memory: " .. sanitize_line(action) .. " ok" }
end

local function parse_approve_batch_args(argv)
  local items = {}
  local confirm_conflict = false
  for i = 2, #argv do
    local token = argv[i]
    if token == "--confirm-conflict" then
      confirm_conflict = true
    elseif token:sub(1, 2) == "--" then
      return nil, "不支持的参数：" .. token
    else
      local id, revision_text = token:match("^(.+)@(%d+)$")
      local revision = tonumber(revision_text)
      if not id or id == "" or not revision or revision < 1 then
        return nil, "approve-batch 需要 ID@revision，例如 r-1@2"
      end
      items[#items + 1] = { id = id, expected_revision = revision }
    end
  end
  if #items == 0 then
    return nil, "approve-batch 需要至少一个 ID@revision"
  end
  return { items = items, confirm_conflict = confirm_conflict }, nil
end

local function parse_confirm_args(argv)
  local action = argv[2]
  if action ~= "add" and action ~= "approve" then
    return nil, nil, "confirm 需要 add 或 approve 动作"
  end
  local payload = { v = 1, action = action }
  local related = {}
  local yes = false
  local confirm_conflict = false
  local state = nil
  local function need_value(index, flag)
    local value = argv[index + 1]
    if value == nil then
      return nil, flag .. " 需要值"
    end
    return value, nil
  end
  local i = 3
  while i <= #argv do
    local token = argv[i]
    if token == "--yes" then
      yes = true
    elseif token == "--confirm-conflict" then
      confirm_conflict = true
    elseif token == "--db-generation" or token == "--generation" then
      local value, err = need_value(i, token)
      if not value then return nil, nil, err end
      payload.db_generation = value
      i = i + 1
    elseif token == "--source" then
      local value, err = need_value(i, token)
      if not value then return nil, nil, err end
      payload.source = value
      i = i + 1
    elseif token == "--target" then
      local value, err = need_value(i, token)
      if not value then return nil, nil, err end
      payload.target = value
      i = i + 1
    elseif token == "--state" then
      local value, err = need_value(i, token)
      if not value then return nil, nil, err end
      state = value
      i = i + 1
    elseif token == "--rule-id" then
      local value, err = need_value(i, token)
      if not value then return nil, nil, err end
      payload.rule_id = value
      i = i + 1
    elseif token == "--expected-revision" then
      local value, err = need_value(i, token)
      if not value then return nil, nil, err end
      if not value:match("^%d+$") or tonumber(value) < 1 then
        return nil, nil, "--expected-revision 需要正整数"
      end
      payload.expected_revision = tonumber(value)
      i = i + 1
    elseif token == "--expected-source" then
      local value, err = need_value(i, token)
      if not value then return nil, nil, err end
      payload.expected_source = value
      i = i + 1
    elseif token == "--expected-target" then
      local value, err = need_value(i, token)
      if not value then return nil, nil, err end
      payload.expected_target = value
      i = i + 1
    elseif token == "--related" then
      local value, err = need_value(i, token)
      if not value then return nil, nil, err end
      local id, revision_text = value:match("^(.+)@(%d+)$")
      if not id or id == "" or not revision_text or tonumber(revision_text) < 1 then
        return nil, nil, "--related 需要 ID@revision"
      end
      related[#related + 1] = { id = id, revision = tonumber(revision_text) }
      i = i + 1
    else
      return nil, nil, "不支持的参数：" .. token
    end
    i = i + 1
  end
  if type(payload.db_generation) ~= "string" or payload.db_generation == "" then
    return nil, nil, "confirm 需要 --db-generation"
  end
  if confirm_conflict then
    payload.confirm_conflict = true
  end
  if #related > 0 then
    payload.related_rules = related
  end
  if action == "add" then
    if type(payload.source) ~= "string" or payload.source == ""
      or type(payload.target) ~= "string" or payload.target == "" then
      return nil, nil, "confirm add 需要 --source 与 --target"
    end
    state = state or "active"
    if state ~= "active" and state ~= "pending" then
      return nil, nil, "confirm add 的 --state 只能是 active 或 pending"
    end
    payload.state = state
    if payload.rule_id or payload.expected_revision or payload.expected_source or payload.expected_target then
      return nil, nil, "confirm add 不接受 approve 专用参数"
    end
  else
    if state ~= nil then
      return nil, nil, "confirm approve 不接受 --state"
    end
    if type(payload.rule_id) ~= "string" or payload.rule_id == ""
      or type(payload.expected_revision) ~= "number"
      or type(payload.expected_source) ~= "string" or payload.expected_source == ""
      or type(payload.expected_target) ~= "string" or payload.expected_target == "" then
      return nil, nil, "confirm approve 需要 --rule-id、--expected-revision、--expected-source 与 --expected-target"
    end
    if payload.source or payload.target then
      return nil, nil, "confirm approve 不接受 --source/--target"
    end
  end
  local summary
  if action == "add" then
    summary = string.format("确认添加规则：%s -> %s（state=%s，代次=%s）？",
      sanitize_line(payload.source), sanitize_line(payload.target),
      payload.state, sanitize_line(payload.db_generation))
  else
    summary = string.format("确认批准规则 %s（expected revision=%d，代次=%s）？",
      sanitize_line(payload.rule_id), payload.expected_revision,
      sanitize_line(payload.db_generation))
  end
  summary = summary .. " 代次/revision 不匹配或冲突将整笔回滚且零写入。"
  return payload, { yes = yes, summary = summary }, nil
end

local DICTIONARY_VALUE_FLAGS = {
  ["input"] = true,
  ["format"] = true,
  ["name"] = true,
  ["scope"] = true,
  ["project-id"] = true,
  ["source"] = true,
  ["license"] = true,
  ["source-type"] = true,
  ["preview-token"] = true,
  ["expected-revision"] = true,
  ["to-version"] = true,
  ["target"] = true,
  ["version"] = true,
}

local DICTIONARY_BOOL_FLAGS = {
  ["apply"] = true,
  ["yes"] = true,
}

local DICTIONARY_REQUIRED = {
  ["import"] = { "input", "format", "name", "scope" },
  ["list"] = { "scope" },
  ["show"] = { "name", "scope" },
  ["enable"] = { "name", "scope", "expected-revision" },
  ["disable"] = { "name", "scope", "expected-revision" },
  ["rollback"] = { "name", "scope", "expected-revision" },
  ["delete"] = { "name", "scope", "expected-revision" },
  ["allow-export"] = { "name", "scope", "expected-revision", "target" },
  ["revoke-export"] = { "name", "scope", "expected-revision", "target" },
}

local function parse_dictionary_args(argv)
  local sub = argv[2]
  if type(sub) ~= "string" or DICTIONARY_REQUIRED[sub] == nil then
    return nil, "dictionary 子命令须为 import|list|show|enable|disable|rollback|delete|allow-export|revoke-export"
  end
  local flags = {}
  local i = 3
  while i <= #argv do
    local token = argv[i]
    if token:sub(1, 2) == "--" then
      local key = token:sub(3)
      if DICTIONARY_BOOL_FLAGS[key] then
        flags[key] = true
        i = i + 1
      elseif DICTIONARY_VALUE_FLAGS[key] then
        local value = argv[i + 1]
        if value == nil or value:sub(1, 2) == "--" then
          return nil, "--" .. key .. " 需要值"
        end
        flags[key] = value
        i = i + 2
      else
        return nil, "dictionary 不支持的参数：" .. token
      end
    else
      return nil, "dictionary 不支持的参数：" .. token
    end
  end
  for _, key in ipairs(DICTIONARY_REQUIRED[sub]) do
    if flags[key] == nil or flags[key] == "" then
      return nil, "dictionary " .. sub .. " 需要 --" .. key
    end
  end
  if sub == "import" and flags["format"] == "txt"
    and (flags["source"] == nil or flags["license"] == nil) then
    return nil, "dictionary import --format txt 需要 --source 与 --license"
  end
  if flags["scope"] ~= nil and flags["scope"] ~= "personal" and flags["scope"] ~= "project" then
    return nil, "--scope 只能是 personal 或 project"
  end
  if flags["scope"] == "project" and flags["project-id"] == nil then
    return nil, "项目词库需要 --project-id"
  end
  for _, key in ipairs({ "expected-revision", "to-version", "version" }) do
    local value = flags[key]
    if value ~= nil and (not tostring(value):match("^%d+$") or tonumber(value) < 1) then
      return nil, "--" .. key .. " 需要正整数"
    end
  end
  return { sub = sub, flags = flags }, nil
end

local function format_dictionary_result(parsed, res)
  local sub = parsed.sub
  res = res or {}
  if sub == "list" then
    local dicts = type(res.dictionaries) == "table" and res.dictionaries or {}
    if #dicts == 0 then
      return { "S2T memory 词库：没有词库" }
    end
    local lines = { string.format("S2T memory 词库 (%d)：", #dicts) }
    for _, dict in ipairs(dicts) do
      lines[#lines + 1] = string.format("- %s [%s] rev=%s 当前=v%s 最新=v%s 启用=%s 词=%s 别名=%s",
        clean_value(dict.name), clean_value(dict.scope), clean_value(dict.revision),
        clean_value(dict.current_version), clean_value(dict.latest_version),
        dict.enabled and "是" or "否", clean_value(dict.terms), clean_value(dict.aliases))
    end
    return lines
  end
  if sub == "show" then
    local dict = type(res.dictionary) == "table" and res.dictionary or {}
    local version = type(res.version) == "table" and res.version or {}
    local lines = {
      string.format("S2T memory 词库 %s [%s] rev=%s version=%s%s 启用=%s",
        clean_value(dict.name), clean_value(dict.scope), clean_value(dict.revision),
        clean_value(res.version ~= nil and (version.version or dict.current_version) or nil),
        res.current and "（当前）" or "", dict.enabled and "是" or "否"),
      string.format("来源=%s 许可=%s 索引=%s",
        clean_value(version.source), clean_value(version.license),
        clean_value(version.index_capabilities ~= nil
          and table.concat(type(version.index_capabilities) == "table" and version.index_capabilities or {}, ",")
          or nil)),
    }
    local terms = type(res.terms) == "table" and res.terms or {}
    for _, term in ipairs(terms) do
      local aliases = type(term.aliases) == "table" and table.concat(term.aliases, ",") or ""
      lines[#lines + 1] = string.format("- %s%s [%s]",
        clean_value(term.target), aliases ~= "" and ("（" .. sanitize_line(aliases) .. "）") or "",
        clean_value(term.source_type))
    end
    local grants = type(res.export_grants) == "table" and #res.export_grants or 0
    lines[#lines + 1] = string.format("导出授权=%d", grants)
    return lines
  end
  if sub == "import" then
    if res.applied then
      return { string.format("S2T memory 词库已应用：%s [%s] v=%s rev=%s 启用=%s 变化=%s 词=%s 别名=%s",
        clean_value(res.name), clean_value(res.scope), clean_value(res.version),
        clean_value(res.revision), res.enabled and "是" or "否",
        clean_value(res.changed), clean_value(res.terms), clean_value(res.aliases)) }
    end
    local invalid = type(res.invalid) == "table" and #res.invalid or 0
    local duplicates = type(res.duplicates) == "table" and #res.duplicates or 0
    local conflicts = type(res.conflicts) == "table" and #res.conflicts or 0
    local lines = {
      string.format("S2T memory 词库预览：%s [%s] 总计=%s 有效=%s 无效=%d 重复=%d 冲突=%d",
        clean_value(res.name), clean_value(res.scope), clean_value(res.total),
        clean_value(res.valid), invalid, duplicates, conflicts),
      string.format("新增=%s 移除=%s 不变=%s",
        clean_value(res.pending_add), clean_value(res.pending_remove),
        clean_value(res.unchanged)),
    }
    if type(res.preview_token) == "string" and res.preview_token ~= "" then
      lines[#lines + 1] = "应用：:S2TMemory dictionary import ... --apply --preview-token " .. res.preview_token
    end
    return lines
  end
  -- enable/disable/rollback/delete/allow-export/revoke-export
  local parts = {
    string.format("S2T memory 词库 %s：%s [%s]", parsed.sub,
      clean_value(res.name), clean_value(res.scope)),
  }
  if res.revision ~= nil and res.revision ~= vim.NIL then
    parts[#parts + 1] = "rev=" .. clean_value(res.revision)
  end
  if res.version ~= nil and res.version ~= vim.NIL then
    parts[#parts + 1] = "v=" .. clean_value(res.version)
  end
  if res.enabled ~= nil and res.enabled ~= vim.NIL then
    parts[#parts + 1] = "启用=" .. (res.enabled and "是" or "否")
  end
  if res.current_version ~= nil and res.current_version ~= vim.NIL then
    parts[#parts + 1] = "当前=v" .. clean_value(res.current_version)
  end
  if res.target ~= nil and res.target ~= vim.NIL then
    parts[#parts + 1] = "target=" .. clean_value(res.target)
  end
  if res.removed ~= nil and res.removed ~= vim.NIL then
    parts[#parts + 1] = "已删除=" .. (res.removed and "是" or "否")
  end
  return { table.concat(parts, " ") }
end

local function run_memory_command(raw)
  local argv = split_command_args(raw or "")
  local action = argv[1]
  if not action or action == "help" or action == "--help" then
    echo_visible({
      "S2TMemory init|list [--state S]|review [--group-by-term]",
      "S2TMemory policy [--mode legacy|shadow|auto] [--confirm-version V]",
      "S2TMemory approve ID [--confirm-conflict] [--expected-revision N]",
      "S2TMemory approve-batch ID@revision ... [--confirm-conflict]",
      "S2TMemory reject ID|disable ID|delete ID|clear （交互确认）",
      "S2TMemory confirm add --db-generation G --source S --target T [--state active|pending] [--confirm-conflict] [--related ID@REV] [--yes]",
      "S2TMemory confirm approve --db-generation G --rule-id ID --expected-revision N --expected-source S --expected-target T [--confirm-conflict] [--related ID@REV] [--yes]",
      "S2TMemory add --source S --target T [--state pending|active]",
      "S2TMemory edit ID [--source S] [--target T]",
      "S2TMemory export --output PATH|export-hotwords --output PATH",
      "S2TMemory import --input PATH [--apply]|cleanup",
      "S2TMemory dictionary import --input FILE --format txt|json --name NAME --scope personal|project [--project-id ID] [--source S --license L] [--apply --preview-token T]",
      "S2TMemory dictionary list --scope S [--project-id ID]",
      "S2TMemory dictionary show --name N --scope S [--project-id ID] [--version N]",
      "S2TMemory dictionary enable|disable --name N --scope S --expected-revision R [--project-id ID]",
      "S2TMemory dictionary rollback --name N --scope S --expected-revision R [--to-version V] [--project-id ID]",
      "S2TMemory dictionary delete --name N --scope S --expected-revision R [--project-id ID] (--yes 或交互确认)",
      "S2TMemory dictionary allow-export|revoke-export --name N --scope S --expected-revision R --target T [--project-id ID] [--version N]",
      "S2TMemory stats|evaluate|observations list|explain --source WORD",
    })
    return
  end
  if action == "stats" or action == "evaluate" or action == "observations" or action == "explain" then
    local cfg = require("s2t.config").get()
    local client = require("s2t.memory.client")
    if type(client.command) ~= "function" then
      echo_visible("S2T memory 失败：cli_unavailable")
      return
    end
    client.command(cfg.memory or {}, argv, function(ok, err, res)
      if not ok then
        echo_visible("S2T memory 失败：" .. sanitize_line(err and err.code or "unknown_error"))
        return
      end
      echo_visible(format_memory_result(action, argv, res))
    end)
    return
  end
  if action == "dictionary" then
    local parsed, dict_err = parse_dictionary_args(argv)
    if not parsed then
      echo_visible("S2T memory 失败：invalid_request — " .. sanitize_line(dict_err))
      return
    end
    if parsed.sub == "delete" and not vim.tbl_contains(argv, "--yes") then
      local name = ""
      for i, token in ipairs(argv) do
        if token == "--name" then
          name = sanitize_line(argv[i + 1] or "")
        end
      end
      if vim.fn.confirm("删除词库 " .. name .. " 及其全部版本与索引，不可恢复。继续？",
        "&Yes\n&No", 2) ~= 1 then
        echo_visible("S2T memory: 已取消")
        return
      end
      argv[#argv + 1] = "--yes"
    end
    local cfg = require("s2t.config").get()
    local client = require("s2t.memory.client")
    client.memory(cfg.memory or {}, argv, function(ok, err, res)
      if not ok then
        echo_visible("S2T memory 失败：" .. sanitize_line(err and err.code or "unknown_error"))
        return
      end
      echo_visible(format_dictionary_result(parsed, res))
    end)
    return
  end
  if action == "confirm" then
    local payload, opts, err = parse_confirm_args(argv)
    if not payload then
      echo_visible("S2T memory 失败：invalid_request — " .. sanitize_line(err))
      return
    end
    if not opts.yes then
      if vim.fn.confirm(opts.summary, "&Yes\n&No", 2) ~= 1 then
        echo_visible("S2T memory: 已取消")
        return
      end
    end
    local cfg = require("s2t.config").get()
    local client = require("s2t.memory.client")
    if type(client.confirm) ~= "function" then
      echo_visible("S2T memory 失败：cli_unavailable")
      return
    end
    client.confirm(cfg.memory or {}, payload, function(ok, confirm_err, res)
      if not ok then
        echo_visible("S2T memory 失败：" .. sanitize_line(confirm_err and confirm_err.code or "unknown_error"))
        return
      end
      echo_visible(format_memory_result("confirm", argv, res))
    end)
    return
  end
  if (action == "delete" or action == "clear") and not vim.tbl_contains(argv, "--yes") then
    local message
    if action == "delete" then
      message = "删除规则 " .. sanitize_line(argv[2] or "") .. " 及其关联证据，不可恢复。继续？"
    else
      message = "清空全部规则、证据和去重记录，并更换库代次，不可恢复。继续？"
    end
    if vim.fn.confirm(message, "&Yes\n&No", 2) ~= 1 then
      echo_visible("S2T memory: 已取消")
      return
    end
    argv[#argv + 1] = "--yes"
  end
  local payload = nil
  if action == "approve-batch" then
    local parsed, err = parse_approve_batch_args(argv)
    if not parsed then
      echo_visible("S2T memory 失败：invalid_request — " .. sanitize_line(err))
      return
    end
    payload = {
      v = 1,
      confirm_conflict = parsed.confirm_conflict,
      items = parsed.items,
    }
    argv = { "approve-batch" }
    if parsed.confirm_conflict then
      argv[#argv + 1] = "--confirm-conflict"
    end
  end
  local cfg = require("s2t.config").get()
  local client = require("s2t.memory.client")
  local function handle(ok, err, res)
    if not ok then
      echo_visible("S2T memory 失败：" .. sanitize_line(err and err.code or "unknown_error"))
      return
    end
    echo_visible(format_memory_result(action, argv, res))
  end
  if payload ~= nil then
    client.memory(cfg.memory or {}, argv, payload, handle)
  else
    client.memory(cfg.memory or {}, argv, handle)
  end
end

local function complete_memory(arg_lead)
  local items = {
    "init", "list", "review", "policy", "approve", "approve-batch", "confirm",
    "reject", "disable", "delete", "clear", "add", "edit", "export",
    "export-hotwords", "import", "dictionary", "cleanup", "stats", "evaluate", "observations",
    "explain",
  }
  local out = {}
  for _, item in ipairs(items) do
    if item:sub(1, #arg_lead) == arg_lead then
      out[#out + 1] = item
    end
  end
  return out
end

local function make_remote_command(op)
  return function(args)
    local ssh = require("s2t.output.ssh")
    local function run_for(host)
      if not host then
        return
      end
      echo_visible({ string.format("S2T 正在执行远端%s：%s ...", op, sanitize_line(host.alias)) })
      ssh.remote_operation(op, host.ssh, {}, function(res)
        echo_visible(format_remote_result(op, res))
        local ok_n, notify = pcall(require, "s2t.ui.notify")
        if ok_n and type(notify) == "table" then
          local first = format_remote_result(op, res)[1]
          if res and res.ok == true then
            pcall(notify.info, first)
          else
            pcall(notify.error, first)
          end
        end
      end)
    end
    local wanted = vim.trim((args and args.args) or "")
    if wanted ~= "" then
      local found = nil
      for _, host in ipairs(configured_hosts()) do
        if host.ssh == wanted or host.alias == wanted then
          found = host
          break
        end
      end
      if not found then
        echo_visible({ "S2T 远端主机未配置： " .. sanitize_line(wanted) })
        return
      end
      run_for(found)
      return
    end
    ssh.select_host(function(host, err)
      if not host then
        if err == "no_remote_hosts" then
          echo_visible({ "S2T 未配置 SSH 主机（output.tmux.hosts）" })
        elseif err == "canceled" then
          echo_visible({ "S2T 已取消" })
        else
          echo_visible({ "S2T 主机选择失败： " .. tostring(err or "unknown") })
        end
        return
      end
      run_for(host)
    end)
  end
end

function M.register()
  if registered then
    return
  end
  registered = true

  vim.api.nvim_create_user_command("S2TRecord", function()
    require("s2t.core.orchestrator").toggle_record()
  end, { desc = "S2T: start/stop recording and transcribe" })

  vim.api.nvim_create_user_command("S2TTranscribeLast", function()
    require("s2t.core.orchestrator").transcribe_last()
  end, { desc = "S2T: transcribe last audio file" })

  vim.api.nvim_create_user_command("S2TCancel", function()
    require("s2t.core.orchestrator").cancel()
  end, { desc = "S2T: cancel recording/transcribing" })

  vim.api.nvim_create_user_command("S2THistory", function()
    require("s2t.ui.fzf").show_history()
  end, { desc = "S2T: show transcription history" })

  vim.api.nvim_create_user_command("S2TPolish", function(opts)
    local explicit_range = nil
    if opts and opts.range == 2 and opts.line1 and opts.line2 then
      local bufnr = vim.api.nvim_get_current_buf()
      local vm = vim.fn.visualmode()
      local lt, gt = vim.fn.getpos("'<"), vim.fn.getpos("'>")
      local line2_text = vim.api.nvim_buf_get_lines(bufnr, opts.line2 - 1, opts.line2, false)[1] or ""
      if vm == "V" or lt[2] == 0 or gt[2] == 0 then
        explicit_range = {
          bufnr = bufnr,
          start_row = opts.line1 - 1,
          start_col = 0,
          end_row = opts.line2 - 1,
          end_col = #line2_text,
        }
      else
        local end_row = math.max(0, (gt[2] or opts.line2) - 1)
        local end_line = vim.api.nvim_buf_get_lines(bufnr, end_row, end_row + 1, false)[1] or ""
        local end_col = math.min(tonumber(gt[3]) or #end_line, #end_line)
        explicit_range = {
          bufnr = bufnr,
          start_row = math.max(0, (lt[2] or opts.line1) - 1),
          start_col = math.max(0, (lt[3] or 1) - 1),
          end_row = end_row,
          end_col = end_col,
        }
      end
    end
    require("s2t.core.orchestrator").polish_interactive(explicit_range)
  end, { range = true, desc = "S2T: polish/transform text via DeepSeek" })

  vim.api.nvim_create_user_command("S2TLogs", function()
    require("s2t.ui.fzf").view_logs()
  end, { desc = "S2T: view logs" })

  vim.api.nvim_create_user_command("S2TConfig", function()
    require("s2t.ui.config").open()
  end, { desc = "S2T: configure credentials and settings" })

  vim.api.nvim_create_user_command("S2TTarget", function()
    require("s2t.ui.fzf.targets").show()
  end, { desc = "S2T: bind a Claude Code/Pi/OMP cmux target for this tab" })

  vim.api.nvim_create_user_command("S2TTargetInfo", function()
    require("s2t.ui.fzf.targets").info()
  end, { desc = "S2T: show cmux target binding for this tab" })

  vim.api.nvim_create_user_command("S2TTargetClear", function()
    require("s2t.ui.fzf.targets").clear()
  end, { desc = "S2T: clear cmux target binding for this tab" })

  vim.api.nvim_create_user_command("S2TDoctor", function()
    require("s2t.core.doctor").show()
  end, { desc = "S2T: read-only receiver/cmux diagnostics" })

  vim.api.nvim_create_user_command("S2TMemory", function(opts)
    run_memory_command(opts and opts.args or "")
  end, {
    nargs = "*",
    complete = complete_memory,
    desc = "S2T: manage local personal terminology memory",
  })

  vim.api.nvim_create_user_command("S2TClaudeInstall", function()
    require("s2t.core.claude_install").install()
  end, { desc = "S2T: one-time user-scope Claude receiver plugin install" })

  vim.api.nvim_create_user_command("S2TClaudeUpdate", function()
    require("s2t.core.claude_install").update()
  end, { desc = "S2T: refresh installed Claude receiver plugin copy" })

  vim.api.nvim_create_user_command("S2TClaudeRotate", function()
    require("s2t.core.claude_install").rotate()
  end, { desc = "S2T: rotate receiver credentials and refresh installed copy" })

  vim.api.nvim_create_user_command("S2TClaudeUninstall", function()
    require("s2t.core.claude_install").uninstall()
  end, { desc = "S2T: uninstall user-scope Claude receiver plugin" })

  vim.api.nvim_create_user_command("S2TPiInstall", function()
    require("s2t.core.agent_extensions").command("pi", "install")
  end, { desc = "S2T: install Pi receiver extension (requires Go hub)" })

  vim.api.nvim_create_user_command("S2TPiUninstall", function()
    require("s2t.core.agent_extensions").command("pi", "uninstall")
  end, { desc = "S2T: disable and remove Pi receiver extension" })

  vim.api.nvim_create_user_command("S2TOmpInstall", function()
    require("s2t.core.agent_extensions").command("omp", "install")
  end, { desc = "S2T: install OMP receiver extension (requires Go hub)" })

  vim.api.nvim_create_user_command("S2TOmpUninstall", function()
    require("s2t.core.agent_extensions").command("omp", "uninstall")
  end, { desc = "S2T: disable and remove OMP receiver extension" })

  local function register_remote(name, op, desc)
    vim.api.nvim_create_user_command(name, make_remote_command(op), {
      nargs = "?",
      complete = function(arg_lead)
        return remote_host_complete(arg_lead)
      end,
      desc = desc,
    })
  end
  register_remote("S2TRemoteInstall", "install", "S2T: install receiver on a configured SSH tmux host")
  register_remote("S2TRemoteUpdate", "update", "S2T: update receiver on a configured SSH tmux host")
  register_remote("S2TRemoteDoctor", "doctor", "S2T: read-only diagnostics for a configured SSH tmux host")
  register_remote("S2TRemoteUninstall", "uninstall", "S2T: uninstall owned receiver files on a configured SSH tmux host")

  vim.api.nvim_create_user_command("S2TDebugOn", function()
    log.enable_debug()
    require("s2t.ui.notify").info("S2T debug enabled")
  end, { desc = "S2T: enable debug logging" })

  vim.api.nvim_create_user_command("S2TDebugOff", function()
    log.disable_debug()
    require("s2t.ui.notify").info("S2T debug disabled")
  end, { desc = "S2T: disable debug logging" })

  vim.api.nvim_create_user_command("S2TTraceOn", function()
    log.enable_trace()
    require("s2t.ui.notify").info("S2T trace enabled")
  end, { desc = "S2T: enable trace logging" })

  vim.api.nvim_create_user_command("S2TTraceOff", function()
    log.disable_trace()
    require("s2t.ui.notify").info("S2T trace disabled")
  end, { desc = "S2T: disable trace logging" })
end

return M
