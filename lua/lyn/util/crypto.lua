-- Pure-Lua/LuaJIT cryptographic utilities: SHA-256, SHA-1, HMAC-SHA256, PBKDF2-HMAC-SHA256,
-- Base64/Base64URL, CSPRNG random bytes, constant-time equality, and UUIDv4.
local bit = require("bit")
local ffi = require("ffi")

local band, bor, bxor, bnot, rshift, lshift, ror, rol =
  bit.band, bit.bor, bit.bxor, bit.bnot, bit.rshift, bit.lshift, bit.ror, bit.rol

local M = {}

local has_arc4random = false
if jit and jit.os == "OSX" then
  pcall(ffi.cdef, "void arc4random_buf(void *buf, size_t nbytes);")
  has_arc4random = pcall(function() return ffi.C.arc4random_buf end)
end

-- Hex conversion
function M.to_hex(bin)
  return (bin:gsub(".", function(c)
    return string.format("%02x", c:byte())
  end))
end

function M.from_hex(hex)
  if type(hex) ~= "string" or (#hex % 2) ~= 0 or not hex:match("^[0-9a-fA-F]*$") then
    return nil, "invalid hex string"
  end
  return (hex:gsub("..", function(cc)
    return string.char(tonumber(cc, 16))
  end))
end

-- Constant-time equality
function M.timing_safe_equal(a, b)
  if type(a) ~= "string" or type(b) ~= "string" then
    return false
  end
  if #a ~= #b then
    return false
  end
  local diff = 0
  for i = 1, #a do
    diff = bor(diff, bxor(a:byte(i), b:byte(i)))
  end
  return diff == 0
end

-- CSPRNG random bytes
function M.random_bytes(n)
  n = tonumber(n) or 32
  if n <= 0 then return "" end
  if has_arc4random then
    local buf = ffi.new("uint8_t[?]", n)
    ffi.C.arc4random_buf(buf, n)
    return ffi.string(buf, n)
  end
  local fh = assert(io.open("/dev/urandom", "rb"), "Unable to open /dev/urandom")
  local data = fh:read(n)
  fh:close()
  assert(data and #data == n, "Short read from /dev/urandom")
  return data
end

function M.random_hex(byte_len)
  return M.to_hex(M.random_bytes(byte_len or 16))
end

function M.uuid4()
  local b = { M.random_bytes(16):byte(1, 16) }
  b[7] = bor(band(b[7], 0x0f), 0x40)
  b[9] = bor(band(b[9], 0x3f), 0x80)
  return string.format(
    "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
    b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8],
    b[9], b[10], b[11], b[12], b[13], b[14], b[15], b[16]
  )
end

-- Base64 & Base64URL
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_REV = {}
for i = 1, #B64 do
  B64_REV[B64:byte(i)] = i - 1
end

function M.base64_encode(data)
  local out = {}
  local len = #data
  local idx = 1
  for i = 1, len, 3 do
    local a = data:byte(i)
    local b = data:byte(i + 1)
    local c = data:byte(i + 2)
    local n = lshift(a, 16) + lshift(b or 0, 8) + (c or 0)
    local c1 = band(rshift(n, 18), 63) + 1
    local c2 = band(rshift(n, 12), 63) + 1
    local c3 = b and (band(rshift(n, 6), 63) + 1) or nil
    local c4 = c and (band(n, 63) + 1) or nil
    out[idx] = B64:sub(c1, c1) .. B64:sub(c2, c2) .. (c3 and B64:sub(c3, c3) or "=") .. (c4 and B64:sub(c4, c4) or "=")
    idx = idx + 1
  end
  return table.concat(out)
end

function M.base64_decode(str)
  if type(str) ~= "string" then return nil end
  str = str:gsub("%s+", "")
  if (#str % 4) ~= 0 then return nil end
  local out = {}
  local idx = 1
  for i = 1, #str, 4 do
    local a, b, c, d = str:byte(i, i + 3)
    local va, vb = B64_REV[a], B64_REV[b]
    if not va or not vb then return nil end
    local vc = (c == 61) and nil or B64_REV[c]
    local vd = (d == 61) and nil or B64_REV[d]
    if (c ~= 61 and not vc) or (d ~= 61 and not vd) then return nil end
    local n = lshift(va, 18) + lshift(vb, 12) + lshift(vc or 0, 6) + (vd or 0)
    out[idx] = string.char(band(rshift(n, 16), 255))
    idx = idx + 1
    if vc ~= nil then
      out[idx] = string.char(band(rshift(n, 8), 255))
      idx = idx + 1
    end
    if vd ~= nil then
      out[idx] = string.char(band(n, 255))
      idx = idx + 1
    end
  end
  return table.concat(out)
end

function M.base64url_encode(data)
  return (M.base64_encode(data):gsub("%+", "-"):gsub("/", "_"):gsub("=+$", ""))
end

function M.base64url_decode(str)
  if type(str) ~= "string" then return nil end
  local s = str:gsub("-", "+"):gsub("_", "/")
  local pad = (4 - (#s % 4)) % 4
  if pad > 0 then s = s .. string.rep("=", pad) end
  return M.base64_decode(s)
end

-- FIPS 180-4 SHA-256
local SHA256_K = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function u32_be(n)
  return string.char(
    band(rshift(n, 24), 0xff),
    band(rshift(n, 16), 0xff),
    band(rshift(n, 8), 0xff),
    band(n, 0xff)
  )
end

function M.sha256_raw(msg)
  msg = tostring(msg)
  local bit_len = #msg * 8
  local pad_len = (55 - (#msg % 64)) % 64
  local hi = math.floor(bit_len / 4294967296)
  local lo = bit_len % 4294967296
  local padded = msg .. "\128" .. string.rep("\0", pad_len) .. u32_be(hi) .. u32_be(lo)

  local h0, h1, h2, h3 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
  local h4, h5, h6, h7 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
  local w = {}

  for offset = 1, #padded, 64 do
    for i = 0, 15 do
      local p = offset + i * 4
      local b1, b2, b3, b4 = padded:byte(p, p + 3)
      w[i + 1] = bor(lshift(b1, 24), lshift(b2, 16), lshift(b3, 8), b4)
    end
    for i = 17, 64 do
      local v15 = w[i - 15]
      local s0 = bxor(ror(v15, 7), ror(v15, 18), rshift(v15, 3))
      local v2 = w[i - 2]
      local s1 = bxor(ror(v2, 17), ror(v2, 19), rshift(v2, 10))
      w[i] = bit.tobit(w[i - 16] + s0 + w[i - 7] + s1)
    end

    local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
    for i = 1, 64 do
      local S1 = bxor(ror(e, 6), ror(e, 11), ror(e, 25))
      local ch = bxor(band(e, f), band(bnot(e), g))
      local temp1 = bit.tobit(h + S1 + ch + SHA256_K[i] + w[i])
      local S0 = bxor(ror(a, 2), ror(a, 13), ror(a, 22))
      local maj = bxor(band(a, b), band(a, c), band(b, c))
      local temp2 = bit.tobit(S0 + maj)
      h = g
      g = f
      f = e
      e = bit.tobit(d + temp1)
      d = c
      c = b
      b = a
      a = bit.tobit(temp1 + temp2)
    end

    h0 = bit.tobit(h0 + a)
    h1 = bit.tobit(h1 + b)
    h2 = bit.tobit(h2 + c)
    h3 = bit.tobit(h3 + d)
    h4 = bit.tobit(h4 + e)
    h5 = bit.tobit(h5 + f)
    h6 = bit.tobit(h6 + g)
    h7 = bit.tobit(h7 + h)
  end

  return u32_be(h0) .. u32_be(h1) .. u32_be(h2) .. u32_be(h3)
    .. u32_be(h4) .. u32_be(h5) .. u32_be(h6) .. u32_be(h7)
end

function M.sha256(msg)
  return M.to_hex(M.sha256_raw(msg))
end

-- SHA-1 (for lockfile keys & standard compat)
function M.sha1_raw(msg)
  msg = tostring(msg)
  local bit_len = #msg * 8
  local pad_len = (55 - (#msg % 64)) % 64
  local hi = math.floor(bit_len / 4294967296)
  local lo = bit_len % 4294967296
  local padded = msg .. "\128" .. string.rep("\0", pad_len) .. u32_be(hi) .. u32_be(lo)

  local h0, h1, h2, h3, h4 = 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0
  local w = {}

  for offset = 1, #padded, 64 do
    for i = 0, 15 do
      local p = offset + i * 4
      local b1, b2, b3, b4 = padded:byte(p, p + 3)
      w[i + 1] = bor(lshift(b1, 24), lshift(b2, 16), lshift(b3, 8), b4)
    end
    for i = 17, 80 do
      w[i] = rol(bxor(w[i - 3], w[i - 8], w[i - 14], w[i - 16]), 1)
    end
    local a, b, c, d, e = h0, h1, h2, h3, h4
    for i = 1, 80 do
      local f, k
      if i <= 20 then
        f = bor(band(b, c), band(bnot(b), d))
        k = 0x5A827999
      elseif i <= 40 then
        f = bxor(b, c, d)
        k = 0x6ED9EBA1
      elseif i <= 60 then
        f = bor(band(b, c), band(b, d), band(c, d))
        k = 0x8F1BBCDC
      else
        f = bxor(b, c, d)
        k = 0xCA62C1D6
      end
      local temp = bit.tobit(rol(a, 5) + f + e + k + w[i])
      e = d; d = c; c = rol(b, 30); b = a; a = temp
    end
    h0 = bit.tobit(h0 + a)
    h1 = bit.tobit(h1 + b)
    h2 = bit.tobit(h2 + c)
    h3 = bit.tobit(h3 + d)
    h4 = bit.tobit(h4 + e)
  end
  return u32_be(h0) .. u32_be(h1) .. u32_be(h2) .. u32_be(h3) .. u32_be(h4)
end

function M.sha1(msg)
  return M.to_hex(M.sha1_raw(msg))
end

-- RFC 2104 HMAC-SHA256
function M.hmac_sha256_raw(key, msg)
  key = tostring(key)
  msg = tostring(msg)
  if #key > 64 then
    key = M.sha256_raw(key)
  end
  if #key < 64 then
    key = key .. string.rep("\0", 64 - #key)
  end
  local ipad, opad = {}, {}
  for i = 1, 64 do
    local b = key:byte(i)
    ipad[i] = string.char(bxor(b, 0x36))
    opad[i] = string.char(bxor(b, 0x5c))
  end
  return M.sha256_raw(table.concat(opad) .. M.sha256_raw(table.concat(ipad) .. msg))
end

function M.hmac_sha256(key, msg)
  return M.to_hex(M.hmac_sha256_raw(key, msg))
end

-- OpenSSL's libcrypto (PKCS5_PBKDF2_HMAC) when it can be loaded: ~30x faster than pure Lua, which makes 600k
-- iterations practical. macOS's /usr/lib/libcrypto.dylib aborts the process when loaded, so only Homebrew/MacPorts
-- paths are tried there. Set LYN_LIBCRYPTO to a path, or "none" to force pure Lua.
local libcrypto = nil
local libcrypto_tried = false
local function load_libcrypto()
  if libcrypto_tried then return libcrypto end
  libcrypto_tried = true
  local env = os.getenv("LYN_LIBCRYPTO")
  if env == "none" then return nil end
  local names
  if jit and jit.os == "OSX" then
    names = {
      "/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib", "/opt/homebrew/lib/libcrypto.3.dylib",
      "/usr/local/opt/openssl@3/lib/libcrypto.3.dylib", "/usr/local/lib/libcrypto.3.dylib",
      "/opt/local/lib/libcrypto.3.dylib",
    }
  else
    names = { "libcrypto.so.3", "libcrypto.so.1.1", "libcrypto.so" }
  end
  if env and env ~= "" then table.insert(names, 1, env) end
  pcall(ffi.cdef, [[
    typedef struct evp_md_st EVP_MD;
    const EVP_MD *EVP_sha256(void);
    int PKCS5_PBKDF2_HMAC(const char *pass, int passlen, const unsigned char *salt, int saltlen, int iter,
                          const EVP_MD *digest, int keylen, unsigned char *out);
  ]])
  for _, n in ipairs(names) do
    local ok, lib = pcall(ffi.load, n)
    if ok and pcall(function() return lib.PKCS5_PBKDF2_HMAC end) then
      libcrypto = lib
      return lib
    end
  end
  return nil
end

function M.has_native_pbkdf2()
  return load_libcrypto() ~= nil
end

-- RFC 2898 PBKDF2-HMAC-SHA256
function M.pbkdf2_sha256(password, salt, iterations, dk_len)
  iterations = iterations or 10000
  dk_len = dk_len or 32
  local lib = load_libcrypto()
  if lib then
    local out = ffi.new("unsigned char[?]", dk_len)
    local rc = lib.PKCS5_PBKDF2_HMAC(password, #password, salt, #salt, iterations, lib.EVP_sha256(), dk_len, out)
    if rc == 1 then return ffi.string(out, dk_len) end
  end
  if iterations >= 100000 and not M._warned_slow_pbkdf2 then
    M._warned_slow_pbkdf2 = true
    io.stderr:write("[lyn] libcrypto not found: PBKDF2 runs in pure Lua (~5 s per password hash at 600k iterations). "
      .. "Install OpenSSL (libcrypto) or set LYN_LIBCRYPTO.\n")
  end
  return M.pbkdf2_sha256_lua(password, salt, iterations, dk_len)
end

function M.pbkdf2_sha256_lua(password, salt, iterations, dk_len)
  iterations = iterations or 10000
  dk_len = dk_len or 32
  local blocks = math.ceil(dk_len / 32)
  local out = {}
  for i = 1, blocks do
    local u = M.hmac_sha256_raw(password, salt .. u32_be(i))
    local acc = { u:byte(1, 32) }
    for _ = 2, iterations do
      u = M.hmac_sha256_raw(password, u)
      for j = 1, 32 do
        acc[j] = bxor(acc[j], u:byte(j))
      end
    end
    local chars = {}
    for j = 1, 32 do chars[j] = string.char(acc[j]) end
    out[i] = table.concat(chars)
  end
  return table.concat(out):sub(1, dk_len)
end

-- Password hashing using PBKDF2-HMAC-SHA256 ($lyn$pbkdf2-sha256$iters$salt_b64$hash_b64)
-- 600,000 iterations (OWASP 2023 for PBKDF2-HMAC-SHA256, H-15). Stored hashes with fewer iterations still verify and
-- are upgraded on the next successful login (Auth.attempt). Verify refuses iteration counts above MAX_PBKDF2_ITERS
-- and derived keys outside 16..64 bytes, so a tampered hash can't make a login burn minutes of CPU.
M.DEFAULT_PBKDF2_ITERS = 600000
M.MAX_PBKDF2_ITERS = 5000000

function M.password_hash(password, iterations)
  local iters = math.floor(tonumber(iterations) or M.DEFAULT_PBKDF2_ITERS)
  if iters < 1 or iters > M.MAX_PBKDF2_ITERS then
    error("PBKDF2 iterations must be between 1 and " .. M.MAX_PBKDF2_ITERS, 2)
  end
  local salt = M.random_bytes(16)
  local dk = M.pbkdf2_sha256(tostring(password), salt, iters, 32)
  return string.format("$lyn$pbkdf2-sha256$%d$%s$%s", iters, M.base64url_encode(salt), M.base64url_encode(dk))
end

function M.password_verify(password, encoded)
  if type(password) ~= "string" or type(encoded) ~= "string" then
    return false
  end
  local iters_s, salt_b64, dk_b64 = encoded:match("^%$lyn%$pbkdf2%-sha256%$(%d+)%$([A-Za-z0-9_%-]+)%$([A-Za-z0-9_%-]+)$")
  if not iters_s then return false end
  local iters = tonumber(iters_s)
  local salt = M.base64url_decode(salt_b64)
  local expected = M.base64url_decode(dk_b64)
  if not iters or iters < 1 or iters > M.MAX_PBKDF2_ITERS or not salt or not expected then return false end
  if #expected < 16 or #expected > 64 or #salt < 8 or #salt > 64 then return false end
  local actual = M.pbkdf2_sha256(password, salt, iters, #expected)
  return M.timing_safe_equal(actual, expected)
end

function M.password_needs_rehash(encoded, iterations)
  local target = iterations or M.DEFAULT_PBKDF2_ITERS
  local iters_s = type(encoded) == "string" and encoded:match("^%$lyn%$pbkdf2%-sha256%$(%d+)%$")
  if not iters_s then return true end
  return tonumber(iters_s) < target
end

return M
