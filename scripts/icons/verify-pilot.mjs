import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { dirname, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { resolveIcon } from "@duskmoon-dev/icons/registry"
import { iconSvg } from "@duskmoon-dev/icons"

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..")
const files = [
  "apps/backplane_admin/lib/backplane/admin/components/layouts.ex",
  "apps/backplane_admin/lib/backplane/admin/components/layouts/app.html.heex",
  "apps/backplane_admin/lib/backplane/admin/components/layouts/system_config.html.heex",
  "apps/backplane_admin/lib/backplane/admin/components/pagination.ex",
  "apps/backplane_api/lib/backplane/api/controllers/page_html/home.html.heex",
]
const names = new Set()
for (const path of files) {
  const source = readFileSync(resolve(root, path), "utf8")
  for (const match of source.matchAll(/(?:icon:\s*|name=)"((?:ui:|action\.|navigation\.|theme\.)[^"]+)"/g)) names.add(match[1])
}
for (const name of names) {
  const resolved = resolveIcon(name)
  assert.ok(resolved, "Unresolved original icon: " + name)
  assert.deepEqual(resolved.icon.viewBox, [0, 0, 24, 24])
  const svg = iconSvg(resolved.icon, { variant: resolved.variant })
  assert.match(svg, /viewBox="0 0 24 24"/)
  assert.match(svg, /stroke="currentColor"/)
}
const navigation = readFileSync(resolve(root, files[0]), "utf8")
const home = readFileSync(resolve(root, files[4]), "utf8")
assert.match(navigation, /Client Usage[\s\S]{0,160}icon: "ui:chart-bar"/)
assert.ok(!navigation.includes('icon: "account-chart"'))
assert.equal((home.match(/name="ui:hub"/g) ?? []).length, 2)
assert.ok(!home.includes('name="hubspot"'))
assert.ok(home.includes('<.dm_mdi name="google"'), "External trademarks retain their existing provider")
assert.ok(navigation.includes("<.dm_icon_compat name={item.icon}"))
const deferred = [...new Set([...navigation.matchAll(/icon: "(?!ui:)([^"]+)"/g)].map(match => match[1]))].sort()
console.log(JSON.stringify({ checkedOriginalNames: names.size, deferredNavigationNames: deferred, phoenixCompile: "not run by this Node contract check" }, null, 2))
