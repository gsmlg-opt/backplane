# Original icon candidate pilot

This branch consumes an unpublished Duskmoon Web candidate. It is a local integration pilot, not a release dependency upgrade. The production package pins and lockfiles have not been advanced to a nonexistent version.

## Candidate setup

Build and synchronize the original icon packages in a local duskmoon-web checkout first. The candidate must contain Phoenix Original/Generated modules and built npm exports for @duskmoon-dev/icons and @duskmoon-dev/components/icon.

From this repository root:

~~~sh
export DUSKMOON_WEB_PATH=/absolute/path/to/duskmoon-web
node scripts/icons/use-candidate.mjs "$DUSKMOON_WEB_PATH" --check
node scripts/icons/use-candidate.mjs "$DUSKMOON_WEB_PATH" --link
~~~

The check reports the candidate checkout base SHA, whether it is dirty, the icon lock hash, and the exact package cohort. A dirty checkout is recorded with sourceCommit:null. The link action overrides local node_modules for the root and the listed application workspaces, preserves existing packages under .git, and links one React runtime and its types. It does not install, publish, or rewrite package.json or package lockfiles.

With DUSKMOON_WEB_PATH set, the umbrella Mix project overrides only duskmoon_phoenix to the candidate's Phoenix package. This is restricted to dev/test; production with the switch fails explicitly. The normal published dependency declarations stay unchanged. Resolve candidate dependencies in a prepared project environment, inspect any Mix lock changes, and run the focused commands below before accepting the pilot. Use a separate MIX_BUILD_PATH for candidate compilation.

~~~sh
MIX_BUILD_PATH=_build/icons-candidate mix deps.get
MIX_BUILD_PATH=_build/icons-candidate mix compile --warnings-as-errors
~~~

Restore local npm locations with:

~~~sh
node scripts/icons/use-candidate.mjs --restore
unset DUSKMOON_WEB_PATH
~~~

Restore does not revert the pilot source edits. Those edits require the new upstream interfaces; accepting them into a release requires a published, aligned Web cohort and a deliberate dependency update. Do not claim that the old published pins already supply these interfaces.

## Implemented scope

| Surface | Change |
| --- | --- |
| Admin shared navigation | 76 icon values across 53 reviewed old-name mappings become canonical ui IDs; dynamic consumers use upstream dm_icon_compat so deferred names still render through MDI |
| Client Usage navigation | The invalid account-chart name becomes ui:chart-bar for the usage chart |
| Public home | Twenty explicit calls migrate to dm_icon; both MCP Hub illustrations use ui:hub instead of the unrelated HubSpot trademark |
| Shared shell controls | Menu and chevron use canonical IDs in desktop/mobile layouts |
| Shared pagination | Refresh uses action.refresh |

These are presentation changes. Routes, active-item logic, collapse state, click handlers, accessibility labels and domain behavior keep their existing ownership.

Eight legacy navigation names remain at eleven value occurrences. The public home's Google trademark also remains with its existing provider.

## Deferred scope

| Remaining name/surface | Reason |
| --- | --- |
| account-switch, account-multiple-check | Composite identity actions need a reviewed original equivalent |
| alert-circle-outline | Diagnostics severity is context dependent; do not globally collapse warning/error/info |
| broadcast, vector-point | Realtime and embedding meanings need their own context review |
| source-repository, storefront-outline, pipe | Repository, marketplace and log-sink metaphors are outside the reviewed subset |
| Public-home google | External software trademark retains its provider; no invented replacement |
| Other pages and arbitrary configured names | Not part of this bounded pilot; existing providers remain available |

## Verification

After linking the candidate:

~~~sh
node scripts/icons/verify-pilot.mjs
MIX_BUILD_PATH=_build/icons-candidate mix test apps/backplane_admin/test/backplane/admin/layouts_test.exs
~~~

Executed here: the Node contract check resolved 53 unique original IDs/roles against the actual candidate package, confirmed the 24-unit outline renderer, checked the Client Usage and MCP Hub corrections, and enumerated the eight deferred navigation names. Candidate check/link and restore/relink were exercised separately.

Not executed for this application: Elixir compilation/formatting, Phoenix rendering, the listed LiveView test, DuskmoonBundler assets, or live desktop/mobile verification. A later isolated BEAM setup was used for the upstream icon-library checks only; it does not establish Backplane acceptance. The Node check is not a substitute for these application gates.
