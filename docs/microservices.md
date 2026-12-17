# Microservices & `--split` Mode (`lyn.service`)

Most applications should start as a clean monolith — fast to write, easy to debug, and zero network overhead. But when a specific subsystem (like billing, PDF rendering, or AI inference) needs independent scaling or isolation, rewriting an entire codebase into hand-rolled REST clients is painful.

Lyn Lua lets you keep writing normal Lua function calls while annotating functions with `-- @service('billing')`. In monolith mode they run as instant local Lua calls; in `--split` mode (`lyn.service.mesh` + `lyn.service.service_auth`), Lyn Lua automatically routes calls across replicas with round-robin failover, signed short-lived HS256 JWTs, user identity propagation, and infinite-loop protection.

## What You Will Learn

- How to tag server functions with `-- @service('name')` and inspect the topology with `./bin/lynlua split:plan`.
- How `ServiceAuth` signs and verifies short-lived HS256 JWTs with `jti` replay protection and `Auth.user()` propagation.
- How `Mesh` performs round-robin replica routing, automatic failover, and `X-Lyn-Hop` (`MAX_HOPS = 4`) loop detection.
- How to run gateway and isolated service nodes using `LYN_SERVICE_SECRET`, `LYN_SERVICE_NAME`, and `LYN_SERVICE_MAP`.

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

## Step 2: Generate a Shared Service Secret (`service:keygen`)

Nodes authenticate inter-service calls using an HMAC-SHA256 JWT (`ServiceAuth`) backed by a shared secret `LYN_SERVICE_SECRET` (minimum 16 bytes; `service:keygen` generates 64 hex chars / 256 bits):

```bash
./bin/lynlua service:keygen
# e.g. 8c3f9a12d4b0... (64 hex characters)
```

Place this secret in `.env` (or inject via your container orchestrator's secrets manager) on every node in the mesh:

```dotenv
LYN_SERVICE_SECRET=8c3f9a12d4b0...
```

## Step 3: Boot Service Nodes & Gateway

### Format of `LYN_SERVICE_MAP`

`Mesh.parse_split_map` parses semicolon-separated services, each with one or more comma-separated replica base URLs:

```dotenv
LYN_SERVICE_MAP=billing=http://127.0.0.1:8081,http://127.0.0.1:8082;notifications=http://127.0.0.1:8083
```

Call `Mesh.boot_from_env()` in `bootstrap.lua` (or register replicas programmatically via `Mesh.register("billing", { "http://127.0.0.1:8081", "http://127.0.0.1:8082" })`).

Now start your isolated service replicas and your gateway:

```bash
# Terminal 1: Billing replica 1
LYN_SERVICE_NAME=billing ./bin/lynlua serve my-app --service=billing --port=8081 --no-hot

# Terminal 2: Billing replica 2
LYN_SERVICE_NAME=billing ./bin/lynlua serve my-app --service=billing --port=8082 --no-hot

# Terminal 3: Gateway serving web pages + routing @service('billing') RPCs
LYN_SERVICE_MAP="billing=http://127.0.0.1:8081,http://127.0.0.1:8082" \
  ./bin/lynlua serve my-app --port=8000
```

Your `.lynl` UI pages do **not** change a single line! When a browser triggers `charge_subscription("pro")`, the gateway resolves `billing`, mints a 30-second HS256 service JWT carrying the current `Auth.user()`, forwards the RPC over HTTP `POST /_lyn/rpc` with `X-Lyn-Service-Token: 1`, and returns the result seamlessly.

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
- **Forgetting `Mesh.boot_from_env()` in `bootstrap.lua`**: Without calling `Mesh.boot_from_env()` (or `Mesh.register(...)`), the gateway runs all functions locally in monolith mode.

## Try It Yourself

Annotate two functions in your starter app with `-- @service('reports')`, run `./bin/lynlua split:plan my-app`, generate a key with `./bin/lynlua service:keygen`, and test starting two terminals (`--service=reports --port=8081` and gateway on `--port=8000`).

## Next Steps

- Run your Lyn Lua app or gateway inside high-throughput Nginx workers in [OpenResty & Nginx-Lua](openresty.md).
- Inspect instant push HMR in [Hot Reloading (HMR)](hot-reloading.md).
