local M = {}

local function sub(text, pattern, replacement)
  return vim.fn.substitute(text, pattern, replacement, "g")
end

function M.sanitize_for_vibe_coding(text)
  if not text or text == "" then
    return text
  end

  local s = text

  s = sub(s, "[\\x00-\\x08\\x0B\\x0C\\x0E-\\x1F\\x7F]", "")
  s = sub(s, "[\\%u200B-\\%u200D\\%u2060\\%uFEFF]", "")

  s = sub(
    s,
    [=[[\%u2600-\%u26FF\%u2700-\%u27BF\%U0001F1E6-\%U0001F1FF\%U0001F300-\%U0001F5FF\%U0001F600-\%U0001F64F\%U0001F680-\%U0001F6FF\%U0001F700-\%U0001F77F\%U0001F780-\%U0001F7FF\%U0001F800-\%U0001F8FF\%U0001F900-\%U0001F9FF\%U0001FA00-\%U0001FA6F\%U0001FA70-\%U0001FAFF\%uFE00-\%uFE0F\%U000E0020-\%U000E007F\%U0001F3FB-\%U0001F3FF]]=],
    ""
  )

  s = sub(
    s,
    [=[[\%u2500-\%u257F\%u2580-\%u259F\%u25A0-\%u25FF\%u2190-\%u21FF\%u2300-\%u23FF\%u2800-\%u28FF\%u2B00-\%u2BFF]]=],
    ""
  )

  s = s:gsub("[ \t]+", " ")
  s = s:gsub("[ \t]*\n[ \t]*", "\n")
  return vim.trim(s)
end

return M
