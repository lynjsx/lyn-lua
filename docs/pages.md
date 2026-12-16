# Pages, Layouts & SPA Navigation

## File-Based Routing (`ui/pages/`)

Place page components inside `ui/pages/` or annotate any component with `-- @route('/custom/{id}')`:

- `ui/pages/index.lynl` → `/`
- `ui/pages/sprints.lynl` → `/sprints`
- `ui/pages/Layout.lynl` → Persistent application shell wrapping `<main>{children}</main>`
- `ui/pages/NotFound.lynl` → Custom HTTP `404` page

## Zero-Config SPA Navigation

With `"navigation": "spa"` in `lyn.json`, internal `<a href="...">` clicks request partial HTML via `X-Lyn-Navigate: 1`, swap the page slot and `<title>`, and preserve shared runtime scripts. Use `navigate(url, { shallow = true })` to sync query-string filters into browser history without refetching HTML.
