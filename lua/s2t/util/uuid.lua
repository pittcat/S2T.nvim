local M = {}

local seeded = false
local bitops = bit or bit32

local function seed()
  if seeded then
    return
  end
  seeded = true
  math.randomseed((vim.uv or vim.loop).hrtime() % 2147483647)
  math.random()
  math.random()
  math.random()
end

function M.v4()
  seed()
  local bytes = {}
  for i = 1, 16 do
    bytes[i] = math.random(0, 255)
  end

  bytes[7] = bitops.bor(bitops.band(bytes[7], 0x0F), 0x40)
  bytes[9] = bitops.bor(bitops.band(bytes[9], 0x3F), 0x80)

  return string.format(
    "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
    bytes[1],
    bytes[2],
    bytes[3],
    bytes[4],
    bytes[5],
    bytes[6],
    bytes[7],
    bytes[8],
    bytes[9],
    bytes[10],
    bytes[11],
    bytes[12],
    bytes[13],
    bytes[14],
    bytes[15],
    bytes[16]
  )
end

return M
