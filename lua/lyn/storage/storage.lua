-- Storage facade managing named local & S3 disks plus isolated fake disks for testing.
local LocalDisk = require("lyn.storage.local_disk")
local S3Disk = require("lyn.storage.s3_disk")
local fs = require("lyn.util.fs")
local crypto = require("lyn.util.crypto")

local M = {}

local disks = {}
local default_disk = "local"
local temp_dirs = {}

function M.configure(opts)
  opts = opts or {}
  if opts.default then default_disk = opts.default end
  for name, cfg in pairs(opts.disks or {}) do
    if cfg.driver == "s3" then
      disks[name] = S3Disk.new(cfg)
    else
      disks[name] = LocalDisk.new(cfg.root or fs.join(fs.cwd(), "storage", name), cfg)
    end
  end
end

function M.register(name, disk)
  disks[name] = disk
  return disk
end

function M.fake(name)
  name = name or default_disk
  local dir = fs.mkdtemp("lyn-storage-fake") -- private 0700 dir under $TMPDIR, never an existing path
  temp_dirs[#temp_dirs + 1] = dir
  local d = LocalDisk.new(dir)
  disks[name] = d
  return d
end

function M.disk_names()
  local names = require("lyn.util.str").keys(disks)
  names[#names + 1] = disks[default_disk] == nil and default_disk or nil
  table.sort(names)
  return names
end

function M.disk(name)
  name = name or default_disk
  if not disks[name] then
    error("Storage disk '" .. tostring(name) .. "' is not configured")
  end
  return disks[name]
end

function M.put(path, content) return M.disk():put(path, content) end
function M.get(path) return M.disk():get(path) end
function M.exists(path) return M.disk():exists(path) end
function M.delete(path) return M.disk():delete(path) end
function M.size(path) return M.disk():size(path) end
function M.files(prefix) return M.disk():files(prefix) end
function M.url(path) return M.disk():url(path) end
function M.temporary_url(path, ttl) return M.disk():temporary_url(path, ttl) end

function M.reset()
  for _, dir in ipairs(temp_dirs) do
    pcall(fs.rm_rf, dir)
  end
  temp_dirs = {}
  disks = {}
  default_disk = "local"
end

return M
