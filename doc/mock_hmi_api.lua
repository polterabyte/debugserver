--[[
Mock HMI API for Delta Lua Manual (DELTA_IA-HMI_LUA_UM_EN_20211208)

This module provides a self-contained mock implementation of the HMI-side Lua API
as described in sections 4.1–4.21 of the manual. It simulates memory, file systems,
communication links, sockets, accounts, recipes, etc., and returns values and error
codes consistent with the manual where feasible. No real hardware, networks or
printers are used.

How to use:
  local api = dofile('mock_hmi_api.lua')
  -- or: local api = require('mock_hmi_api') if installed as module

Notes:
- Endianness: little-endian for floats/doubles (string.pack/unpack '<f' and '<d').
- Internal memory (mem.inter): 200000 words (0..199999), 16-bit words.
- Static memory (mem.static): 1024 words (0..1023).
- ASCII uses 2 bytes per word. Write appends "\0" to the end.
- File system roots (auto-created on first use):
    disk 0 (HMI): ./mock_fs/HMI
    disk 2 (USB): ./mock_fs/USB
    disk 3 (SD):  ./mock_fs/SD
- FTP remote root: ./mock_fs/FTP_REMOTE
- Sockets (TCP/UDP): 1..8. Mocked RX/TX buffers.
- Link addresses: "{Link<id>}<station>@<area><index>", areas supported: D (words), M (bits).
- Text.GbkToUtf8 is a simplified passthrough mock (no real conversion).
- sys.Sleep is a no-op in mock (does not actually delay).
]]

local api = {
  mem = { inter = {}, static = {} },
  link = {},
  file = {},
  fileslot = {},
  ftpc = {},
  recipe = {},
  screen = {},
  string = {}, -- extensions added under api.string
  sys = {},
  com = {},
  tcp = {},
  udp = {},
  text = {},
  util = {},
  convert = {},
  account = {},
  mail = {},
  draw = {},
}

-- ========= Local utilities ========= --
local lfs_ok, lfs = pcall(require, 'lfs') -- optional; we can emulate basic ops without it

