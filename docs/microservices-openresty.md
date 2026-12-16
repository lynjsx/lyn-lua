# Microservices (`--split`) & OpenResty Integration

## `--split` Microservices Mesh

Annotate backend RPC functions with `-- @service('billing')` and run `lynlua split:plan` or `lynlua serve --split`:

- `lyn.service.mesh` routes cross-service RPCs automatically with HMAC-signed headers (`lyn.service.service_auth`), replay protection, and round-robin worker failover.

## OpenResty / Nginx-Lua Adapter (`lyn.integration.openresty`)

Run any Lyn Lua application directly inside OpenResty (`content_by_lua_block`) or embed single reactive `.lynl` islands into existing Lapis / Sailor templates:

```lua
local Lyn = require("lyn")
local OpenResty = require("lyn.integration.openresty")

local project = Lyn.Project.from_config("lyn.json")
local app = Lyn.App.new(project)

-- Inside content_by_lua_block:
OpenResty.handle_ngx(app, ngx)

-- Or embed one reactive island into any template:
local html = OpenResty.island(app, "Counter", { initial = 1 })
```
