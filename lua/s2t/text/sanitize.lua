local M = {}

local ZERO_WIDTH = {
  [0x200B] = true, -- zero width space
  [0x200C] = true, -- zero width non-joiner
  [0x200D] = true, -- zero width joiner
  [0x2060] = true, -- word joiner
  [0xFEFF] = true, -- zero width no-break space
}

local function in_any_range(cp, ranges)
  for _, r in ipairs(ranges) do
    if cp >= r[1] and cp <= r[2] then
      return true
    end
  end
  return false
end

function M.sanitize_for_vibe_coding(text)
  if not text or text == "" then
    return text
  end

  local emoji_like_ranges = {
    { 0x2600, 0x26FF }, -- Misc Symbols
    { 0x2700, 0x27BF }, -- Dingbats
    { 0x1F1E6, 0x1F1FF }, -- Regional Indicator Symbols
    { 0x1F300, 0x1F5FF }, -- Misc Symbols and Pictographs
    { 0x1F600, 0x1F64F }, -- Emoticons
    { 0x1F680, 0x1F6FF }, -- Transport and Map
    { 0x1F700, 0x1F77F }, -- Alchemical Symbols
    { 0x1F780, 0x1F7FF }, -- Geometric Shapes Extended
    { 0x1F800, 0x1F8FF }, -- Supplemental Arrows-C
    { 0x1F900, 0x1F9FF }, -- Supplemental Symbols and Pictographs
    { 0x1FA00, 0x1FA6F }, -- Chess Symbols (subset) / Symbols and Pictographs Extended-A
    { 0x1FA70, 0x1FAFF }, -- Symbols and Pictographs Extended-A continued
    { 0xFE00, 0xFE0F }, -- Variation Selectors
    { 0x1F3FB, 0x1F3FF }, -- Emoji skin tone modifiers
    { 0xE0020, 0xE007F }, -- Tags
  }

  local decorative_ranges = {
    { 0x2500, 0x257F }, -- Box Drawing
    { 0x2580, 0x259F }, -- Block Elements
    { 0x25A0, 0x25FF }, -- Geometric Shapes
    { 0x2190, 0x21FF }, -- Arrows
    { 0x2300, 0x23FF }, -- Misc Technical
    { 0x2800, 0x28FF }, -- Braille Patterns
    { 0x2B00, 0x2BFF }, -- Misc Symbols and Arrows
  }

  local out = {}
  local n = vim.fn.strchars(text)
  for i = 0, n - 1 do
    local cp = vim.fn.strgetchar(text, i)

    if cp <= 0x08 or cp == 0x0B or cp == 0x0C or (cp >= 0x0E and cp <= 0x1F) or cp == 0x7F then
      goto continue
    end

    if ZERO_WIDTH[cp] then
      goto continue
    end

    if in_any_range(cp, emoji_like_ranges) then
      goto continue
    end

    if in_any_range(cp, decorative_ranges) then
      goto continue
    end

    table.insert(out, vim.fn.nr2char(cp))

    ::continue::
  end

  local s = table.concat(out)
  s = s:gsub("[ \t]+", " ")
  s = s:gsub("[ \t]*\n[ \t]*", "\n")
  return vim.trim(s)
end

return M