local function ensure_dir(path)
  if lfs_ok then
    local attr = lfs.attributes(path)
    if not attr then
      -- recursively create
      local sep = package.config:sub(1,1)
      local parts = {}
      for p in path:gmatch("[^"..sep.."]+") do table.insert(parts, p) end
      local acc = (path:sub(1,1)==sep) and sep or ''
      for i=1,#parts do
        acc = (#acc>0 and (acc..sep) or acc)..parts[i]
        if not lfs.attributes(acc) then lfs.mkdir(acc) end
      end
    end
  else
    -- fallback: try os.execute to create - works on unix-like
    os.execute(string.format("mkdir -p %q", path))
  end
end

local function file_exists(path)
  local f = io.open(path, 'rb')
  if f then f:close() return true end
  return false
end

local function read_file_all(path)
  local f = io.open(path, 'rb')
  if not f then return nil end
  local d = f:read('*a')
  f:close()
  return d
end

local function write_file_all(path, data)
  ensure_dir((path:gsub("/[^/]+$", "")))
  local f = io.open(path, 'wb')
  if not f then return false end
  f:write(data or '')
  f:close()
  return true
end

local function copy_file(src, dst)
  local d = read_file_all(src)
  if not d then return false end
  return write_file_all(dst, d)
end

local function list_dir(path)
  local list = {}
  if lfs_ok then
    for f in lfs.dir(path) do
      if f ~= '.' and f ~= '..' then table.insert(list, f) end
    end
  else
    -- best effort: try io.popen ls
    local p = io.popen(string.format('ls -1 %q 2>/dev/null', path))
    if p then
      for line in p:lines() do table.insert(list, line) end
      p:close()
    end
  end
  return list
end

-- Bitwise helpers (Lua 5.3 has native bitwise ops)
local function to_u32(x) return x & 0xFFFFFFFF end
local function bxor(a,b) return (a ~ b) & 0xFFFFFFFF end
local function band(a,b) return (a & b) & 0xFFFFFFFF end
local function bor(a,b) return (a | b) & 0xFFFFFFFF end
local function bnot(a) return (~a) & 0xFFFFFFFF end
local function lshift(a, n) return ((a << n) & 0xFFFFFFFF) end
local function rshift(a, n) return ((a >> n) & 0xFFFFFFFF) end

-- Float/Double packing
local function pack_float(f)
  return string.pack('<f', f)
end
local function unpack_float(bytes)
  local ok, v = pcall(string.unpack, '<f', bytes)
  if not ok then return 0 end
  return v
end
local function pack_double(d)
  return string.pack('<d', d)
end
local function unpack_double(bytes)
  local ok, v = pcall(string.unpack, '<d', bytes)
  if not ok then return 0 end
  return v
end

-- ASCII <-> words (2 bytes per word)
local function ascii_to_words(str, words_count)
  local bytes = {str:byte(1, #str)}
  -- append \0 terminator like manual mentions
  table.insert(bytes, 0)
  if (#bytes % 2) ~= 0 then table.insert(bytes, 0) end
  local words = {}
  local need_words = words_count or math.ceil(#bytes/2)
  local bi = 1
  for i=1,need_words do
    local lo = bytes[bi] or 0; bi = bi + 1
    local hi = bytes[bi] or 0; bi = bi + 1
    local w = lo | (hi << 8)
    words[i] = w & 0xFFFF
  end
  return words
end

local function words_to_ascii(words, bytes_len)
  local bytes = {}
  for i=1,#words do
    local w = words[i] or 0
    bytes[#bytes+1] = w & 0xFF
    bytes[#bytes+1] = (w >> 8) & 0xFF
  end
  local s = string.char(table.unpack(bytes))
  if bytes_len and bytes_len >= 0 then
    s = s:sub(1, bytes_len)
  end
  -- trim at first \0
  local z = s:find("\0", 1, true)
  if z then s = s:sub(1, z-1) end
  return s
end

-- ========= File system roots ========= --
local ROOT = './mock_fs'
local DISKS = {
  [0] = ROOT .. '/HMI',
  [2] = ROOT .. '/USB',
  [3] = ROOT .. '/SD',
}
local FTP_REMOTE = ROOT .. '/FTP_REMOTE'
local FILESLOT_ROOT = ROOT .. '/FILESLOT'

for _, p in pairs(DISKS) do ensure_dir(p) end
ensure_dir(FTP_REMOTE)
ensure_dir(FILESLOT_ROOT)

-- ========= Memory models ========= --
local INTER_MAX = 200000
local inter_words = {}
for i=0,INTER_MAX-1 do inter_words[i] = 0 end

local STATIC_MAX = 1024
local static_words = {}
for i=0,STATIC_MAX-1 do static_words[i] = 0 end

local function clamp_word(v)
  v = math.floor(tonumber(v) or 0)
  return v & 0xFFFF
end

local function set_word(mem, idx, v)
  mem[idx] = clamp_word(v)
end

local function get_word(mem, idx)
  local v = mem[idx]
  if v == nil then return 0 end
  return v & 0xFFFF
end

local function get_signed16(u)
  u = u & 0xFFFF
  if u >= 0x8000 then return u - 0x10000 end
  return u
end

local function read_dw(mem, idx, signed)
  local lo = get_word(mem, idx)
  local hi = get_word(mem, idx+1)
  local v = lo | (hi << 16)
  if signed == 'signed' then
    if v >= 0x80000000 then v = v - 0x100000000 end
  end
  return v & 0xFFFFFFFF
end

local function write_dw(mem, idx, v)
  v = to_u32(math.floor(tonumber(v) or 0))
  set_word(mem, idx, v & 0xFFFF)
  set_word(mem, idx+1, (v >> 16) & 0xFFFF)
end

local function write_float(mem, idx, f)
  local bytes = pack_float(tonumber(f) or 0)
  local b1,b2,b3,b4 = bytes:byte(1,4)
  local w0 = b1 | (b2 << 8)
  local w1 = b3 | (b4 << 8)
  set_word(mem, idx, w0)
  set_word(mem, idx+1, w1)
end

local function read_float(mem, idx)
  local w0 = get_word(mem, idx)
  local w1 = get_word(mem, idx+1)
  local b = string.char(w0 & 0xFF, (w0>>8)&0xFF, w1 & 0xFF, (w1>>8)&0xFF)
  return unpack_float(b)
end

local function write_double(mem, idx, d)
  local bytes = pack_double(tonumber(d) or 0)
  local b = {bytes:byte(1,8)}
  local w0 = b[1] | (b[2]<<8)
  local w1 = b[3] | (b[4]<<8)
  local w2 = b[5] | (b[6]<<8)
  local w3 = b[7] | (b[8]<<8)
  set_word(mem, idx, w0)
  set_word(mem, idx+1, w1)
  set_word(mem, idx+2, w2)
  set_word(mem, idx+3, w3)
end

local function read_double(mem, idx)
  local w0 = get_word(mem, idx)
  local w1 = get_word(mem, idx+1)
  local w2 = get_word(mem, idx+2)
  local w3 = get_word(mem, idx+3)
  local b = string.char(
    w0 & 0xFF, (w0>>8)&0xFF,
    w1 & 0xFF, (w1>>8)&0xFF,
    w2 & 0xFF, (w2>>8)&0xFF,
    w3 & 0xFF, (w3>>8)&0xFF
  )
  return unpack_double(b)
end

local function read_ascii(mem, start_index, string_len)
  if string_len <= 0 then return '' end
  local words_to_read = math.ceil(string_len / 2)
  local words = {}
  for i=1,words_to_read do words[i] = get_word(mem, start_index + (i-1)) end
  return words_to_ascii(words, string_len)
end

local function write_ascii(mem, start_index, ascii_string, string_len)
  local words_need = math.ceil((string_len)/2)
  local words = ascii_to_words(ascii_string, words_need)
  for i=1,words_need do
    set_word(mem, start_index + (i-1), words[i] or 0)
  end
  -- return bytes written
  return string_len
end

-- ========= api.mem.inter ========= --
--- Read the value of the internal memory (unit: Word)
--- @param index integer 0..199999
--- @param value_format? string fill "signed" to interpret signed word
--- @return integer value 0..65535 (signed if requested); 0 on failure
function api.mem.inter.Read(index, value_format)
  if type(index) ~= 'number' or index < 0 or index >= INTER_MAX then return 0 end
  local v = get_word(inter_words, index)
  if value_format == 'signed' then v = get_signed16(v) end
  return v
end

--- Read the value (Double Word)
--- @param index integer 0..199998
--- @param value_format? string 'signed'
--- @return integer value 0..0xFFFFFFFF (signed if requested); 0 on failure
function api.mem.inter.ReadDW(index, value_format)
  if type(index) ~= 'number' or index < 0 or index+1 >= INTER_MAX then return 0 end
  return read_dw(inter_words, index, value_format)
end

--- Read the value (Float)
--- @param index integer 0..199999-1
--- @return number float
function api.mem.inter.ReadFloat(index)
  if type(index) ~= 'number' or index < 0 or index+1 >= INTER_MAX then return 0 end
  return read_float(inter_words, index)
end

--- Read the bit (0..15)
--- @param index integer 0..199999
--- @param bit integer 0..15
--- @return integer 1 or 0; 0 on failure
function api.mem.inter.ReadBit(index, bit)
  if type(index) ~= 'number' or index < 0 or index >= INTER_MAX then return 0 end
  if type(bit) ~= 'number' or bit < 0 or bit > 15 then return 0 end
  local w = get_word(inter_words, index)
  return ((w >> bit) & 1)
end

--- Read Double (64-bit float)
--- @param index integer 0..199996
--- @return number double
function api.mem.inter.ReadDouble(index)
  if type(index) ~= 'number' or index < 0 or index+3 >= INTER_MAX then return 0 end
  return read_double(inter_words, index)
end

--- Write Word
--- @param index integer 0..199999
--- @param value integer
--- @return integer 1 on success; 0 on failure
function api.mem.inter.Write(index, value)
  if type(index) ~= 'number' or index < 0 or index >= INTER_MAX then return 0 end
  set_word(inter_words, index, value)
  return 1
end

--- Write Double Word
--- @param index integer 0..199998
--- @param value integer
--- @return integer 1 on success; 0 on failure
function api.mem.inter.WriteDW(index, value)
  if type(index) ~= 'number' or index < 0 or index+1 >= INTER_MAX then return 0 end
  write_dw(inter_words, index, value)
  return 1
end

--- Write Float
--- @param index integer 0..199999-1
--- @param float_value number
--- @return integer 1 on success; 0 on failure
function api.mem.inter.WriteFloat(index, float_value)
  if type(index) ~= 'number' or index < 0 or index+1 >= INTER_MAX then return 0 end
  write_float(inter_words, index, float_value)
  return 1
end

--- Write Bit
--- @param index integer 0..199999
--- @param bit integer 0..15
--- @param logic integer 0 or 1
--- @return integer 1 on success; 0 on failure
function api.mem.inter.WriteBit(index, bit, logic)
  if type(index) ~= 'number' or index < 0 or index >= INTER_MAX then return 0 end
  if type(bit) ~= 'number' or bit < 0 or bit > 15 then return 0 end
  local w = get_word(inter_words, index)
  if logic and logic ~= 0 then
    w = bor(w, (1 << bit))
  else
    w = band(w, bnot(1 << bit))
  end
  set_word(inter_words, index, w)
  return 1
end

--- Write Double (64-bit float)
--- @param index integer 0..199996
--- @param double_value number
--- @return integer 1 on success; 0 on failure
function api.mem.inter.WriteDouble(index, double_value)
  if type(index) ~= 'number' or index < 0 or index+3 >= INTER_MAX then return 0 end
  write_double(inter_words, index, double_value)
  return 1
end

--- Read ASCII string
--- @param start_index integer 0..199999
--- @param string_len integer bytes
--- @return string ascii
function api.mem.inter.ReadAscii(start_index, string_len)
  if type(start_index) ~= 'number' or start_index < 0 or start_index >= INTER_MAX then return '' end
  if type(string_len) ~= 'number' or string_len < 0 then return '' end
  return read_ascii(inter_words, start_index, string_len)
end

--- Write ASCII string
--- @param start_index integer
--- @param ascii_string string
--- @param string_len integer bytes to write
--- @return integer bytes written
function api.mem.inter.WriteAscii(start_index, ascii_string, string_len)
  if type(start_index) ~= 'number' or start_index < 0 or start_index >= INTER_MAX then return 0 end
  if type(string_len) ~= 'number' or string_len < 0 then return 0 end
  return write_ascii(inter_words, start_index, tostring(ascii_string or ''), string_len)
end

-- ========= api.mem.static ========= --
--- Static Read (Word)
function api.mem.static.Read(index, value_format)
  if type(index) ~= 'number' or index < 0 or index >= STATIC_MAX then return 0 end
  local v = get_word(static_words, index)
  if value_format == 'signed' then v = get_signed16(v) end
  return v
end

--- Static ReadDW
function api.mem.static.ReadDW(index, value_format)
  if type(index) ~= 'number' or index < 0 or index+1 >= STATIC_MAX then return 0 end
  return read_dw(static_words, index, value_format)
end

--- Static ReadFloat
function api.mem.static.ReadFloat(index)
  if type(index) ~= 'number' or index < 0 or index+1 >= STATIC_MAX then return 0 end
  return read_float(static_words, index)
end

--- Static ReadBit
function api.mem.static.ReadBit(index, bit)
  if type(index) ~= 'number' or index < 0 or index >= STATIC_MAX then return 0 end
  if type(bit) ~= 'number' or bit < 0 or bit > 15 then return 0 end
  local w = get_word(static_words, index)
  return ((w >> bit) & 1)
end

--- Static ReadDouble
function api.mem.static.ReadDouble(index)
  if type(index) ~= 'number' or index < 0 or index+3 >= STATIC_MAX then return 0 end
  return read_double(static_words, index)
end

--- Static Write
function api.mem.static.Write(index, value)
  if type(index) ~= 'number' or index < 0 or index >= STATIC_MAX then return 0 end
  set_word(static_words, index, value)
  return 1
end

--- Static WriteDW
function api.mem.static.WriteDW(index, value)
  if type(index) ~= 'number' or index < 0 or index+1 >= STATIC_MAX then return 0 end
  write_dw(static_words, index, value)
  return 1
end

--- Static WriteFloat
function api.mem.static.WriteFloat(index, value)
  if type(index) ~= 'number' or index < 0 or index+1 >= STATIC_MAX then return 0 end
  write_float(static_words, index, value)
  return 1
end

--- Static WriteBit
function api.mem.static.WriteBit(index, bit, logic)
  if type(index) ~= 'number' or index < 0 or index >= STATIC_MAX then return 0 end
  if type(bit) ~= 'number' or bit < 0 or bit > 15 then return 0 end
  local w = get_word(static_words, index)
  if logic and logic ~= 0 then
    w = bor(w, (1 << bit))
  else
    w = band(w, bnot(1 << bit))
  end
  set_word(static_words, index, w)
  return 1
end

--- Static WriteDouble
function api.mem.static.WriteDouble(index, value)
  if type(index) ~= 'number' or index < 0 or index+3 >= STATIC_MAX then return 0 end
  write_double(static_words, index, value)
  return 1
end

--- Static ReadAscii
function api.mem.static.ReadAscii(start_index, string_len)
  if type(start_index) ~= 'number' or start_index < 0 or start_index >= STATIC_MAX then return '' end
  if type(string_len) ~= 'number' or string_len < 0 then return '' end
  return read_ascii(static_words, start_index, string_len)
end

--- Static WriteAscii
function api.mem.static.WriteAscii(start_index, ascii_string, string_len)
  if type(start_index) ~= 'number' or start_index < 0 or start_index >= STATIC_MAX then return 0 end
  if type(string_len) ~= 'number' or string_len < 0 then return 0 end
  return write_ascii(static_words, start_index, tostring(ascii_string or ''), string_len)
end

-- ========= api.link ========= --
-- link address model: "{Link<id>}<station>@<area><index>"; areas: D (words), M (bits)
local linkState = { -- linkId -> station -> {areas={D={}, M={}}}
}

local function parse_link_addr(addr)
  if type(addr) ~= 'string' then return nil end
  local lid, st, area, idx = addr:match("^%{Link(%d+)}(%d+)@([A-Z])(%d+)$")
  if not lid then return nil end
  lid = tonumber(lid); st = tonumber(st); idx = tonumber(idx)
  return lid, st, area, idx
end

local function ensure_link_area(lid, st, area)
  linkState[lid] = linkState[lid] or {}
  linkState[lid][st] = linkState[lid][st] or { areas = {} }
  local a = linkState[lid][st].areas
  a[area] = a[area] or {}
  return a[area]
end

local function link_read_word(addr, value_format)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid then return 0 end
  if area == 'D' then
    local D = ensure_link_area(lid, st, 'D')
    local v = D[idx] or 0
    if value_format == 'signed' then
      v = get_signed16(v)
    else
      v = v & 0xFFFF
    end
    return v
  elseif area == 'M' then
    -- read word of M area as 0..65535 combining 16 bits
    local M = ensure_link_area(lid, st, 'M')
    local widx = math.floor(idx/16)
    local bit = idx % 16
    local w = M[widx] or 0
    local b = ((w >> bit) & 1)
    return b
  else
    return 0
  end
end

local function link_write_word(addr, value)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid then return 0 end
  if area == 'D' then
    local D = ensure_link_area(lid, st, 'D')
    D[idx] = clamp_word(value)
    return 1
  elseif area == 'M' then
    local M = ensure_link_area(lid, st, 'M')
    local widx = math.floor(idx/16)
    local bit = idx % 16
    local w = M[widx] or 0
    if (tonumber(value) or 0) ~= 0 then w = bor(w, (1<<bit)) else w = band(w, bnot(1<<bit)) end
    M[widx] = w & 0xFFFF
    return 1
  end
  return 0
end

--- link.Read (Word)
function api.link.Read(addr, value_format)
  return link_read_word(addr, value_format)
end

--- link.ReadDW
function api.link.ReadDW(addr, value_format)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid or area ~= 'D' then return 0 end
  local D = ensure_link_area(lid, st, 'D')
  local lo = D[idx] or 0
  local hi = D[idx+1] or 0
  local v = lo | (hi << 16)
  if value_format == 'signed' then
    if v >= 0x80000000 then v = v - 0x100000000 end
  end
  return v & 0xFFFFFFFF
end

--- link.ReadFloat
function api.link.ReadFloat(addr)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid or area ~= 'D' then return 0 end
  local D = ensure_link_area(lid, st, 'D')
  local w0 = D[idx] or 0
  local w1 = D[idx+1] or 0
  local b = string.char(w0 & 0xFF, (w0>>8)&0xFF, w1 & 0xFF, (w1>>8)&0xFF)
  return unpack_float(b)
end

--- link.ReadBit
function api.link.ReadBit(addr)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid or area ~= 'M' then return 0 end
  local M = ensure_link_area(lid, st, 'M')
  local widx = math.floor(idx/16)
  local bit = idx % 16
  local w = M[widx] or 0
  return ((w >> bit) & 1)
end

--- link.ReadAscii
function api.link.ReadAscii(addr, string_len)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid or area ~= 'D' then return '', 0, '' end
  local words_to_read = math.ceil(string_len/2)
  local D = ensure_link_area(lid, st, 'D')
  local words = {}
  for i=1,words_to_read do words[i] = D[idx + (i-1)] or 0 end
  local s = words_to_ascii(words, string_len)
  return s, 1, ''
end

--- link.ReadDouble
function api.link.ReadDouble(addr)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid or area ~= 'D' then return 0 end
  local D = ensure_link_area(lid, st, 'D')
  local w0 = D[idx] or 0
  local w1 = D[idx+1] or 0
  local w2 = D[idx+2] or 0
  local w3 = D[idx+3] or 0
  local b = string.char(
    w0 & 0xFF, (w0>>8)&0xFF,
    w1 & 0xFF, (w1>>8)&0xFF,
    w2 & 0xFF, (w2>>8)&0xFF,
    w3 & 0xFF, (w3>>8)&0xFF
  )
  return unpack_double(b)
end

--- link.Write (Word)
function api.link.Write(addr, value)
  return link_write_word(addr, value)
end

--- link.WriteDW
function api.link.WriteDW(addr, dword)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid or area ~= 'D' then return 0 end
  local D = ensure_link_area(lid, st, 'D')
  dword = to_u32(tonumber(dword) or 0)
  D[idx] = dword & 0xFFFF
  D[idx+1] = (dword >> 16) & 0xFFFF
  return 1
end

--- link.WriteFloat
function api.link.WriteFloat(addr, value)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid or area ~= 'D' then return 0 end
  local D = ensure_link_area(lid, st, 'D')
  local bytes = pack_float(tonumber(value) or 0)
  local b1,b2,b3,b4 = bytes:byte(1,4)
  D[idx]   = (b1 | (b2<<8)) & 0xFFFF
  D[idx+1] = (b3 | (b4<<8)) & 0xFFFF
  return 1
end

--- link.WriteBit
function api.link.WriteBit(addr, value_bit)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid or area ~= 'M' then return 0 end
  local M = ensure_link_area(lid, st, 'M')
  local widx = math.floor(idx/16)
  local bit = idx % 16
  local w = M[widx] or 0
  if (tonumber(value_bit) or 0) ~= 0 then w = bor(w, (1<<bit)) else w = band(w, bnot(1<<bit)) end
  M[widx] = w & 0xFFFF
  return 1
end

--- link.WriteAscii
function api.link.WriteAscii(addr, ascii, ascii_len)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid or area ~= 'D' then return 0 end
  local D = ensure_link_area(lid, st, 'D')
  local words_need = math.ceil((ascii_len)/2)
  local words = ascii_to_words(tostring(ascii or ''), words_need)
  for i=1,words_need do D[idx+(i-1)] = words[i] or 0 end
  return 1
end

--- link.WriteDouble
function api.link.WriteDouble(addr, value_double)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid or area ~= 'D' then return 0 end
  local D = ensure_link_area(lid, st, 'D')
  local bytes = pack_double(tonumber(value_double) or 0)
  local b = {bytes:byte(1,8)}
  D[idx]   = (b[1] | (b[2]<<8)) & 0xFFFF
  D[idx+1] = (b[3] | (b[4]<<8)) & 0xFFFF
  D[idx+2] = (b[5] | (b[6]<<8)) & 0xFFFF
  D[idx+3] = (b[7] | (b[8]<<8)) & 0xFFFF
  return 1
end

--- link.CopyFromInter(addr, interMemIndex, wordLen)
function api.link.CopyFromInter(addr, interMemIndex, wordLen)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid or area ~= 'D' then return 0 end
  local D = ensure_link_area(lid, st, 'D')
  for i=0,(wordLen or 0)-1 do
    D[idx+i] = get_word(inter_words, interMemIndex+i)
  end
  return 1
end

--- link.CopyToInter(addr, interMemIndex, wordLen)
function api.link.CopyToInter(addr, interMemIndex, wordLen)
  local lid, st, area, idx = parse_link_addr(addr)
  if not lid or area ~= 'D' then return 0 end
  local D = ensure_link_area(lid, st, 'D')
  for i=0,(wordLen or 0)-1 do
    set_word(inter_words, interMemIndex+i, D[idx+i] or 0)
  end
  return 1
end

local function copy_array_from(src_addr, src_offset, wordLen)
  local from = {}
  if type(src_addr) == 'string' then
    local lid, st, area, idx = parse_link_addr(src_addr)
    if not lid or area ~= 'D' then return nil end
    local D = ensure_link_area(lid, st, 'D')
    for i=0,wordLen-1 do from[i+1] = D[idx+src_offset+i] or 0 end
  elseif type(src_addr) == 'number' then
    for i=0,wordLen-1 do from[i+1] = get_word(inter_words, src_addr+src_offset+i) end
  else
    return nil
  end
  return from
end

local function copy_array_to(dst_addr, dst_offset, data)
  if type(dst_addr) == 'string' then
    local lid, st, area, idx = parse_link_addr(dst_addr)
    if not lid or area ~= 'D' then return 0 end
    local D = ensure_link_area(lid, st, 'D')
    for i=1,#data do D[idx+dst_offset+(i-1)] = data[i] end
    return 1
  elseif type(dst_addr) == 'number' then
    for i=1,#data do set_word(inter_words, dst_addr+dst_offset+(i-1), data[i]) end
    return 1
  end
  return 0
end

--- link.CopyArray(dst_addr, dst_offset, src_addr, src_offset, wordLen)
function api.link.CopyArray(dst_addr, dst_offset, src_addr, src_offset, wordLen)
  if type(wordLen) ~= 'number' or wordLen < 0 then return 0 end
  local data = copy_array_from(src_addr, src_offset or 0, wordLen)
  if not data then return -1 end
  return copy_array_to(dst_addr, dst_offset or 0, data)
end

-- Downloads and passwords are mocked
function api.link.DownloadPLC(comNo, stationNo, diskID, fileName, projectPwd, plcSystemSecurityPwd)
  -- Only parameter validation and presence of file on given disk
  if type(comNo)~='number' or type(stationNo)~='number' or not DISKS[diskID] or type(fileName)~='string' then
    return 0, 'Invalid parameter'
  end
  local path = DISKS[diskID] .. '/' .. fileName
  if not file_exists(path) then return 0, 'File not found' end
  return 1, ''
end

function api.link.DownloadEthPLC(ip, port, stationNo, diskID, fileName, projectPwd, plcSystemSecurityPwd)
  if type(ip)~='string' or type(port)~='number' or type(stationNo)~='number' or not DISKS[diskID] or type(fileName)~='string' then
    return 0, 'Invalid parameter'
  end
  local path = DISKS[diskID] .. '/' .. fileName
  if not file_exists(path) then return 0, 'File not found' end
  return 1, ''
end

function api.link.WritePasswordPLC(comNo, stationNo, oldPwd, newPwd)
  if type(comNo)~='number' or type(stationNo)~='number' then return 0, 'Invalid parameter' end
  -- Store per station mock
  linkState._pwd = linkState._pwd or {}
  linkState._pwd[stationNo] = tostring(newPwd or '')
  return 1, ''
end

function api.link.SetDefaultStationNo(link_number, station_number)
  linkState._defaultStation = linkState._defaultStation or {}
  if type(link_number)~='number' or type(station_number)~='number' then return -1 end
  linkState._defaultStation[link_number] = station_number
  return 1
end

function api.link.SetHMIStationNo(link_number, station_number)
  linkState._hmiStation = linkState._hmiStation or {}
  if type(link_number)~='number' or type(station_number)~='number' then return -1 end
  linkState._hmiStation[link_number] = station_number
  return 1
end

function api.link.CODESYSAppDownload(connMethodID, address, diskID, appFile, showMsgBox, username, password)
  if (connMethodID~=0 and connMethodID~=1) or type(address)~='string' or not DISKS[diskID] or type(appFile)~='string' then
    return 0, 'Invalid parameter'
  end
  local path = DISKS[diskID] .. '/' .. appFile
  if not file_exists(path) then return 0, 'File not found' end
  -- require .CRC alongside
  local crc = path:gsub('%.app$', '.CRC')
  if not file_exists(crc) then return 0, 'CRC file missing' end
  return 1, ''
end

function api.link.CODESYSAppUpload(connMethodID, address, diskID, appFile, showMsgBox, username, password)
  if (connMethodID~=0 and connMethodID~=1) or type(address)~='string' or not DISKS[diskID] or type(appFile)~='string' then
    return 0, 'Invalid parameter'
  end
  -- simulate success creating file on disk
  local path = DISKS[diskID] .. '/' .. appFile
  write_file_all(path, 'MOCK_APP')
  return 1, ''
end

-- ========= api.file ========= --
local open_files = {} -- id -> {path=, mode='rw', pos=}
local next_fh = 1

local function fh_new(path)
  local id = next_fh; next_fh = next_fh + 1
  open_files[id] = { path = path, pos = 0 }
  return id
end

local function disk_path(disk_id, sub)
  local root = DISKS[disk_id]
  if not root then return nil end
  return root .. '/' .. (sub or '')
end

--- file.Open
--- @return integer ret 1/0, integer fileHandle
function api.file.Open(disk_id, file_name, add_utf8_id)
  if not DISKS[disk_id] or type(file_name)~='string' or file_name == '' then
    return 0, -1
  end
  local p = disk_path(disk_id, file_name)
  ensure_dir(p:gsub('/[^/]+$', ''))
  if not file_exists(p) then
    if not write_file_all(p, '') then return 0, -107 end
  end
  local fh = fh_new(p)
  return 1, fh
end

--- file.Read
function api.file.Read(fileHandle, len)
  local h = open_files[fileHandle]
  if not h or type(len)~='number' or len < 0 then return -1, nil end
  local data = read_file_all(h.path) or ''
  local start = h.pos + 1
  local s = data:sub(start, start+len-1)
  h.pos = h.pos + #s
  return #s, s
end

--- file.ReadLine (reads until \n or \r)
function api.file.ReadLine(fileHandle)
  local h = open_files[fileHandle]
  if not h then return -1, nil end
  local data = read_file_all(h.path) or ''
  local start = h.pos + 1
  if start > #data then return -102, nil end
  local i = start
  while i <= #data do
    local c = data:sub(i,i)
    if c == '\n' or c == '\r' then break end
    i = i + 1
  end
  local s = data:sub(start, i-1)
  -- move pos to after line end symbol if exists
  if i <= #data then
    h.pos = i
    -- skip consecutive CR/LF
    while h.pos+1 <= #data do
      local c = data:sub(h.pos+1, h.pos+1)
      if c == '\n' or c == '\r' then h.pos = h.pos + 1 else break end
    end
  else
    h.pos = i
  end
  return #s, s
end

--- file.Write
function api.file.Write(fileHandle, buffer, len)
  local h = open_files[fileHandle]
  if not h or type(len)~='number' or len < 0 then return -1 end
  local data = read_file_all(h.path) or ''
  local start = h.pos + 1
  local before = data:sub(1, start-1)
  local write_chunk = tostring(buffer or ''):sub(1, len)
  local after = data:sub(start+len)
  write_file_all(h.path, before .. write_chunk .. after)
  h.pos = h.pos + #write_chunk
  return #write_chunk
end

--- file.Length
function api.file.Length(fileHandle)
  local h = open_files[fileHandle]
  if not h then return 0, -1 end
  local data = read_file_all(h.path) or ''
  return 1, #data
end

--- file.GetLineCount
function api.file.GetLineCount(fileHandle)
  local h = open_files[fileHandle]
  if not h then return 0, -1 end
  local data = read_file_all(h.path) or ''
  local count = 0
  for _ in data:gmatch('[^\n\r]+') do count = count + 1 end
  return 1, count
end

--- file.Seek
function api.file.Seek(fileHandle, offset, origin)
  local h = open_files[fileHandle]
  if not h then return -1 end
  local data = read_file_all(h.path) or ''
  local base = 0
  if origin == 0 then base = 0
  elseif origin == 1 then base = h.pos
  elseif origin == 2 then base = #data
  else return -1 end
  local newpos = base + (tonumber(offset) or 0)
  if newpos < 0 then newpos = 0 end
  if newpos > #data then newpos = #data end
  h.pos = newpos
  return 1
end

--- file.GetPos
function api.file.GetPos(fileHandle)
  local h = open_files[fileHandle]
  if not h then return -1, -1 end
  return 1, h.pos
end

--- file.GetError (mock: returns 1 when file exists)
function api.file.GetError(fileHandle)
  local h = open_files[fileHandle]
  if not h then return -1 end
  return file_exists(h.path) and 1 or -118
end

--- file.Close
function api.file.Close(fileHandle)
  open_files[fileHandle] = nil
end

--- file.List (HMI disk)
function api.file.List()
  local names = list_dir(DISKS[0])
  return 1, names
end

--- file.Export (txt only)
function api.file.Export(name, disk_id)
  if type(name)~='string' or not DISKS[disk_id] then return 0, -1 end
  if not name:lower():match('%.txt$') then return 0, -111 end
  local src = DISKS[0] .. '/' .. name
  if not file_exists(src) then return 0, -110 end
  local dst = DISKS[disk_id] .. '/' .. name
  if not copy_file(src, dst) then return 0, -111 end
  return 1, 0
end

--- file.Delete
function api.file.Delete(diskNo, fileName)
  if not DISKS[diskNo] or type(fileName)~='string' then return 0, -1, 'Invalid parameter' end
  local p = DISKS[diskNo] .. '/' .. fileName
  if not file_exists(p) then return 0, -110, 'File does not exist' end
  os.remove(p)
  return 1, 0, ''
end

--- file.DeleteDir
function api.file.DeleteDir(diskNo, dirName)
  if not DISKS[diskNo] or type(dirName)~='string' then return 0, -1, 'Invalid parameter' end
  local p = DISKS[diskNo] .. '/' .. dirName
  if lfs_ok then
    local ok, err = lfs.rmdir(p)
    return ok and 1 or 0, ok and 0 or -114, err or ''
  else
    local ok = os.remove(p)
    return ok and 1 or 0, ok and 0 or -114, ok and '' or 'Failed to delete'
  end
end

--- file.ToPDF (mock: generate simple txt-based pdf placeholder)
function api.file.ToPDF(disk_id, srcFileName, pdfFileName, paperSize, fontSize, landscape)
  if not DISKS[disk_id] then return 0, -1 end
  local src = DISKS[disk_id] .. '/' .. srcFileName
  if not file_exists(src) then return 0, -110 end
  local dst = DISKS[disk_id] .. '/' .. pdfFileName
  local content = read_file_all(src) or ''
  write_file_all(dst, 'PDF(placeholder)\n' .. content)
  return 1, 0
end

--- file.ToPrinter (mock: optionally create pdf copy)
function api.file.ToPrinter(disk_id, srcFileName, fontSize, outputPDF)
  if not DISKS[disk_id] then return 0, -1 end
  local src = DISKS[disk_id] .. '/' .. srcFileName
  if not file_exists(src) then return 0, -110 end
  if outputPDF and outputPDF ~= 0 then
    local dst = DISKS[disk_id] .. '/' .. (srcFileName .. '.printed.pdf')
    local content = read_file_all(src) or ''
    write_file_all(dst, 'Printed PDF (placeholder)\n' .. content)
  end
  return 1, 0
end

--- file.ListExternal
function api.file.ListExternal(disk_id, sub_dir)
  if not DISKS[disk_id] then return 0, nil end
  local path = DISKS[disk_id] .. '/' .. (sub_dir or '')
  local names = list_dir(path)
  return (#names>0) and 1 or 0, names
end

--- file.Exist
function api.file.Exist(disk_id, file_name)
  if not DISKS[disk_id] or type(file_name)~='string' then return 0, -1, 'Invalid parameter' end
  local p = DISKS[disk_id] .. '/' .. file_name
  if file_exists(p) then return 1, 0, '' end
  return 0, -110, 'File does not exist'
end

--- file.PDFToPrinter
function api.file.PDFToPrinter(disk_id, srcFileName)
  if not DISKS[disk_id] then return 0, -1 end
  local src = DISKS[disk_id] .. '/' .. srcFileName
  if not file_exists(src) then return 0, -110 end
  return 1, 0
end

--- file.Copy
function api.file.Copy(src_name, src_disk_id, dest_name, dest_disk_id)
  if not DISKS[src_disk_id] or not DISKS[dest_disk_id] then return 0, -1 end
  local src = DISKS[src_disk_id] .. '/' .. src_name
  local dst = DISKS[dest_disk_id] .. '/' .. dest_name
  if not file_exists(src) then return 0, -110 end
  if not copy_file(src, dst) then return 0, -111 end
  return 1, 0
end

--- file.Move
function api.file.Move(src_name, src_disk_id, dest_name, dest_disk_id)
  local r, e = api.file.Copy(src_name, src_disk_id, dest_name, dest_disk_id)
  if r == 1 then
    local src = DISKS[src_disk_id] .. '/' .. src_name
    os.remove(src)
    return 1, 0
  end
  return r, e
end

-- ========= api.fileslot ========= --
-- Stored under FILESLOT_ROOT: FS_<ID>.bin , names under FS_<ID>.name
local function fs_path_id(id)
  return FILESLOT_ROOT .. '/FS_' .. tostring(id) .. '.bin'
end
local function fs_name_path(id)
  return FILESLOT_ROOT .. '/FS_' .. tostring(id) .. '.name'
end

--- fileslot.Read (from FS to memory)
function api.fileslot.Read(FS_ID, FS_Pos, Device, MemIdx, length)
  if type(FS_ID)~='number' or type(FS_Pos)~='number' or type(Device)~='number' or type(MemIdx)~='number' or type(length)~='number' then
    return 0, -1
  end
  local path = fs_path_id(FS_ID)
  local buf = read_file_all(path) or ''
  local slice = buf:sub(FS_Pos+1, FS_Pos+length)
  local words = {}
  for i=1,#slice,2 do
    local lo = slice:byte(i) or 0
    local hi = slice:byte(i+1) or 0
    words[#words+1] = (lo | (hi<<8)) & 0xFFFF
  end
  if Device == 1 then -- inter
    for i=0,#words-1 do set_word(inter_words, MemIdx+i, words[i+1]) end
  elseif Device == 2 then -- static
    for i=0,#words-1 do set_word(static_words, MemIdx+i, words[i+1]) end
  else
    return 0, -1
  end
  return 1, 1
end

--- fileslot.Write (from memory to FS)
function api.fileslot.Write(FS_ID, FS_Pos, Device, MemIdx, length)
  if type(FS_ID)~='number' or type(FS_Pos)~='number' or type(Device)~='number' or type(MemIdx)~='number' or type(length)~='number' then
    return 0, -1
  end
  local path = fs_path_id(FS_ID)
  local buf = read_file_all(path) or ''
  local bytes = {}
  local word_count = length
  for i=0,word_count-1 do
    local w = 0
    if Device == 1 then w = get_word(inter_words, MemIdx+i)
    elseif Device == 2 then w = get_word(static_words, MemIdx+i)
    else return 0, -1 end
    bytes[#bytes+1] = string.char(w & 0xFF, (w>>8)&0xFF)
  end
  local prefix = buf:sub(1, FS_Pos)
  local suffix = ''
  if FS_Pos + #bytes < #buf then
    suffix = buf:sub(FS_Pos + #bytes + 1)
  end
  write_file_all(path, prefix .. table.concat(bytes) .. suffix)
  return 1, 1
end

--- fileslot.ReadValue
function api.fileslot.ReadValue(FS_ID, FS_Pos, Format, value_format)
  local path = fs_path_id(FS_ID)
  local buf = read_file_all(path) or ''
  if Format == 2 then -- WORD
    local lo = buf:byte(FS_Pos+1) or 0
    local hi = buf:byte(FS_Pos+2) or 0
    local w = (lo | (hi<<8)) & 0xFFFF
    if value_format == 'SIGNED' or value_format == 'signed' then w = get_signed16(w) end
    return 1, w
  elseif Format == 3 then -- DWORD
    local b1 = buf:byte(FS_Pos+1) or 0
    local b2 = buf:byte(FS_Pos+2) or 0
    local b3 = buf:byte(FS_Pos+3) or 0
    local b4 = buf:byte(FS_Pos+4) or 0
    local v = b1 | (b2<<8) | (b3<<16) | (b4<<24)
    return 1, v & 0xFFFFFFFF
  end
  return 0, -1
end

--- fileslot.WriteValue
function api.fileslot.WriteValue(FS_ID, FS_Pos, Format, Value)
  local path = fs_path_id(FS_ID)
  local buf = read_file_all(path) or ''
  local write_bytes = ''
  if Format == 2 then
    local w = clamp_word(Value)
    write_bytes = string.char(w & 0xFF, (w>>8)&0xFF)
  elseif Format == 3 then
    local v = to_u32(Value)
    write_bytes = string.char(v & 0xFF, (v>>8)&0xFF, (v>>16)&0xFF, (v>>24)&0xFF)
  else
    return 0, -1
  end
  local prefix = buf:sub(1, FS_Pos)
  local suffix = ''
  if FS_Pos + #write_bytes < #buf then
    suffix = buf:sub(FS_Pos + #write_bytes + 1)
  end
  write_file_all(path, prefix .. write_bytes .. suffix)
  return 1, 1
end

--- fileslot.GetLength
function api.fileslot.GetLength(FS_ID)
  local path = fs_path_id(FS_ID)
  local buf = read_file_all(path) or ''
  return 1, #buf
end

--- fileslot.Remove
function api.fileslot.Remove(FS_ID)
  local path = fs_path_id(FS_ID)
  if file_exists(path) then os.remove(path) end
  local np = fs_name_path(FS_ID)
  if file_exists(np) then os.remove(np) end
  return 1, 1
end

--- fileslot.Import
function api.fileslot.Import(FS_ID, DiskID, ExtFileName)
  local src = DISKS[DiskID]
  if not src then return 0, -106 end
  local srcp = src .. '/' .. ExtFileName
  if not file_exists(srcp) then return 0, -136 end
  local dst = fs_path_id(FS_ID)
  if not copy_file(srcp, dst) then return 0, -63 end
  return 1, 1
end

--- fileslot.Export
function api.fileslot.Export(FS_ID, DiskID, ExtFileName)
  local dst = DISKS[DiskID]
  if not dst then return 0, -106 end
  local src = fs_path_id(FS_ID)
  if not file_exists(src) then return 0, -59 end
  local dstp = dst .. '/' .. ExtFileName
  if not copy_file(src, dstp) then return 0, -63 end
  return 1, 1
end

--- fileslot.SetName
function api.fileslot.SetName(FS_ID, FS_Name)
  if type(FS_ID)~='number' or type(FS_Name)~='string' then return 0, -1 end
  local np = fs_name_path(FS_ID)
  write_file_all(np, FS_Name)
  return 1, 1
end

--- fileslot.GetName
function api.fileslot.GetName(FS_ID)
  local np = fs_name_path(FS_ID)
  local name = read_file_all(np)
  if name then return name, 1 end
  return 0, -84
end

--- fileslot.GetID
function api.fileslot.GetID(FS_Name)
  for f in (lfs_ok and lfs.dir(FILESLOT_ROOT) or function() return function() end end)(FILESLOT_ROOT) do
    if f and f:match('^FS_%d+%.name$') then
      local id = tonumber(f:match('^FS_(%d+)%.name$'))
      if id then
        local np = fs_name_path(id)
        local name = read_file_all(np)
        if name == FS_Name then return id, 1 end
      end
    end
  end
  return 0, -87
end

-- ========= api.ftpc ========= --
local function ftpc_validate(IPAddress, Port, UserName, Password, LocalFileName, RemoteFileName, OverWrite)
  if type(IPAddress)~='string' then return false, -10 end
  if type(Port)~='number' or Port<1 or Port>65535 then return false, -11 end
  if type(UserName)~='string' then return false, -12 end
  if type(Password)~='string' then return false, -13 end
  if type(LocalFileName)~='string' then return false, -14 end
  if type(RemoteFileName)~='string' then return false, -15 end
  if type(OverWrite)~='number' then return false, -16 end
  return true, 0
end

--- ftpc.Download (remote -> local)
function api.ftpc.Download(IPAddress, Port, UserName, Password, LocalFileName, RemoteFileName, OverWrite)
  local ok, err = ftpc_validate(IPAddress, Port, UserName, Password, LocalFileName, RemoteFileName, OverWrite)
  if not ok then return 0, err end
  local src = FTP_REMOTE .. '/' .. RemoteFileName
  if not file_exists(src) then return 0, -26 end
  local dst = LocalFileName
  if dst:match('^/HMI/') then dst = DISKS[0] .. dst:sub(5)
  elseif dst:match('^/FILESLOT/(%d+)$') then dst = fs_path_id(tonumber(dst:match('^/FILESLOT/(%d+)$')))
  elseif dst:match('^/USB/') then dst = DISKS[2] .. dst:sub(5)
  elseif dst:match('^/SD/') then dst = DISKS[3] .. dst:sub(4)
  end
  if file_exists(dst) and OverWrite == 0 then return 0, -25 end
  if not copy_file(src, dst) then return 0, -28 end
  return 1, 0
end

--- ftpc.Upload (local -> remote)
function api.ftpc.Upload(IPAddress, Port, UserName, Password, LocalFileName, RemoteFileName, OverWrite)
  local ok, err = ftpc_validate(IPAddress, Port, UserName, Password, LocalFileName, RemoteFileName, OverWrite)
  if not ok then return 0, err end
  local src = LocalFileName
  if src:match('^/HMI/') then src = DISKS[0] .. src:sub(5)
  elseif src:match('^/FILESLOT/(%d+)$') then src = fs_path_id(tonumber(src:match('^/FILESLOT/(%d+)$')))
  elseif src:match('^/USB/') then src = DISKS[2] .. src:sub(5)
  elseif src:match('^/SD/') then src = DISKS[3] .. src:sub(4)
  end
  if not file_exists(src) then return 0, -24 end
  local dst = FTP_REMOTE .. '/' .. RemoteFileName
  if file_exists(dst) and OverWrite == 0 then return 0, -27 end
  if not copy_file(src, dst) then return 0, -29 end
  return 1, 0
end

-- ========= api.math bit operations (extensions) ========= --
api.math = api.math or {}
api.math.bxor = bxor
api.math.band = band
api.math.bor  = bor
api.math.bnot = bnot
api.math.lshift = lshift
api.math.rshift = rshift

-- ========= api.recipe (simplified but complete surface) ========= --
local recipeState = {
  curNoIdx = 1,
  curGIdx = 0, -- 0 for 16-bit, 1..255 for 32-bit
  R16 = {}, -- index -> word
  R32 = {}, -- group -> { index -> dword/float }
  -- Enhanced
  en = {
    curNoName = 'NO1',
    curGName = 'GRP1',
    curNoIdx = 0,
    curGIdx = 0,
    W = {}, D = {}, F = {}, S = {}, Q = {}, -- per index
  }
}

-- getters
function api.recipe.GetCurRcpNoIndex() return 1, recipeState.curNoIdx end
function api.recipe.GetCurRcpGIndex() return 1, recipeState.curGIdx end
function api.recipe.GetRcpWord(index)
  return 1, (recipeState.R16[index] or 0) & 0xFFFF
end
function api.recipe.GetRcpDWord(index)
  local g = recipeState.curGIdx
  recipeState.R32[g] = recipeState.R32[g] or {}
  local v = recipeState.R32[g][index] or 0
  return 1, to_u32(v)
end
function api.recipe.GetRcpFloat(index)
  local g = recipeState.curGIdx
  recipeState.R32[g] = recipeState.R32[g] or {}
  local v = recipeState.R32[g][index] or 0
  return 1, tonumber(v) or 0
end

function api.recipe.GetCurEnRcpNoName() return 1, recipeState.en.curNoName end
function api.recipe.GetCurEnRcpGName() return 1, recipeState.en.curGName end
function api.recipe.GetCurEnRcpNoIndex() return 1, recipeState.en.curNoIdx end
function api.recipe.GetCurEnRcpGIndex() return 1, recipeState.en.curGIdx end

function api.recipe.GetEnRcpWord(index) return 1, (recipeState.en.W[index] or 0) & 0xFFFF end
function api.recipe.GetEnRcpDWord(index) return 1, to_u32(recipeState.en.D[index] or 0) end
function api.recipe.GetEnRcpFloat(index) return 1, tonumber(recipeState.en.F[index] or 0) end
function api.recipe.GetEnRcpAscii(index) return 1, tostring(recipeState.en.S[index] or '') end
function api.recipe.GetEnRcpDouble(index) return 1, tonumber(recipeState.en.Q[index] or 0) end

-- setters
function api.recipe.SetRcpWord(index, word)
  recipeState.R16[index] = clamp_word(word); return 1
end
function api.recipe.SetRcpDWord(index, dword)
  local g = recipeState.curGIdx
  recipeState.R32[g] = recipeState.R32[g] or {}
  recipeState.R32[g][index] = to_u32(dword); return 1
end
function api.recipe.SetRcpFloat(index, f)
  local g = recipeState.curGIdx
  recipeState.R32[g] = recipeState.R32[g] or {}
  recipeState.R32[g][index] = tonumber(f) or 0; return 1
end

function api.recipe.SetCurEnRcpNoName(newName) recipeState.en.curNoName = tostring(newName or '') return 1 end
function api.recipe.SetCurEnRcpGName(newName) recipeState.en.curGName = tostring(newName or '') return 1 end

function api.recipe.SetEnRcpWord(index, word) recipeState.en.W[index] = clamp_word(word) return 1 end
function api.recipe.SetEnRcpDWord(index, dword) recipeState.en.D[index] = to_u32(dword) return 1 end
function api.recipe.SetEnRcpFloat(index, f) recipeState.en.F[index] = tonumber(f) or 0 return 1 end
function api.recipe.SetEnRcpAscii(index, str, len)
  recipeState.en.S[index] = tostring(str or ''):sub(1, tonumber(len) or 0)
  return 1
end
function api.recipe.SetEnRcpDouble(index, d) recipeState.en.Q[index] = tonumber(d) or 0 return 1 end

function api.recipe.ChangeRcpNoIndex(noIdx) recipeState.curNoIdx = tonumber(noIdx) or 0 return 1 end
function api.recipe.ChangeRcpGIndex(gIdx) recipeState.curGIdx = tonumber(gIdx) or 0 return 1 end
function api.recipe.ChangeEnRcpNoIndex(noIdx) recipeState.en.curNoIdx = tonumber(noIdx) or 0 return 1 end
function api.recipe.ChangeEnRcpGIndex(gIdx) recipeState.en.curGIdx = tonumber(gIdx) or 0 return 1 end

-- ========= api.screen ========= --
local opened_screens = {}
function api.screen.Open(screen_id)
  opened_screens[screen_id] = true; return 1
end
function api.screen.CloseSub(screen_id)
  opened_screens[screen_id] = nil; return 1
end
function api.screen.IsOpened(screen_id)
  return opened_screens[screen_id] and 1 or 0
end
function api.screen.Capture(disk_ID)
  local root = DISKS[disk_ID]
  if not root then return 0 end
  local name = string.format('capture_%d.txt', os.time())
  write_file_all(root .. '/' .. name, 'SCREEN CAPTURE PLACEHOLDER')
  return 1
end

-- ========= api.string extensions ========= --
--- string.split
function api.string.split(src, sep)
  local t = {}
  if src == nil or sep == nil or sep == '' then return t end
  local pattern = string.format('([^%s]+)', sep:gsub('([^%w])','%%%1'))
  for s in tostring(src):gmatch(pattern) do table.insert(t, s) end
  return t
end

--- string.trim (remove leading/trailing spaces)
function api.string.trim(s)
  s = tostring(s or '')
  return (s:gsub('^%s+', ''):gsub('%s+$', ''))
end

-- ========= api.sys ========= --
local sys_state = { start = os.clock(), smtpEnabled = false }

function api.sys.Sleep(ms)
  -- no-op in mock
end

function api.sys.GetTick()
  -- milliseconds since load
  return math.floor((os.clock() - sys_state.start) * 1000)
end

function api.sys.GetInterParam(paraName)
  -- mock a few values
  local params = {
    ['MODEL'] = 'MOCK-HMI',
    ['FW_VER'] = '1.0.0',
  }
  return params[paraName], params[paraName] and 1 or 0
end

function api.sys.BuzzerOn()
  return 1
end

function api.sys.GetDate()
  local t = os.date('*t')
  return t.year, t.month, t.day, ((t.wday-2)%7)
end

function api.sys.GetDateString()
  local t = os.date('*t')
  return string.format('%04d/%02d/%02d', t.year, t.month, t.day)
end

function api.sys.GetDays(year, month, day)
  local base = os.time{year=1970, month=1, day=1, hour=0}
  local dt = os.time{year=year, month=month, day=day, hour=0}
  if not dt then return nil end
  return math.floor((dt - base)/86400)
end

function api.sys.GetSecs(hour, minute, second)
  return (hour or 0)*3600 + (minute or 0)*60 + (second or 0)
end

function api.sys.GetTime()
  local t = os.date('*t')
  return t.hour, t.min, t.sec
end

function api.sys.ToDate(days)
  local base = os.time{year=1970, month=1, day=1, hour=0}
  local dt = base + (days or 0)*86400
  local t = os.date('*t', dt)
  return t.year, t.month, t.day
end

function api.sys.ToTime(secs)
  secs = secs or 0
  local h = math.floor(secs/3600)
  local m = math.floor((secs%3600)/60)
  local s = secs%60
  return h, m, s
end

function api.sys.GetDiskSpace(disk_id)
  if not DISKS[disk_id] then return -1 end
  local total = 1024 -- MB mock
  local used = 0
  -- naive: count file sizes in bytes -> MB
  if lfs_ok then
    for f in lfs.dir(DISKS[disk_id]) do
      if f ~= '.' and f ~= '..' then
        local ap = DISKS[disk_id] .. '/' .. f
        local a = lfs.attributes(ap)
        if a and a.mode == 'file' then used = used + a.size end
      end
    end
  end
  local free = total - math.floor(used/(1024*1024))
  if free < 0 then free = 0 end
  return 1, total, free
end

-- helper to enable SMTP for mail mocks
function api.sys._EnableSMTP(v)
  sys_state.smtpEnabled = (v and v~=0) and true or false
end

-- ========= api.com ========= --
local com_ports = {} -- com_num -> {open=true, rx='', tx=''}

function api.com.Open(com_num, interface, databits, parity, stopbits, baudrate, flowcontrol)
  com_ports[com_num] = {open=true, rx='', tx=''}
  return 1
end

function api.com.ReadChars(com_num, len, timeout)
  local p = com_ports[com_num]
  if not p or not p.open then return -100, '' end
  local s = p.rx:sub(1, len)
  p.rx = p.rx:sub(#s+1)
  return #s, s
end

function api.com.WriteChars(com_num, buffer, len, timeout)
  local p = com_ports[com_num]
  if not p or not p.open then return -100 end
  local s = tostring(buffer or ''):sub(1, len)
  p.tx = p.tx .. s
  return #s
end

function api.com.ClearBuffer(com_num, clear_type)
  local p = com_ports[com_num]
  if not p or not p.open then return -100 end
  if clear_type == 0 or clear_type == nil then p.rx='' elseif clear_type == 1 then p.tx='' else p.rx=''; p.tx='' end
  return 1
end

function api.com.Close(com_num)
  local p = com_ports[com_num]
  if not p then return -1 end
  p.open = false
  return 1
end

function api.com.StationOn(com_num, station) return 1 end
function api.com.StationOff(com_num, station) return 1 end
function api.com.GetStatus(com_num)
  local p = com_ports[com_num]
  if not p then return -100 end
  return p.open and 1 or -101
end

function api.com.StationCheck(com_num, station)
  local p = com_ports[com_num]
  if not p or not p.open then return 0 end
  return 1
end

function api.com.CheckAlive(modbus_mode, com_num, interface, databits, parity, stopbits, baudrate, flowcontrol, station, timeout)
  -- simple validation
  if not com_ports[com_num] then return -101 end
  return 1
end

-- ========= api.tcp ========= --
local tcp_sockets = {} -- id -> {open=true, rx='', tx=''}
local TCP_MAX = 8

function api.tcp.Open(ip, port)
  for i=1,TCP_MAX do
    if not tcp_sockets[i] or not tcp_sockets[i].open then
      tcp_sockets[i] = {open=true, rx='', tx=''}
      return i
    end
  end
  return -145
end

function api.tcp.Read(socket, len, timeout)
  local s = tcp_sockets[socket]
  if not s or not s.open then return -100, '' end
  local d = s.rx:sub(1, len)
  s.rx = s.rx:sub(#d+1)
  return #d, d
end

function api.tcp.Write(socket, buffer, len, timeout)
  local s = tcp_sockets[socket]
  if not s or not s.open then return -100 end
  local b = tostring(buffer or ''):sub(1, len)
  s.tx = s.tx .. b
  return 1
end

function api.tcp.Close(socket)
  local s = tcp_sockets[socket]
  if not s then return -100 end
  s.open = false
  return 1
end

function api.tcp.GetMaxCount() return TCP_MAX end
function api.tcp.GetRunCount()
  local c = 0
  for i=1,TCP_MAX do if tcp_sockets[i] and tcp_sockets[i].open then c=c+1 end end
  return c
end
function api.tcp.GetStatus(socket)
  local s = tcp_sockets[socket]
  return (s and s.open) and 1 or 0
end

-- ========= api.udp ========= --
local udp_sockets = {} -- id -> {open=true, rx='', tx='', ip=, port=, local_port=}
local UDP_MAX = 8

function api.udp.Open(ip, port, local_port)
  for i=1,UDP_MAX do
    if not udp_sockets[i] or not udp_sockets[i].open then
      udp_sockets[i] = {open=true, rx='', tx='', ip=ip, port=port, local_port=local_port}
      return i
    end
  end
  return -145
end

function api.udp.Read(socket, len, timeout)
  local s = udp_sockets[socket]
  if not s or not s.open then return -100, '' end
  local d = s.rx:sub(1, len)
  s.rx = s.rx:sub(#d+1)
  return #d, d
end

function api.udp.Write(socket, buffer, len, timeout)
  local s = udp_sockets[socket]
  if not s or not s.open then return -100 end
  local b = tostring(buffer or ''):sub(1, len)
  s.tx = s.tx .. b
  return 1
end

function api.udp.Close(socket)
  local s = udp_sockets[socket]
  if not s then return -100 end
  s.open = false
  return 1
end

function api.udp.GetMaxCount() return UDP_MAX end
function api.udp.GetRunCount()
  local c = 0
  for i=1,UDP_MAX do if udp_sockets[i] and udp_sockets[i].open then c=c+1 end end
  return c
end
function api.udp.GetStatus(socket)
  local s = udp_sockets[socket]
  return (s and s.open) and 1 or 0
end

-- ========= api.text ========= --
--- Convert GBK to UTF-8 (mock: passthrough)
function api.text.GbkToUtf8(ascii_string, ascii_len)
  local s = tostring(ascii_string or ''):sub(1, ascii_len or #ascii_string)
  return #s, s -- no real conversion
end

-- ========= api.util ========= --
--- util.Crc16Modbus
function api.util.Crc16Modbus(str, strLen, initValue)
  local crc = (initValue or 0xFFFF) & 0xFFFF
  local n = math.min(#str, tonumber(strLen) or #str)
  for i=1,n do
    crc = band(crc ~ (str:byte(i) or 0), 0xFFFF)
    for _=1,8 do
      local lsb = band(crc, 1)
      crc = rshift(crc, 1)
      if lsb == 1 then crc = band(crc ~ 0xA001, 0xFFFF) end
    end
  end
  return crc
end

-- ========= api.convert ========= --
function api.convert.IntToFloat(iVal)
  local v = to_u32(tonumber(iVal) or 0)
  local bytes = string.char(v & 0xFF, (v>>8)&0xFF, (v>>16)&0xFF, (v>>24)&0xFF)
  local f = unpack_float(bytes)
  return f, 1
end

function api.convert.ToNum(str)
  local n = tonumber(str)
  if n == nil then return 0, 0 end
  return n, 1
end

-- ========= api.account ========= --
local users = {} -- name -> {password=, level=0..?, locked=false, userExpiredDays=0, pwdExpiredDays=0}
local current_login = { name=nil, level=0 }

function api.account.Add(name, password, level)
  if type(name)~='string' or type(password)~='string' or type(level)~='number' then return 0 end
  users[name] = {password=password, level=level, locked=false, userExpiredDays=0, pwdExpiredDays=0}
  return 1
end

function api.account.Delete(name)
  if users[name] then users[name] = nil; return 1 end
  return 0
end

function api.account.ChangeName(srcName, newName)
  if users[srcName] and type(newName)=='string' then users[newName]=users[srcName]; users[srcName]=nil; return 1 end
  return 0
end

function api.account.ChangePassword(Name, newPassword)
  if users[Name] and type(newPassword)=='string' then users[Name].password = newPassword; return 1 end
  return 0
end

function api.account.ChangeLevel(name, newLevel)
  if users[name] and type(newLevel)=='number' then users[name].level = newLevel; return 1 end
  return 0
end

function api.account.GetPassword(name)
  if users[name] then return 1, users[name].password end
  return 0, ''
end

function api.account.GetLevel(name)
  if users[name] then return 1, users[name].level end
  return 0, 0
end

function api.account.GetCurrentLogin()
  if current_login.name then return 1, current_login.name, current_login.level end
  return 0, '', 0
end

function api.account.IsExist(name)
  return users[name] and 1 or 0
end

function api.account.Login(name, password)
  local u = users[name]
  if not u then return 0 end
  if u.locked then return 0 end
  if u.password == password then current_login.name=name; current_login.level=u.level; return 1 end
  return 0
end

function api.account.ResetLockStatus(name)
  if users[name] then users[name].locked = false; return 1 end
  return 0
end

function api.account.ChangeUserExpiredDays(name, expiredDays)
  if users[name] then users[name].userExpiredDays = tonumber(expiredDays) or 0; return 1 end
  return 0
end

function api.account.ChangePwdExpiredDays(name, expiredDays)
  if users[name] then users[name].pwdExpiredDays = tonumber(expiredDays) or 0; return 1 end
  return 0
end

function api.account.GetStatus(name)
  if users[name] then return users[name].locked and 1 or 0 end
  return -1
end

function api.account.GetLockedList()
  local list = {}
  for n,u in pairs(users) do if u.locked then table.insert(list, n) end end
  return 1, list
end

-- ========= api.mail ========= --
local mail_state = { status = 0 }

function api.mail.Status()
  return mail_state.status
end

local function mail_require_smtp()
  if not sys_state.smtpEnabled then return false, -121 end
  return true
end

function api.mail.Send(receiver, subject, content)
  local ok, err = mail_require_smtp(); if not ok then return 0, err end
  mail_state.status = 1
  return 1, 0
end

local function mail_zip_placeholder(path, password)
  local out = path .. '.zip'
  write_file_all(out, 'ZIP (placeholder) of ' .. (path or '') .. '\nPASSWORD:' .. tostring(password or ''))
  return out
end

function api.mail.SendFile(receiver, subject, content, disk_id, file_path, password)
  local ok, err = mail_require_smtp(); if not ok then return 0, err end
  if not DISKS[disk_id] then return 0, -106 end
  local p = DISKS[disk_id] .. '/' .. file_path
  if not file_exists(p) then return 0, -110 end
  local zip = mail_zip_placeholder(p, password)
  if not file_exists(zip) then return 0, -122 end
  mail_state.status = 1
  return 1, 0
end

function api.mail.SendAlarm(receiver, subject, content, password)
  local ok, err = mail_require_smtp(); if not ok then return 0, err end
  -- create mock alarm csv
  local alarm = DISKS[0] .. '/alarm.csv'
  write_file_all(alarm, 'time,id,text\n')
  local zip = mail_zip_placeholder(alarm, password)
  if not file_exists(zip) then return 0, -122 end
  mail_state.status = 1
  return 1, 0
end

function api.mail.SendHistory(bufferNo, dayRange, receiver, subject, content, password)
  local ok, err = mail_require_smtp(); if not ok then return 0, err end
  if type(bufferNo)~='number' or bufferNo < 0 then return 0, -129 end
  if type(dayRange)~='number' or dayRange < 0 or dayRange > 7 then return 0, -130 end
  local hist = DISKS[0] .. '/history_'..bufferNo..'.csv'
  write_file_all(hist, 'time,value\n')
  local zip = mail_zip_placeholder(hist, password)
  if not file_exists(zip) then return 0, -131 end
  mail_state.status = 1
  return 1, 0
end

-- ========= api.draw ========= --
local draw_state = { antialias=false, items={} }

function api.draw.Point(x, y, color)
  table.insert(draw_state.items, {type='point', x=x, y=y, color=color})
  return 1
end
function api.draw.Line(x1,y1,x2,y2,color,penWidth)
  table.insert(draw_state.items, {type='line', x1=x1,y1=y1,x2=x2,y2=y2,color=color,w=penWidth})
  return 1
end
function api.draw.Rect(x,y,w,h,color)
  table.insert(draw_state.items, {type='rect', x=x,y=y,w=w,h=h,color=color})
  return 1
end
function api.draw.Ellipse(x,y,w,h,color)
  table.insert(draw_state.items, {type='ellipse', x=x,y=y,w=w,h=h,color=color})
  return 1
end
function api.draw.Clear()
  draw_state.items = {}
  return 1
end
function api.draw.SetAntialiasing(flag)
  draw_state.antialias = (flag and flag~=0) and true or false
  return 1
end

-- ========= Return module ========= --
return api
