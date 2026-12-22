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
    elseif ch == "\\" and quote ~= "'" then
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

local function format_list_values(value, limit)
  if type(value) ~= "table" then
    return ""
  end
  local out = {}
  for i = 1, math.min(#value, limit or 3) do
    if type(value[i]) == "string" and value[i] ~= "" then
      table.insert(out, sanitize_line(value[i]))
    end
  end
  return table.concat(out, ",")
end

local function format_conflicts(value, limit)
  if type(value) ~= "table" then
    return ""
  end
  local out = {}
  for i = 1, math.min(#value, limit or 4) do
    local item = value[i]
    if type(item) == "table" and item.rule_id ~= nil then
      local text = clean_value(item.rule_id)
      local target = clean_value(item.target)
      if target ~= "" then
        text = text .. "->" .. target
      end
      local state = clean_value(item.state)
      if state ~= "" then
        text = text .. "[" .. state .. "]"
      end
      table.insert(out, text)
    end
  end
  return table.concat(out, ",")
end

local function format_rule_mode_suffix(rule)
  if type(rule) ~= "table" then
    return ""
  end
  local parts = {}
  local current = clean_value(rule.match_mode)
  if current ~= "" then
    table.insert(parts, "mode=" .. current)
  end
  local recommended = clean_value(rule.recommended_match_mode)
  if recommended ~= "" then
    local rec = "推荐=" .. recommended
    local reason = clean_value(rule.recommendation_reason)
    if reason ~= "" then
      rec = rec .. "(" .. reason .. ")"
    end
    table.insert(parts, rec)
  end
  local risk = clean_value(rule.recommendation_risk)
  if risk ~= "" then
    table.insert(parts, "风险=" .. risk)
  end
  local covered = format_list_values(rule.coverage_examples, 3)
  if covered ~= "" then
    table.insert(parts, "覆盖=" .. covered)
  end
  local not_covered = format_list_values(rule.not_covered_examples, 2)
  if not_covered ~= "" then
    table.insert(parts, "不覆盖=" .. not_covered)
  end
  local conflicts = format_conflicts(rule.conflicts, 4)
  if conflicts ~= "" then
    table.insert(parts, "冲突=" .. conflicts)
  end
  if #parts == 0 then
    return ""
  end
  return "  " .. table.concat(parts, "  ")
end

local function format_rule_line(rule)
  return string.format("- %s  [%s] rev=%s  %s -> %s%s",
    clean_value(rule.id), clean_value(rule.state), clean_value(rule.revision),
    clean_value(rule.source), clean_value(rule.target), format_rule_mode_suffix(rule))
end

local function format_diagnostics(side, limit)
  local lines = {}
  local diagnostics = type(side) == "table" and type(side.diagnostics) == "table"
    and side.diagnostics or {}
  local shown = math.min(#diagnostics, limit or 16)
  for i = 1, shown do
    local diag = diagnostics[i]
    if type(diag) == "table" then
      local winner = clean_value(diag.winner_rule_id)
      local suffix = winner ~= "" and ("  由=" .. winner) or ""
      local range = type(diag.source_bytes) == "table"
        and string.format("[%s,%s)", clean_value(diag.source_bytes[1]), clean_value(diag.source_bytes[2]))
        or ""
      lines[#lines + 1] = string.format("  - %s rule=%s mode=%s %s %s->%s%s",
        sanitize_line(clean_value(diag.reason)), clean_value(diag.rule_id),
        clean_value(diag.match_mode), range, sanitize_line(clean_value(diag.from)),
        sanitize_line(clean_value(diag.to)), suffix)
    end
  end
  if #diagnostics > shown then
    lines[#lines + 1] = string.format("  ... 其余 %d 条诊断省略", #diagnostics - shown)
  end
  return lines
end

local function format_preview_result(res)
  local preview = type(res.preview) == "table" and res.preview or res or {}
  local lines = {
    string.format("S2T memory 预览：%s -> %s mode=%s 推荐=%s%s",
      clean_value(preview.source), clean_value(preview.target),
      clean_value(preview.match_mode), clean_value(preview.recommended_match_mode),
      clean_value(preview.recommendation_reason) ~= ""
        and ("(" .. clean_value(preview.recommendation_reason) .. ")") or ""),
  }
  local risk = clean_value(preview.recommendation_risk)
  if risk ~= "" then
    lines[#lines + 1] = "风险：" .. risk
  end
  local baseline_applied = type(preview.baseline) == "table" and type(preview.baseline.applied) == "table"
    and #preview.baseline.applied or 0
  local proposed_applied = type(preview.proposed) == "table" and type(preview.proposed.applied) == "table"
    and #preview.proposed.applied or 0
  lines[#lines + 1] = string.format("文本=%s（%s） 当前命中=%d 拟变更后命中=%d",
    preview.simulated and "模拟生成" or "用户提供",
    preview.simulated and (clean_value(preview.sample_text)) or "原文不落库",
    baseline_applied, proposed_applied)
  local covered = format_list_values(preview.coverage_examples, 5)
  if covered ~= "" then
    lines[#lines + 1] = "覆盖示例：" .. covered
  end
  local not_covered = format_list_values(preview.not_covered_examples, 3)
  if not_covered ~= "" then
    lines[#lines + 1] = "不覆盖：" .. not_covered
  end
  local conflicts = format_conflicts(preview.conflicts, 8)
  if conflicts ~= "" then
    lines[#lines + 1] = "冲突：" .. conflicts
  end
  local diag_lines = format_diagnostics(preview.proposed, 16)
  if #diag_lines > 0 then
    lines[#lines + 1] = "拟变更诊断："
    for _, line in ipairs(diag_lines) do
      lines[#lines + 1] = line
    end
  else
    lines[#lines + 1] = "拟变更诊断：无命中或跳过"
  end
  if preview.preview_required then
    lines[#lines + 1] = "需要预览令牌（写入时传 --preview-token）：" .. clean_value(preview.preview_token)
  end
  return lines
end

local function format_manifest_entries(manifest, prefix)
  local lines = {}
  for _, entry in ipairs(type(manifest) == "table" and type(manifest.entries) == "table"
    and manifest.entries or {}) do
    local token = clean_value(entry.preview_token)
    lines[#lines + 1] = string.format("%s%s mode %s -> %s 预期版本=%s 推荐=%s%s%s%s",
      prefix or "- ", clean_value(entry.rule_id), clean_value(entry.old_mode),
      clean_value(entry.new_mode), clean_value(entry.expected_revision),
      clean_value(entry.recommended_mode),
      token ~= "" and (" 令牌=" .. token) or "",
      type(entry.conflicts) == "table" and #entry.conflicts > 0
        and (" 冲突=" .. format_conflicts(entry.conflicts, 4)) or "",
      entry.selected == false and " [未选中]" or "")
  end
  return lines
end

local function format_mode_preview_result(res)
  local manifest = type(res.manifest) == "table" and res.manifest or res or {}
  local entries = type(manifest.entries) == "table" and manifest.entries or {}
  local skipped = type(manifest.skipped) == "table" and manifest.skipped or {}
  local lines = {
    string.format("S2T memory 模式清单：代次=%s 可应用=%d 跳过=%d",
      clean_value(manifest.db_generation), #entries, #skipped),
  }
  for _, line in ipairs(format_manifest_entries(manifest, "- ")) do
    lines[#lines + 1] = line
  end
  for _, item in ipairs(skipped) do
    lines[#lines + 1] = string.format("- 跳过 %s：%s mode=%s 推荐=%s",
      clean_value(item.rule_id), clean_value(item.reason), clean_value(item.match_mode),
      clean_value(item.recommended_mode))
  end
  local samples = manifest.samples
  if type(samples) == "table" then
    local accuracy = ""
    if samples.annotated_samples ~= nil and samples.annotated_samples ~= vim.NIL then
      accuracy = string.format(" 有标注=%s 前正确率=%s 后正确率=%s",
        clean_value(samples.annotated_samples),
        clean_value(samples.sentence_accuracy_before),
        clean_value(samples.sentence_accuracy_after))
    end
    lines[#lines + 1] = string.format(
      "样本回放：条数=%s 变化句=%s 当前命中=%s 拟变更命中=%s 新增命中=%s 冲突候选=%s 保护拦截=%s 边界跳过=%s%s",
      clean_value(samples.samples), clean_value(samples.changed_sentences),
      clean_value(samples.baseline_hits), clean_value(samples.proposed_hits),
      clean_value(samples.new_hits), clean_value(samples.ambiguous_candidates),
      clean_value(samples.protected_candidates), clean_value(samples.boundary_rejected_candidates),
      accuracy)
    if type(samples.before_correct_after_wrong_lines) == "table"
      and #samples.before_correct_after_wrong_lines > 0 then
      local line_numbers = {}
      for i = 1, math.min(#samples.before_correct_after_wrong_lines, 20) do
        table.insert(line_numbers, clean_value(samples.before_correct_after_wrong_lines[i]))
      end
      lines[#lines + 1] = "由对变错样本行号：" .. table.concat(line_numbers, ",")
    end
    if type(samples.details) == "table" and #samples.details > 0 then
      lines[#lines + 1] = string.format("明细样本=%d（仅汇总显示，可用 CLI JSON 查看）", #samples.details)
    end
  end
  if #entries > 0 then
    lines[#lines + 1] = "应用：:S2TMemory mode-apply --manifest <FILE>（仅处理 selected=true 条目）"
  end
  return lines
end

local function format_mode_apply_result(res)
  local applied = type(res.applied) == "table" and res.applied or {}
  local reverse = type(res.reverse_manifest) == "table" and res.reverse_manifest.entries or {}
  local lines = {
    string.format("S2T memory 模式应用完成：%d 条，反向清单 %d 条", #applied, #reverse),
  }
  for _, item in ipairs(applied) do
    lines[#lines + 1] = string.format("- %s mode %s -> %s rev=%s -> %s",
      clean_value(item.rule_id), clean_value(item.old_mode), clean_value(item.new_mode),
      clean_value(item.previous_revision), clean_value(item.new_revision))
  end
  if #reverse > 0 then
    lines[#lines + 1] = "反向清单可再次保存为 JSON 并用 mode-apply 回滚（需重新校验代次/版本/模式）。"
  end
  return lines
end

local function format_split_preview_result(res)
  local preview = type(res.preview) == "table" and res.preview or {}
  local base = type(preview.baseline_rule) == "table" and preview.baseline_rule or {}
  local prop = type(preview.proposed_rule) == "table" and preview.proposed_rule or {}
  local lines = {
    string.format("S2T memory 拆分预览（%s）：规则=%s rev=%s applicable=%s",
      clean_value(preview.operation), clean_value(preview.rule_id),
      clean_value(preview.expected_revision), tostring(preview.applicable)),
    string.format("规则变更：%s (%s) -> %s (%s) 目标=%s%s",
      clean_value(base.source), clean_value(base.match_mode),
      clean_value(prop.source), clean_value(prop.match_mode), clean_value(prop.target),
      preview.old_form_preserved and base.source ~= prop.source and "（原连写仍保留覆盖）" or ""),
  }
  local covered = format_list_values(preview.coverage_examples, 5)
  lines[#lines + 1] = "会替换：" .. (covered ~= "" and covered or "—")
  local not_covered = format_list_values(preview.not_covered_examples, 4)
  lines[#lines + 1] = "未覆盖：" .. (not_covered ~= "" and not_covered or "—")
  local blockers = type(preview.blockers) == "table" and preview.blockers or {}
  if #blockers == 0 then
    lines[#lines + 1] = "阻碍：无"
  else
    lines[#lines + 1] = string.format("阻碍（%d 项，applicable=false 不可提交）：", #blockers)
    for i = 1, math.min(#blockers, 12) do
      local b = blockers[i]
      lines[#lines + 1] = string.format("  - code=%s rule=%s 已有目标=%s",
        clean_value(b.code), clean_value(b.rule_id) ~= "" and clean_value(b.rule_id) or "-",
        clean_value(b.existing_target) ~= "" and clean_value(b.existing_target) or "-")
    end
    if #blockers > 12 then
      lines[#lines + 1] = string.format("  ... 其余 %d 项阻碍省略", #blockers - 12)
    end
  end
  local conflicts = format_conflicts(preview.conflicts, 6)
  if conflicts ~= "" then
    lines[#lines + 1] = "冲突（拆分不支持强制覆盖）：" .. conflicts
  end
  local base_hits = type(preview.baseline) == "table" and type(preview.baseline.applied) == "table"
    and #preview.baseline.applied or 0
  local prop_hits = type(preview.proposed) == "table" and type(preview.proposed.applied) == "table"
    and #preview.proposed.applied or 0
  lines[#lines + 1] = string.format("样本（%s）：当前命中=%d 拟变更后命中=%d",
    preview.simulated and "示例文本" or "样本文本", base_hits, prop_hits)
  if preview.applicable and type(preview.preview_token) == "string" and preview.preview_token ~= "" then
    lines[#lines + 1] = "预览令牌：" .. clean_value(preview.preview_token)
    if preview.operation == "restore" then
      lines[#lines + 1] = "应用：:S2TMemory split-restore 选择本会话反向描述，或用 --restore JSON 执行 split-apply"
    else
      lines[#lines + 1] = string.format(
        "应用：:S2TMemory split-apply --id %s --expected-revision %s --preview-token %s",
        clean_value(preview.rule_id), clean_value(preview.expected_revision), clean_value(preview.preview_token))
    end
  else
    lines[#lines + 1] = "不可提交（applicable=false 或未发令牌）；取消预览零写入。"
  end
  return lines
end

local function format_split_apply_result(res)
  local rule = type(res.rule) == "table" and res.rule or {}
  local reverse_json = ""
  if type(res.reverse) == "table" then
    local ok, encoded = pcall(vim.json.encode, res.reverse)
    if ok then reverse_json = encoded end
  end
  local lines = {
    string.format("S2T memory 拆分变更已提交：%s (%s) rev=%s -> %s (%s) rev=%s",
      clean_value(res.previous_source), clean_value(res.previous_match_mode),
      clean_value(res.previous_revision), clean_value(rule.source),
      clean_value(rule.match_mode), clean_value(rule.revision)),
    string.format("规则=%s 目标=%s 代次=%s",
      clean_value(rule.id), clean_value(rule.target), clean_value(res.db_generation)),
  }
  if reverse_json ~= "" then
    lines[#lines + 1] = "反向描述 JSON（用于恢复，请妥善保存）：" .. reverse_json
    lines[#lines + 1] = "恢复预览：:S2TMemory split-preview --restore '<JSON>'"
    lines[#lines + 1] = "交互恢复：:S2TMemory split-restore（或已生效页选中规则按 u，本会话内可用）"
  end
  return lines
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
          lines[#lines + 1] = string.format("  · %s  [%s] rev=%s id=%s%s%s",
            clean_value(alias.source), clean_value(alias.state), clean_value(alias.revision),
            clean_value(alias.id), format_rule_mode_suffix(alias), suffix)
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
  if action == "preview" then
    return format_preview_result(res)
  end
  if action == "mode-preview" then
    return format_mode_preview_result(res)
  end
  if action == "mode-apply" then
    return format_mode_apply_result(res)
  end
  if action == "split-preview" then
    return format_split_preview_result(res)
  end
  if action == "split-apply" then
    return format_split_apply_result(res)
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
    return { string.format("S2T memory: %s -> %s [%s] rev=%s%s",
      clean_value(res.rule.source), clean_value(res.rule.target),
      clean_value(res.rule.state), clean_value(res.rule.revision),
      format_rule_mode_suffix(res.rule)) }
  end
  return { "S2T memory: " .. sanitize_line(action) .. " ok" }
end

local MATCH_MODES = {
  exact = true,
  case_insensitive = true,
  normalized = true,
}

local function clear_match_mode(value)
  return type(value) == "string" and MATCH_MODES[value] == true
end

local function split_approve_token(token)
  local parts = {}
  for part in (token .. "@"):gmatch("(.-)@") do
    table.insert(parts, part)
  end
  return parts
end

local function parse_approve_batch_args(argv)
  local items = {}
  local confirm_conflict = false
  local default_mode = nil
  local default_token = nil
  local i = 2
  while i <= #argv do
    local token = argv[i]
    if token == "--confirm-conflict" then
      confirm_conflict = true
      i = i + 1
    elseif token == "--match-mode" then
      local value = argv[i + 1]
      if value == nil or value:sub(1, 2) == "--" then
        return nil, "--match-mode 需要值"
      end
      if not clear_match_mode(value) then
        return nil, "--match-mode 只能是 exact|case_insensitive|normalized"
      end
      default_mode = value
      i = i + 2
    elseif token == "--preview-token" then
      local value = argv[i + 1]
      if value == nil or value == "" or value:sub(1, 2) == "--" then
        return nil, "--preview-token 需要值"
      end
      default_token = value
      i = i + 2
    elseif token:sub(1, 2) == "--" then
      return nil, "不支持的参数：" .. token
    else
      local parts = split_approve_token(token)
      if #parts < 2 or #parts > 4 or parts[1] == "" or not parts[2]:match("^%d+$")
        or tonumber(parts[2]) < 1 then
        return nil, "approve-batch 需要 ID@revision[@match_mode[@preview_token]]，例如 r-1@2"
      end
      local item = { id = parts[1], expected_revision = tonumber(parts[2]) }
      if #parts >= 3 then
        if not clear_match_mode(parts[3]) then
          return nil, "--match-mode 只能是 exact|case_insensitive|normalized"
        end
        item.match_mode = parts[3]
      end
      if #parts == 4 then
        if parts[4] == "" then
          return nil, "approve-batch preview_token 不能为空"
        end
        item.preview_token = parts[4]
      end
      items[#items + 1] = item
      i = i + 1
    end
  end
  if #items == 0 then
    return nil, "approve-batch 需要至少一个 ID@revision"
  end
  for _, item in ipairs(items) do
    if item.match_mode == nil and default_mode ~= nil then
      item.match_mode = default_mode
    end
    if item.preview_token == nil and default_token ~= nil then
      item.preview_token = default_token
    end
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
    elseif token == "--match-mode" then
      local value, err = need_value(i, token)
      if not value then return nil, nil, err end
      if not clear_match_mode(value) then
        return nil, nil, "--match-mode 只能是 exact|case_insensitive|normalized"
      end
      payload.match_mode = value
      i = i + 1
    elseif token == "--preview-token" then
      local value, err = need_value(i, token)
      if not value or value == "" or value:sub(1, 2) == "--" then
        return nil, nil, "--preview-token 需要值"
      end
      payload.preview_token = value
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
  local mode_suffix = payload.match_mode ~= nil and ("，match_mode=" .. payload.match_mode) or ""
  if action == "add" then
    summary = string.format("确认添加规则：%s -> %s（state=%s%s，代次=%s）？",
      sanitize_line(payload.source), sanitize_line(payload.target),
      payload.state, mode_suffix, sanitize_line(payload.db_generation))
  else
    summary = string.format("确认批准规则 %s（expected revision=%d%s，代次=%s）？",
      sanitize_line(payload.rule_id), payload.expected_revision, mode_suffix,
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
    local rule_suggestions = type(res.rule_suggestions) == "table" and res.rule_suggestions or {}
    if #rule_suggestions > 0 then
      lines[#lines + 1] = string.format("规则模式建议：%d 条（只读，不写入或激活个人规则）", #rule_suggestions)
      for i = 1, math.min(#rule_suggestions, 10) do
        local item = rule_suggestions[i]
        if type(item) == "table" then
          lines[#lines + 1] = string.format("- %s -> %s 推荐=%s 来源=%s%s",
            clean_value(item.source), clean_value(item.target),
            clean_value(item.recommended_match_mode), clean_value(item.source_origin),
            clean_value(item.risk) ~= "" and (" 风险=" .. clean_value(item.risk)) or "")
        end
      end
      if #rule_suggestions > 10 then
        lines[#lines + 1] = string.format("  ... 其余 %d 条规则建议省略", #rule_suggestions - 10)
      end
    end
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

local function parse_split_common(argv, allow_apply_flags)
  local opts = { cli = { argv[1] } }
  local i = 2
  while i <= #argv do
    local token = argv[i]
    if allow_apply_flags and token == "--yes" then
      opts.yes = true
      i = i + 1
    elseif token == "--id" or token == "--restore" or token == "--text"
      or (allow_apply_flags and (token == "--expected-revision" or token == "--preview-token"
        or token == "--db-generation")) then
      local value = argv[i + 1]
      if value == nil or value == "" or value:sub(1, 2) == "--" then
        return nil, token .. " 需要非空参数值"
      end
      if token == "--id" then
        opts.id = value
      elseif token == "--restore" then
        local ok, decoded = pcall(vim.json.decode, value)
        if not ok or type(decoded) ~= "table" then
          return nil, "--restore 需要合法的 SplitDescriptor JSON"
        end
        local ok_client, client = pcall(require, "s2t.memory.client")
        local valid_desc = false
        if ok_client and type(client.valid_split_descriptor) == "function" then
          valid_desc = client.valid_split_descriptor(decoded)
        else
          valid_desc = type(decoded.rule_id) == "string" and decoded.rule_id ~= ""
            and type(decoded.expected_revision) == "number" and decoded.expected_revision >= 1
            and type(decoded.source) == "string" and decoded.source ~= ""
            and type(decoded.match_mode) == "string"
            and type(decoded.target) == "string" and decoded.target ~= ""
        end
        if not valid_desc then
          return nil, "--restore JSON 缺少合法字段（rule_id/expected_revision/source/match_mode/target）"
        end
        opts.restore = decoded
      elseif token == "--text" then
        opts.text = value
      elseif token == "--expected-revision" then
        if not value:match("^%d+$") or tonumber(value) < 1 then
          return nil, "--expected-revision 必须是 >=1 的整数"
        end
        opts.expected_revision = tonumber(value)
      elseif token == "--preview-token" then
        opts.preview_token = value
      elseif token == "--db-generation" then
        opts.db_generation = value
      end
      i = i + 2
    else
      return nil, "不支持的参数：" .. tostring(token)
    end
  end
  if opts.id and opts.restore then
    return nil, "--id 与 --restore 互斥，不能同时传入"
  end
  if not opts.id and not opts.restore then
    return nil, "必须提供 --id 或 --restore"
  end
  return opts
end

local function parse_split_preview_args(argv)
  local opts, err = parse_split_common(argv, false)
  if not opts then return nil, err end
  local cli = { "split-preview" }
  if opts.id then
    cli[#cli + 1] = "--id"
    cli[#cli + 1] = opts.id
  else
    cli[#cli + 1] = "--restore"
    cli[#cli + 1] = vim.json.encode(opts.restore)
  end
  if opts.text then
    cli[#cli + 1] = "--text"
    cli[#cli + 1] = opts.text
  end
  opts.cli = cli
  return opts
end

local function parse_split_apply_args(argv)
  local opts, err = parse_split_common(argv, true)
  if not opts then return nil, err end
  if opts.restore and opts.expected_revision
    and opts.expected_revision ~= opts.restore.expected_revision then
    return nil, "--expected-revision 与 --restore 描述符中的版本不一致"
  end
  if opts.id and not opts.expected_revision then
    return nil, "正向 split-apply 必须提供 --expected-revision"
  end
  if not opts.preview_token then
    return nil, "缺少 --preview-token（需先执行只读 split-preview 并确认）"
  end
  local cli = { "split-apply" }
  if opts.id then
    cli[#cli + 1] = "--id"
    cli[#cli + 1] = opts.id
  else
    cli[#cli + 1] = "--restore"
    cli[#cli + 1] = vim.json.encode(opts.restore)
  end
  if opts.expected_revision then
    cli[#cli + 1] = "--expected-revision"
    cli[#cli + 1] = tostring(opts.expected_revision)
  end
  cli[#cli + 1] = "--preview-token"
  cli[#cli + 1] = opts.preview_token
  if opts.db_generation then
    cli[#cli + 1] = "--db-generation"
    cli[#cli + 1] = opts.db_generation
  end
  opts.cli = cli
  local target_label = opts.id or opts.restore.rule_id
  opts.summary = string.format("确认提交规则 %s 的拆分变更（%s）？模式按预览固定，不支持强制冲突覆盖，立即生效。",
    target_label, opts.restore and "restore 恢复" or "expand 扩展")
  return opts
end

local function run_split_restore_ui(argv)
  local parsed_opts = nil
  if #argv > 1 then
    local opts, err = parse_split_preview_args(
      vim.list_extend({ "split-preview" }, vim.list_slice(argv, 2)))
    if not opts then
      echo_visible("S2T memory 失败：invalid_request — " .. sanitize_line(err))
      return
    end
    if opts.id then
      echo_visible("S2T memory 失败：split-restore 只接受 --restore 或不带参数从本会话选择，不接受 --id")
      return
    end
    parsed_opts = opts
  end
  local ok_mod, split_mod = pcall(require, "s2t.ui.nui.memory_split_preview")
  if not ok_mod or type(split_mod.open) ~= "function" then
    echo_visible("S2T memory 失败：拆分预览窗口不可用")
    return
  end
  if parsed_opts and parsed_opts.restore then
    split_mod.open({ restore = parsed_opts.restore, sample_text = parsed_opts.text })
    return
  end
  local ok_session, session_mod = pcall(require, "s2t.memory.session")
  local reverses = ok_session and type(session_mod.list_split_reverses) == "function"
    and session_mod.list_split_reverses() or {}
  if #reverses == 0 then
    echo_visible({
      "本会话暂无暂存的拆分反向描述。",
      "可手动传入：:S2TMemory split-restore --restore '<split-apply 输出的反向描述 JSON>'",
    })
    return
  end
  local labels, descriptors = {}, {}
  for _, item in ipairs(reverses) do
    labels[#labels + 1] = string.format("%s  %s (%s) → %s  预期 rev=%s",
      tostring(item.rule_id), tostring(item.source), tostring(item.match_mode),
      tostring(item.target), tostring(item.expected_revision))
    descriptors[#labels] = item
  end
  vim.ui.select(labels, { prompt = "选择要恢复（反向预览）的拆分操作：" }, function(choice)
    if type(choice) ~= "string" then return end
    for i, label in ipairs(labels) do
      if label == choice then
        split_mod.open({ restore = descriptors[i] })
        return
      end
    end
  end)
end

local function run_memory_command(raw)
  local argv = split_command_args(raw or "")
  local action = argv[1]
  if not action then
    local cfg_memory = require("s2t.config").get().memory or {}
    local ok_mod, review = pcall(require, "s2t.ui.nui.memory_review")
    if ok_mod and type(review) == "table" and type(review.open) == "function" then
      local ok_open, handle = pcall(review.open, {
        cfg = cfg_memory,
        project_id = nil,
      })
      if ok_open and handle then
        return
      end
    end
    echo_visible({ "S2T memory 面板不可用（需要 nui.nvim）；继续使用子命令。" })
    argv = { "help" }
    action = "help"
  end
  if action == "help" or action == "--help" then
    echo_visible({
      "S2TMemory init|list [--state S]|review [--group-by-term]",
      "S2TMemory policy [--mode legacy|shadow|auto] [--confirm-version V]",
      "S2TMemory approve ID [--confirm-conflict] [--expected-revision N] [--match-mode M] [--preview-token T]",
      "S2TMemory approve-batch ID@revision[@match_mode[@preview_token]] ... [--match-mode M] [--preview-token T] [--confirm-conflict]",
      "S2TMemory reject ID|disable ID|delete ID|clear （交互确认）",
      "S2TMemory confirm add --db-generation G --source S --target T [--state active|pending] [--match-mode M] [--preview-token T] [--confirm-conflict] [--related ID@REV] [--yes]",
      "S2TMemory confirm approve --db-generation G --rule-id ID --expected-revision N --expected-source S --expected-target T [--match-mode M] [--preview-token T] [--confirm-conflict] [--related ID@REV] [--yes]",
      "S2TMemory add --source S --target T [--state pending|active] [--match-mode exact|case_insensitive|normalized] [--preview-token T]",
      "S2TMemory edit ID [--source S] [--target T] [--match-mode M] [--expected-revision N] [--preview-token T]",
      "S2TMemory preview --source S --target T [--match-mode M] [--text TEXT] [--rule-id ID]",
      "S2TMemory mode-preview --ids ID,... [--to-mode M] [--samples FILE.jsonl] [--details] [--output FILE]",
      "S2TMemory mode-apply --manifest FILE",
      "S2TMemory split-preview (--id ID|--restore JSON) [--text TEXT]",
      "S2TMemory split-apply (--id ID --expected-revision N|--restore JSON) --preview-token T [--db-generation G] [--yes]",
      "S2TMemory split-restore [--restore JSON] （交互选择本会话反向描述并预览确认）",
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
  if action == "split-preview" then
    local parsed, parse_err = parse_split_preview_args(argv)
    if not parsed then
      echo_visible("S2T memory 失败：invalid_request — " .. sanitize_line(parse_err))
      return
    end
    local cfg = require("s2t.config").get()
    require("s2t.memory.client").memory(cfg.memory or {}, parsed.cli, function(ok, err, res)
      if not ok then
        echo_visible("S2T memory 失败：" .. sanitize_line(err and err.code or "unknown_error"))
        return
      end
      echo_visible(format_memory_result("split-preview", argv, res))
    end)
    return
  end
  if action == "split-apply" then
    local parsed, parse_err = parse_split_apply_args(argv)
    if not parsed then
      echo_visible("S2T memory 失败：invalid_request — " .. sanitize_line(parse_err))
      return
    end
    local function submit()
      local cfg = require("s2t.config").get()
      require("s2t.memory.client").memory(cfg.memory or {}, parsed.cli, function(ok, err, res)
        if not ok then
          echo_visible("S2T memory 失败：" .. sanitize_line(err and err.code or "unknown_error"))
          return
        end
        if type(res.reverse) == "table" then
          pcall(function()
            local session_mod = require("s2t.memory.session")
            session_mod.remember_split_reverse(res.reverse)
            session_mod.remove_split_candidates_for_rule(res.reverse.rule_id)
          end)
        end
        echo_visible(format_memory_result("split-apply", argv, res))
      end)
    end
    if not parsed.yes and vim.fn.confirm(parsed.summary, "&Yes\n&No", 2) ~= 1 then
      echo_visible("S2T memory: 已取消（零写入）")
      return
    end
    submit()
    return
  end
  if action == "split-restore" then
    run_split_restore_ui(argv)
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
    "reject", "disable", "delete", "clear", "add", "edit", "preview",
    "mode-preview", "mode-apply", "split-preview", "split-apply", "split-restore", "export",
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
