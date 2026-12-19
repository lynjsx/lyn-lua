# Microservices & `--split` Mode (`lyn.service`)

Most applications should start as a clean monolith — fast to write, easy to debug, and zero network overhead. But when a specific subsystem (like billing, PDF rendering, or AI inference) needs independent scaling or isolation, rewriting an entire codebase into hand-rolled REST clients is painful.

Lyn Lua lets you keep writing normal Lua function calls while annotating functions with `-- @service('billing')`. In monolith mode they run as instant local Lua calls; in `--split` mode (`lyn.service.mesh` + `lyn.service.service_auth`), Lyn Lua automatically routes calls across replicas with round-robin failover, signed short-lived HS256 JWTs, user identity propagation, and infinite-loop protection.

## What You Will Learn

- How to tag server functions with `-- @service('name')` and inspect the topology with `./bin/lynlua split:plan`.
- How `ServiceAuth` signs and verifies short-lived HS256 JWTs with `jti` replay protection and `Auth.user()` propagation.
- How `Mesh` performs round-robin replica routing, automatic failover, and `X-Lyn-Hop` (`MAX_HOPS = 4`) loop detection.
- How to run everything on one machine with `serve --split`, and on several with `LYN_SERVICE_SECRET`, `LYN_SERVICE_NAME` and `LYN_SERVICE_MAP`.

## Step 1: Tag Functions with `-- @service('name')`

Annotate lowercase server functions in any `.lynl` file:

```lua
-- ui/actions/billing.lynl

-- @service('billing')
-- @auth
function charge_subscription(plan_id)
  local user = require("lyn.auth.auth").user()
  -- Runs locally in monolith mode, or on the `billing` service node in --split mode!
  return {
    ok = true,
    charged_user = user and user.email or "guest",
    plan = plan_id,
    service = require("lyn.service.mesh").self_name() or "monolith",
  }
end

-- @service('billing')
-- @auth('admin')
function refund_invoice(invoice_id)
  return { ok = true, refunded = invoice_id }
end
```

Inspect your service graph at any time with `./bin/lynlua split:plan`:

```bash
./bin/lynlua split:plan my-app
```

```text
Microservice split plan (1 service(s)):
  billing: ui.actions.billing.charge_subscription, ui.actions.billing.refund_invoice
```

## Step 2: Run the Services on One Machine

```bash
./bin/lynlua serve my-app --split --replicas=2
# Lyn Lua services:
#   billing      http://127.0.0.1:53411, http://127.0.0.1:53412 (2 functions)
#   gateway      http://127.0.0.1:8000
```

`--split` starts one process per service (or several, up to 8, with `--replicas`) and the gateway in front of them, with a secret made for this run unless `LYN_SERVICE_SECRET` is set. Your pages don't change: when a browser calls `charge_subscription("pro")`, the gateway signs the call with the current user and sends it to a `billing` process.

- The services listen on `127.0.0.1` only, on free ports, or from `--service-port=8101` on.
- One that stops is started again, with longer pauses when it keeps stopping; the other replicas take its calls meanwhile. When the gateway ends, they end too.
- They share the app's files and database, so this is several processes on one machine, not isolation between teams.
- An app without `-- @service` functions runs in one process, as without `--split`.

## Step 3: Run Them on Several Machines

```bash
# every machine: the same secret, made once with ./bin/lynlua service:keygen
export LYN_SERVICE_SECRET=8c3f9a12d4b0...

# the billing machines
./bin/lynlua serve my-app --service=billing --host=10.0.0.11 --port=8081

# the gateway: the pages, and who answers for which service
LYN_SERVICE_MAP="billing=http://10.0.0.11:8081,http://10.0.0.12:8081;reports=http://10.0.0.13:8081" \
  ./bin/lynlua serve my-app --port=8000 --no-hot
```

`LYN_SERVICE_NAME` (the same as `--service`), `LYN_SERVICE_MAP` and the secret can also live in `.env`, and OpenResty reads them too; `Mesh.register("billing", { "http://10.0.0.11:8081" })` in `bootstrap.lua` does it in code. The calls are plain HTTP unless you use `https://` addresses, so keep the machines on a private network.

**A service node answers its own server functions and nothing else**: pages, endpoints, files, live updates, Studio and the admin console are `404` there, and a call without a valid service token is `401`. `GET /_lyn/health` answers `200` for load balancers. Middleware from `project:use` runs on the nodes too, where a request comes from the gateway, without the visitor's cookies.

## How Mesh Reliability & Security Work (`lyn.service.mesh` & `service_auth`)

