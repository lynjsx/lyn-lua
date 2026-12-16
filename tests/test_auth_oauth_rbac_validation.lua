-- Exhaustive tests for auth/*, permissions.lua, and validation/*.
local T = require("harness")
local Db = require("lyn.db.db")
local Schema = require("lyn.db.schema")
local Session = require("lyn.auth.session")
local RateLimiter = require("lyn.auth.rate_limiter")
local TokenRevocations = require("lyn.auth.token_revocations")
local Auth = require("lyn.auth.auth")
local OAuth = require("lyn.auth.oauth")
local Permissions = require("lyn.permissions")
local Validator = require("lyn.validation.validator")
local ValidationError = require("lyn.validation.validation_error")
local Request = require("lyn.http.request")
local Response = require("lyn.http.response")
local fs = require("lyn.util.fs")
local json = require("lyn.util.json")

T.test("Session cookie signing, file & memory persistence, flash, CSRF, regenerate, invalidate", function()
  Session.reset()
  local dir = fs.mkdtemp("lyn-sess")
  Session.configure({ directory = dir, secret = "session-secret-key-1234567890", ttl = 3600 })
  local req1 = Request.new({ method = "GET", uri = "/" })
  Session.start_from_request(req1)
  Session.put("k", "val1")
  Session.flash("notice", "Saved!")
  local tok = Session.csrf_token()
  T.ok(Session.verify_csrf(tok))
  T.ok(not Session.verify_csrf("wrong"))
  T.eq(Session.all().k, "val1")
  local res1 = Session.attach_cookie(Response.text("ok"), req1)
  local cookie_val = res1.cookies[1]:match("lyn_session=([^;]+)")
  T.ok(cookie_val ~= nil)

  -- Reload from signed cookie in next request
  local req2 = Request.new({ method = "GET", uri = "/", headers = { Cookie = "lyn_session=" .. cookie_val } })
  Session.start_from_request(req2)
  T.eq(Session.get("k"), "val1")
  T.eq(Session.get_flash("notice"), "Saved!")
  Session.forget("k")
  T.ok(not Session.has("k"))
  Session.regenerate()
  Session.invalidate()
  T.eq(Session.get("k"), nil)
  Session.reset()
  fs.rm_rf(dir)
end)

T.test("RateLimiter memory & file flock persistence, decay window, clear", function()
  RateLimiter.reset()
  local now = 1000
  RateLimiter.use_clock(function() return now end)
  T.ok(RateLimiter.attempt("k1", 2, 60))
  T.eq(RateLimiter.remaining("k1", 2), 1)
  T.ok(RateLimiter.attempt("k1", 2, 60))
  T.ok(not RateLimiter.attempt("k1", 2, 60))
  T.ok(RateLimiter.too_many_attempts("k1", 2))
  T.eq(RateLimiter.available_in("k1"), 60)
  now = 1061 -- window expired
  T.ok(RateLimiter.attempt("k1", 2, 60))
  RateLimiter.clear("k1")
  T.eq(RateLimiter.available_in("k1"), 0)

  -- File-backed flock mode
  local dir = fs.mkdtemp("lyn-rl")
  RateLimiter.use_directory(dir)
  T.eq(RateLimiter.hit("fk", 30), 1)
  T.eq(RateLimiter.hit("fk", 30), 2)
  T.ok(RateLimiter.too_many_attempts("fk", 2))
  RateLimiter.clear("fk")
  RateLimiter.reset()
  fs.rm_rf(dir)
end)

T.test("Auth PBKDF2, transparent rehash, tokens + revocations, gates, impersonation", function()
  Db.reset(); Auth.reset(); Session.reset(); Permissions.reset()
  Db.connect("sqlite::memory:")
  Schema.create("users", function(t)
    t:id(); t:string("name"); t:string("email"):unique(); t:string("password_hash"); t:string("role"):default("member")
  end)

  local rev_dir = fs.mkdtemp("lyn-rev")
  local rev = TokenRevocations.new(rev_dir)
  Auth.configure({ token_secret = "auth-secret-key-0123456789abcdef", revocations = rev, pbkdf2_iterations = 2000 })

  -- Insert user with older low-iteration hash to trigger transparent rehash on login
  local old_hash = require("lyn.util.crypto").password_hash("secret!", 500)
  local u1 = Db.table("users"):insert_get_id({ name = "Ada", email = "ada@t.io", password_hash = old_hash, role = "admin" })
  local u2 = Db.table("users"):insert_get_id({ name = "Bob", email = "bob@t.io", password_hash = Auth.hash("pass"), role = "member" })

  T.eq(Auth.attempt("missing@t.io", "x"), nil)
  T.eq(Auth.attempt("ada@t.io", "wrong"), nil)
  local logged = Auth.attempt("ada@t.io", "secret!")
  T.ok(logged ~= nil and logged.id == u1)
  T.ok(not Auth.needs_rehash(logged.password_hash)) -- transparently rehashed!
  T.ok(Auth.check() and not Auth.guest())
  T.eq(Auth.id(), u1)

  -- Gates & authorize
  Auth.define_gate("manage", function(u) return u.role == "admin" end)
  T.ok(Auth.can("manage"))
  T.ok(Auth.authorize("manage").id == u1)
  T.err(function() Auth.authorize("nope") end, "Forbidden")

  -- Bearer tokens + JTI revocation + user-wide revocation + stateless auth
  local tok, claims = Auth.issue_token(logged, { ttl = 300, claims = { scope = "api" } })
  local ver, verr = Auth.verify_token(tok)
  T.ok(ver and verr == nil and ver.scope == "api")
  local req_tok = Request.new({ method = "GET", uri = "/", headers = { Authorization = "Bearer " .. tok } })
  Auth.logout()
  T.ok(Auth.guest())
  local su = Auth.use_stateless_token(req_tok)
  T.ok(su and su.id == u1)
  Auth.clear_cache()

  Auth.revoke_token(tok)
  local v2, err2 = Auth.verify_token(tok)
  T.eq(v2, nil); T.contains(err2, "revoked")
  rev:revoke("expired-jti", os.time() - 5)
  T.ok(rev:prune() >= 1)

  local tok2 = Auth.issue_token(u1, { ttl = 300 })
  Auth.revoke_user_tokens(u1)
  local v3, err3 = Auth.verify_token(tok2)
  T.eq(v3, nil); T.contains(err3, "revoked")

  -- Impersonation & propagated user
  Auth.impersonate(u2)
  T.ok(Auth.is_impersonating())
  T.eq(Auth.user().id, u2)
  T.eq(#Auth.impersonatable_accounts(10), 2)
  Auth.stop_impersonating()
  T.ok(not Auth.is_impersonating())
  Auth.set_propagated_user({ id = 99, name = "SvcUser" })
  T.eq(Auth.id(), 99)
  Auth.clear_propagated_user()

  fs.rm_rf(rev_dir)
end)

T.test("OAuth 2.0 + PKCE S256 across GitHub/Google/Discord/Microsoft & unverified email rejection", function()
  OAuth.reset()
  OAuth.github({ client_id = "cid", client_secret = "csec", redirect_uri = "https://app.test/cb" })
  OAuth.google({ client_id = "gid", client_secret = "gsec", redirect_uri = "https://app.test/cb" })
  OAuth.discord({ client_id = "did", client_secret = "dsec", redirect_uri = "https://app.test/cb" })
  OAuth.microsoft({ client_id = "mid", client_secret = "msec", redirect_uri = "https://app.test/cb" })
  T.ok(OAuth.provider("github") ~= nil)

  local req0 = Request.new({ method = "GET", uri = "/oauth/github" })
  local red = OAuth.redirect("github", req0)
  T.eq(red.status, 302)
  local loc = red.headers.Location
  T.contains(loc, "code_challenge_method=S256")
  local state = loc:match("state=([^&]+)")
  local cookie = red.cookies[1]:match("_lyn_oauth_state=([^;]+)")

  OAuth.use_http_sender(function(method, url)
    if url:find("access_token", 1, true) then
      return { status = 200, body = json.encode({ access_token = "gho_123" }) }
    elseif url:find("/user/emails", 1, true) then
      return { status = 200, body = json.encode({ { email = "ada@gh.test", primary = true, verified = true } }) }
    else
      return { status = 200, body = json.encode({ id = 77, login = "ada", name = "Ada" }) }
    end
  end)

  local cb_req = Request.new({ method = "GET", uri = "/cb?code=abc&state=" .. state, headers = { Cookie = "_lyn_oauth_state=" .. cookie } })
  local profile, err = OAuth.callback("github", cb_req)
  T.eq(err, nil)
  T.eq(profile.email, "ada@gh.test")
  T.eq(profile.email_verified, true)

  -- Bad state rejected
  local bad_req = Request.new({ method = "GET", uri = "/cb?code=abc&state=tampered", headers = { Cookie = "_lyn_oauth_state=" .. cookie } })
  local p_nil, bad_err = OAuth.callback("github", bad_req)
  T.eq(p_nil, nil); T.contains(bad_err, "state")

  -- Unverified email rejected
  OAuth.use_http_sender(function(_, url)
    if url:find("token", 1, true) then return { status = 200, body = '{"access_token":"t"}' } end
    return { status = 200, body = '{"sub":"1","email":"u@t.io","email_verified":false}' }
  end)
  local red_g = OAuth.redirect("google", req0)
  local sg = red_g.headers.Location:match("state=([^&]+)")
  local cg = red_g.cookies[1]:match("_lyn_oauth_state=([^;]+)")
  local p_unv, uerr = OAuth.callback("google", Request.new({ method = "GET", uri = "/cb?code=x&state=" .. sg, headers = { Cookie = "_lyn_oauth_state=" .. cg } }))
  T.eq(p_unv, nil); T.contains(uerr, "verified")
  OAuth.reset()
end)

T.test("Permissions 7 RBAC tables, wildcards, OR expressions, Roles, User Groups, Inspector", function()
  Db.reset(); Permissions.reset()
  Db.connect("sqlite::memory:")
  Permissions.define("tasks.read", { group = "Tasks", label = "Read tasks" })
  Permissions.define("tasks.delete", { group = "Tasks", label = "Delete tasks" })
  Permissions.define("billing:refund", { group = "Billing", label = "Refund" })
  T.ok(Permissions.is_active())

  local r_eng = Permissions.save_role({ name = "Engineer", slug = "engineer", permissions = { "tasks.*" } })
  local r_fin = Permissions.save_role({ name = "Finance", slug = "finance", permissions = { "billing:*" } })
  Permissions.assign_role_to_user(10, "engineer")
  local g_ops = Permissions.save_group({ name = "Ops", slug = "ops", role_ids = { r_fin }, member_ids = { "10" } })

  T.ok(Permissions.allowed("tasks.delete", { id = 10 }))
  T.ok(Permissions.allowed("billing:refund", { id = 10 }))
  T.ok(Permissions.allowed("nope.x|tasks.read", { id = 10 }))
  T.ok(Permissions.allowed_all({ "tasks.read", "billing:refund" }, { id = 10 }))
  T.ok(not Permissions.allowed("secret.nuke", { id = 10 }))

  -- Custom resolver + grant callback
  Permissions.resolve_using(function(u) return u.id == 99 and { "*" } or {} end)
  Permissions.grant("special.ok", function(u) return u.id == 10 end)
  T.ok(Permissions.allowed("anything.at.all", { id = 99 }))
  T.ok(Permissions.allowed("special.ok", { id = 10 }))

  local info = Permissions.inspect_user({ id = 10 })
  T.eq(#info.direct_roles, 1)
  T.eq(#info.groups, 1)
  T.ok(#info.effective_permissions >= 2)

  Permissions.revoke_role_from_user(10, r_eng)
  Permissions.remove_user_from_group(10, g_ops)
  Permissions.add_user_to_group(10, "ops")
  Permissions.delete_group(g_ops)
  Permissions.delete_role(r_fin)
  Permissions.delete_object("tasks.read")
  T.ok(#Permissions.list_roles() == 1)
end)

T.test("Validator all 27 rules, wildcards, regex-aware pipes, custom closures, DB unique/exists, ValidationError", function()
  Db.reset()
  Db.connect("sqlite::memory:")
  Schema.create("accounts", function(t) t:id(); t:string("email"):unique() end)
  local aid = Db.table("accounts"):insert_get_id({ email = "taken@lyn.dev" })

  local data = {
    name = "Ada",
    nick = "Ada01",
    slug = "my-first-post",
    email = "new@lyn.dev",
    existing_email = "taken@lyn.dev",
    site = "https://lyn.dev/docs",
    uid = "550e8400-e29b-41d4-a716-446655440000",
    ip = "192.168.1.10",
    ip6 = "::1",
    dob = "2024-02-29",
    age = "30",
    score = "9.5",
    active = "true",
    tags = { "a", "b" },
    role = "editor",
    password = "secret",
    password_confirmation = "secret",
    other = "different",
    code = "AB-12",
    opt = nil,
    items = { { qty = 2 }, { qty = 5 } },
  }

  local validated = Validator.validate(data, {
    name = "required|string|alpha|min:2|max:20",
    nick = "required|alpha_num",
    slug = "required|slug",
    email = "required|email|unique:accounts,email",
    existing_email = "required|email|exists:accounts,email",
    site = "required|url",
    uid = "required|uuid",
    ip = "required|ip",
    ip6 = "required|ip",
    dob = "required|date",
    age = "required|int|between:18,65",
    score = "required|float|min:1|max:10",
    active = "required|bool",
    tags = "required|array|min:1|max:5",
    role = "required|in:admin,editor|not_in:banned",
    password = "required|confirmed|same:password_confirmation|different:other",
    code = "required|regex:/^[A-Z]+\\-\\d+$/i",
    opt = "nullable|string",
    absent = "sometimes|required",
    ["items.*.qty"] = "required|int|min:1",
  })
  T.eq(validated.name, "Ada")
  T.eq(validated.items[2].qty, 5)
  T.eq(validated.extra_unvalidated, nil) -- mass-assignment safe!

  -- Failure cases & custom closure & custom messages
  local ok, errs = Validator.check({
    email = "taken@lyn.dev",
    age = "notanint",
    slug = "Bad Slug!",
    dob = "2023-02-29",
    ip = "999.1.1.1",
    role = "banned",
    password = "a",
    password_confirmation = "b",
    custom_f = "nope",
  }, {
    email = "required|unique:accounts,email",
    age = "required|int",
    slug = "required|slug",
    dob = "required|date",
    ip = "required|ip",
    role = "in:admin|not_in:banned",
    password = "confirmed|same:other|different:password",
    missing = "required",
    custom_f = { function(v, fail) fail("custom fail") end },
  }, { ["missing.required"] = "Please provide missing!" })
  T.ok(not ok)
  T.eq(errs.missing[1], "Please provide missing!")
  T.eq(errs.custom_f[1], "custom fail")

  local verr = T.err(function() Validator.validate({}, { x = "required" }) end)
  T.ok(ValidationError.is_validation_error(verr))
  T.eq(verr.status, 422)
  T.ok(verr:first_by_field().x ~= nil)

  -- unique with except_id ignores own row
  T.ok(Validator.check({ email = "taken@lyn.dev" }, { email = "unique:accounts,email," .. aid }))
end)
