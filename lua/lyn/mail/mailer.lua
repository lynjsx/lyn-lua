-- Mailer facade: transport config, default From, Queue integration, and test assertions.
local Message = require("lyn.mail.message")
local Transports = require("lyn.mail.transports")
local fs = require("lyn.util.fs")

local M = {}

local transport = Transports.LogTransport.new()
local default_from = nil
local queue_registered = false
local faked = nil   -- the transport of fake()
local watcher = nil

-- fn(message, transport's name, "sent" | "logged" | "failed", time in ms, error, headers) after each time a message was
-- handed to the transport, before a failure goes on to the app; nil: nobody watches. The dev server and the workers keep
-- mails for Lyn Studio this way (lyn.dev.activity_store). Never told of what goes to fake().
function M.watch(fn) watcher = fn end

function M.configure(opts)
  opts = opts or {}
  if opts.from then default_from = opts.from end
  if opts.transport then transport = opts.transport end
end

function M.use_transport(t) transport = t end
function M.use_smtp(opts) transport = Transports.SmtpTransport.new(opts); return transport end
function M.use_resend(api_key, opts)
  opts = opts or {}; opts.api_key = api_key
  transport = Transports.HttpApiTransport.new("resend", opts); return transport
end
function M.use_postmark(api_key, opts)
  opts = opts or {}; opts.api_key = api_key
  transport = Transports.HttpApiTransport.new("postmark", opts); return transport
end
function M.use_mailgun(api_key, domain, opts)
  opts = opts or {}; opts.api_key = api_key; opts.domain = domain
  transport = Transports.HttpApiTransport.new("mailgun", opts); return transport
end
function M.use_log(opts) transport = Transports.LogTransport.new(opts); return transport end

function M.fake()
  transport = Transports.ArrayTransport.new()
  faked = transport
  return transport
end

function M.message()
  local m = Message.new()
  if default_from then
    if type(default_from) == "table" then
      m:from(default_from.email or default_from[1], default_from.name or default_from[2])
    else
      m:from(default_from)
    end
  end
  return m
end

function M.send(msg)
  if not msg._from and default_from then
    if type(default_from) == "table" then
      msg:from(default_from.email or default_from[1], default_from.name or default_from[2])
    else
      msg:from(default_from)
    end
  end
  if not watcher or transport == faked then return transport:send(msg) end
  local to, at, headers = transport, fs.hrtime_ms(), msg:note_headers()
  local ok, result, why = pcall(to.send, to, msg)
  local name, delivers = Transports.name_of(to)
  -- (a transport of the app's own may also answer false, or nil and why)
  local failed = not ok and tostring(result) or (result == false or type(result) == "table" and result.ok == false
    or result == nil and why ~= nil) and tostring(why or type(result) == "table" and result.error or "The mail wasn't sent")
  pcall(watcher, msg, name, failed and "failed" or delivers and "sent" or "logged", at, failed or nil, headers())
  if not ok then error(result, 0) end
  return result, why
end

function M.ensure_queue_handler()
  if queue_registered then return end
  local Queue = require("lyn.queue.queue")
  Queue.register("lyn.mail.send", function(payload)
    M.send(Message.from_table(payload))
  end)
  queue_registered = true
end

function M.queue(msg, opts)
  M.ensure_queue_handler()
  local Queue = require("lyn.queue.queue")
  return Queue.dispatch("lyn.mail.send", msg:to_table(), opts)
end

function M.sent()
  return transport.sent or {}
end

function M.assert_sent(predicate)
  local list = M.sent()
  if not predicate then
    if #list == 0 then error("Expected at least one email to be sent, got 0") end
    return list[1]
  end
  for _, m in ipairs(list) do
    if predicate(m) then return m end
  end
  error("No sent email matched the given assertion predicate")
end

function M.reset()
  transport = Transports.LogTransport.new()
  default_from = nil
  queue_registered = false
  faked = nil
end

return M
