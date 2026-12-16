-- Mailer facade: transport config, default From, Queue integration, and test assertions.
local Message = require("lyn.mail.message")
local Transports = require("lyn.mail.transports")

local M = {}

local transport = Transports.LogTransport.new()
local default_from = nil
local queue_registered = false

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
  return transport:send(msg)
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
end

return M