| Feature | How It Works |
| --- | --- |
| **Round-Robin Load Balancing** | `Mesh.call` cycles `entry.rr = (entry.rr % n) + 1` across every replica URL registered for that service. |
| **Automatic Failover** | If replica 1 times out or returns HTTP `5xx`, `Mesh.call` immediately retries the next replica; raises HTTP `502` only after all replicas fail. |
| **User Identity Propagation** | `ServiceAuth.issue` embeds `Auth.user()` inside the signed JWT, without its password hash and other columns whose name says secret, token or key (the token is signed, not encrypted); the receiving node calls `Auth.set_propagated_user(claims.user)` so `Auth.user()` and `-- @auth` / `-- @permission` work identically on remote services! |
| **Replay Protection (`jti`)** | Every service token includes a unique UUID `jti` and short `30s` TTL (`exp`). `ServiceAuth.verify` tracks seen `jti` IDs in memory and rejects replayed tokens immediately. |
| **Audience Enforcement (`aud`)** | Tokens specify `aud = service_name`; a token minted for `notifications` is rejected if presented to `billing`. |
| **Same Rules as Local Calls** | A forwarded call reaches only functions that are exposed as RPCs, and runs their `@auth`, `@permission` and guards. When the calling node has the function's source too, its annotations run there first, so nothing is sent for a visitor they refuse; `@middleware` and `@rate_limit` then run on both. The token is bound to the method, path and body. |
| **Loop Protection (`X-Lyn-Hop`)** | Each hop increments `X-Lyn-Hop`. If `current_hop >= Mesh.MAX_HOPS` (`4`), Lyn Lua aborts with HTTP `508 Loop Detected` instead of letting A -> B -> A spiral endlessly. |

### Upgrading a Mesh

Service tokens carry a hash of the request they were made for (`bh` = SHA-256 of the method, path and body), and the receiving node checks it, so a token can't be lifted onto a different call. Nodes from before v0.1.0 neither send nor accept that hash, so **upgrade every node of a mesh together**: a new node refuses calls from an old one. Also:

- In production, `LYN_SERVICE_SECRET` must be at least 32 bytes (`./bin/lynlua service:keygen` prints 64 hex characters).
- The mesh calls internal addresses, so its outbound calls use `allow_private = true` (see [Outbound](auth-and-middleware.md#ssrf-safe-outbound-http-lynhttpoutbound)); your own `Outbound` calls don't.
- A forwarded call runs the function's guards on the calling node too (when it has the function's source), so `-- @middleware` and `-- @rate_limit` run on both nodes: make middleware safe to run twice. The service sees the user without password hash and other secret columns.
- The replay cache (`jti`) is per process: replicas behind a load balancer each keep their own.

## Testing Microservice Mesh Calls Offline

Inject a mock transport into `Mesh.use_transport(fn)` to test round-robin failover, JWT verification, and hop limits without spawning multiple sockets:

```lua
local Mesh = require("lyn.service.mesh")
local ServiceAuth = require("lyn.service.service_auth")
local json = require("lyn.util.json")

ServiceAuth.configure(ServiceAuth.keygen())
Mesh.register("billing", { "http://b1.local", "http://b2.local" })

local calls = 0
Mesh.use_transport(function(method, url, headers, body)
  calls = calls + 1
  if calls == 1 then
    return { status = 503, body = "overloaded" } -- simulates replica 1 failure
  end
  return { status = 200, body = json.encode({ ok = true, result = { charged = true } }) }
end)

local res = Mesh.call("billing", "ui.actions.billing.charge_subscription", { "pro" })
assert(res.charged == true and calls == 2)

Mesh.reset()
ServiceAuth.reset()
```

## Common Mistakes & Troubleshooting

- **`LYN_SERVICE_SECRET is not configured`**: Every node (gateway AND isolated services) must share the exact same `LYN_SERVICE_SECRET` of at least 16 characters (32 in production).
- **`Max microservice hop depth (4) exceeded` (HTTP `508`)**: Two services are calling each other in a cycle (for example `billing` -> `orders` -> `billing`). Break the cycle by passing required data as arguments or dispatching an async job on `Queue`.
- **A function runs in the gateway though it has `-- @service`**: the service has no address. Start with `--split`, or set `LYN_SERVICE_MAP`.
- **`LYN_SERVICE_SECRET is not set, so this node would refuse every call`**: `--service` needs the gateway's secret in its environment or `.env`.
- **A call from Lua code stays local**: only calls from the browser go to another service. From server code, use `Mesh.call("billing", "ui.actions.billing.charge_subscription", { plan_id })`.

## Try It Yourself

Annotate two functions in your starter app with `-- @service('reports')`, look at `./bin/lynlua split:plan my-app`, and start it with `./bin/lynlua serve my-app --split`. Stop the `reports` process by its pid and watch it come back.

## Next Steps

- Run your Lyn Lua app or gateway inside high-throughput Nginx workers in [OpenResty & Nginx-Lua](openresty.md).
- Inspect instant push HMR in [Hot Reloading (HMR)](hot-reloading.md).
