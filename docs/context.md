# Shared Context (`context()`)

Share reactive state across sibling and nested islands on the same page using `context(name, initial)`:

```lua
function CartBadge()
  local cart = context("cart", {})
  return <span class="badge">{#cart} items</span>
end

function AddButton(sku)
  local cart = context("cart", {})
  return (
    <button onClick={function() cart = table_merge(cart, { sku }) end}>
      Add to Cart
    </button>
  )
end
```

Updating `cart` in `AddButton` immediately re-renders `CartBadge` and any other island subscribed to `"cart"`.
