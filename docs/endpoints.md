# JSON Endpoints, Validation & Middleware

Annotate any lowercase Lua function in a `.lynl` file with comment directives to expose a typed JSON endpoint:

```lua
-- @route('POST', '/api/tasks')
-- @auth('admin')
-- @rate_limit(60, 60)
-- @param title string
-- @param priority string = 'medium'
function create_task_api(title, priority)
  local clean = validate(
    { title = title, priority = priority },
    { title = "required|string|min:2|max:120", priority = "required|in:low,medium,high,critical" }
  )
  local id = db("tasks"):insert_get_id(clean)
  return db("tasks"):find(id)
end
```

## 27-Rule Validator

`validate(data, rules)` supports `required`, `string`, `int`, `numeric`, `bool`, `email`, `url`, `min`, `max`, `between`, `in`, `not_in`, `regex`, `alpha`, `alpha_num`, `uuid`, `date`, `array`, `confirmed`, `nullable`, and more — throwing structured HTTP `422` field error payloads on failure.
