# Common Snippets & Cookbook (`.lynl`)

## Reactive Counter

```lua
function Counter(initial)
  local count = tonumber(initial) or 0
  return (
    <div class="card">
      <p>Count: <strong>{count}</strong></p>
      <button type="button" onClick={function() count = count + 1 end}>+1</button>
    </div>
  )
end
```

## Direct Server RPC (Zero `async`/`await`)

```lua
function save_note(text)
  local v = validate({ text = text }, { text = "required|string|min:2|max:120" })
  return "Saved: " .. string.upper(v.text)
end

function Notes()
  local text = ""
  local msg = ""
  return (
    <section>
      <input value={text} onInput={function(e) text = e.target.value end} />
      <button onClick={function() msg = save_note(text) end}>Save</button>
      {msg ~= "" and <p>{msg}</p> or nil}
    </section>
  )
end
```

## Realtime `live()` & Granular RBAC

```lua
-- @permission('tasks.delete', label='Delete Tasks', group='Tasks')
function delete_task_card(id)
  db("tasks"):where("id", id):delete()
  return { ok = true }
end

function BoardPage()
  local snap = live(get_board())
  local can_edit = is_allowed("tasks.edit")
  return (
    <section>
      <button permission="tasks.delete" onClick={function() delete_task_card(1) end}>Delete</button>
    </section>
  )
end
```
