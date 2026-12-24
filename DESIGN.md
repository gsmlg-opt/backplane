# Backplane UI Implementation Guidelines

This document governs new and changed admin UI in Backplane. Developers, coding agents, and reviewers all follow it. The goal is consistent configuration entry points, list actions, forms, and status feedback. Pages are clear, compact, easy-to-use admin tools, not marketing-style designs.

Existing pages do not yet fully follow these guidelines; they are not a precedent for exceptions in new work. When changing a page, align it within the task's scope; do not start a site-wide refactor without authorization. These guidelines do not change domain state machines, permissions, or API contracts. Explicit task requirements take precedence, and new decisions that should apply going forward must be added to this file.

## 1. Technology and Components

- Use Phoenix LiveView, HEEX, Tailwind CSS 4, and DuskMoon. Business UI belongs in `apps/backplane_admin`; business validation and persistence stay in the owning domain context.
- Prefer native `dm_*` components from `duskmoon_phoenix` and style them with `@duskmoon-dev/core/plugin`. Register only the DuskMoon Elements used by a page.
- Use only original [Duskmoon UI icons](https://duskmoon-dev.github.io/design/icons/) in Admin, public pages and examples. Render `dm_icon` with a canonical `ui:*` ID, including in navigation data and component icon attributes. Check IDs against the installed `Duskmoon.Icons.icon_names/0` catalog. Avoid compatibility aliases, third-party icon sets and copied SVG paths. The UI artwork by Duskmoon design / OpenAI is licensed under [CC BY-NC-ND 4.0](https://creativecommons.org/licenses/by-nc-nd/4.0/).
- If an icon is missing, follow the upstream issue process in [AGENTS.md](AGENTS.md). Request new artwork from [Duskmoon Design](https://github.com/duskmoon-dev/design/issues) and report missing packaged icons to [Duskmoon Web](https://github.com/duskmoon-dev/duskmoon-web/issues).
- Group preferences in `dm_settings_list` and `dm_settings_section`. Use switch tiles for boolean preferences, link tiles for navigation and `dm_settings_tile` for custom controls. Preserve each setting's save or confirmation behavior. Keep resource lists in Data Grids.
- Do not introduce DaisyUI, other CSS component libraries, or Phoenix's default `core_components.ex`. Do not add a new UI framework, font dependency, or separate design system for a single page.
- Component attributes, slots, and hooks follow the currently installed version. Check existing implementations and dependency sources first; do not guess interfaces from old examples.
- JS hooks handle browser interaction only, such as opening, closing, and focusing a native dialog. Configuration state, validation, and authorization are handled on the server. Reuse existing hooks instead of duplicating them.
- Handle confirmed DuskMoon defects through the upstream issue process in [AGENTS.md](AGENTS.md); do not work around blocking issues with local replacement components.

### Public sign-in and account pages

- Operators reach the admin UI through the deployment access bastion. Render account navigation and application login controls on the public API endpoint.
- Public sign-in, account settings, and OAuth consent belong in `apps/backplane_api`. Use Phoenix controllers, HEEx and native DuskMoon components with the existing API Tailwind and Duskmoon Bundler profile.
- Authentication and account changes use server-rendered forms with CSRF protection. Core flows remain usable without JavaScript. Browser enhancements include theme selection and password visibility.
- Use readable form widths, explicit input labels, field-associated errors, and English copy through the API Gettext backend. Apply the shared semantic tokens, mobile layout and keyboard requirements.
- Apply `Cache-Control: no-store` and strict referrer handling to sensitive pages. Render QR codes locally and keep analytics off these pages.

## 2. Information Architecture and Navigation

Top-level navigation represents existing business domains; specific features live in the matching sidebar menu. Navigation is defined centrally in `Backplane.Admin.Layouts`; pages must not maintain their own menus.

| Domain | Contents |
| --- | --- |
| Dashboard | Health, statistics, usage, and refresh results |
| Llama | Providers, LLM, model routing, Decisions, Images, Embeddings, TTS, ASR, Realtime, Live |
| MCP | Managed services, upstreams, Agent MCP, protocol inspection |
| Memory | Records, events, sessions, and Memory configuration |
| Skills | Skill browsing, sources, drafts, and uploads |
| Plugins | Marketplace lists published plugin names, effective versions and sources. Connect a client opens a dialog with the shared Git URL and client instructions. Configure marketplace defaults to following the latest import, including candidates, with an explicit fixed version option. Catalog lists named plugins, supports bulk enable/disable and opens a read-only detail page with package components grouped by type, followed by compact metadata. Craft creates local plugins and candidates. Upstreams lists built-in marketplaces and added repositories in one table. Built-in rows can be disabled and cannot be deleted. The page synchronizes complete external marketplaces and plugin repositories. |
| Auth | OAuth, RBAC, and authentication audit |
| System | System configuration, credentials, clients, Host Agent, monitor configuration, and logs |

- Plugins tables default to 20 rows per page and retain selections across searches and page changes. In Catalog and marketplace configuration, the header checkbox selects or clears eligible plugins on the current filtered page. Search covers all matching entries before pagination.
- Open Craft creation and new-version forms on dedicated pages. List skills by name and pin each new selection to its current revision. Hosted MCP endpoints are optional. New plugins use the local publisher `local` automatically. When creating a version, retain the selected package's existing skill pins.
- Provider connections and API capabilities belong under **Llama**; do not add an **API Proxy** top-level menu. **Providers** own identity, one default Base URL, credential references. **LLM** owns shared headers and protocol-specific paths, headers and backend parameters. API paths and the single Models path are relative to the Provider Base URL. Changing the Provider default URL preserves existing API URLs and policies. Each Provider has one **LLM** configuration at `/llama/llm`. Its dedicated Add and Edit pages group all conversation APIs for that Provider. **LLM** owns conversation protocol configuration (Anthropic Messages, OpenAI Responses HTTP/WebSocket, Chat Completions and other supported conversation protocols), model discovery and model management. Decisions, Images, Embeddings, TTS, Transcription, Realtime and Live each have their own API configuration page. Each API configuration selects an existing Provider and manages its own model policy and limits. LLM owns conversation endpoint overrides; API forms reuse the Provider credential reference. Provider edits preserve all API policy and do not implicitly configure APIs. Existing model URLs remain compatible.
- MiniMax-specific audio configuration remains accessible at `/llama/audio`. Keep audio models out of chat model menus and catalogs.
- **System → Config** opens Public accounts. Give each module a direct route under `/system/config/` and list it in the Config page navigation. Proxies and Appearance share this navigation. Keep Config active in the System sidebar, including when a proxy dialog is open.
- Configuration pages manage configuration; the Dashboard shows runtime data. For example, API Usage under System manages accounts, while API Usage under Dashboard shows usage and refresh.
- Within a domain, use a consistent route prefix, sidebar highlighting, and detail-page ownership. Changing an existing public URL requires an explicit compatibility redirect and verification.
- Reuse the shared desktop sidebar and mobile navigation; preserve collapsing, session preferences, active items, and scroll behavior. Pages must not add duplicate sidebar titles or store their own collapse state.

## 3. Page Structure and Visuals

- A page presents, in order: a title and short description, primary actions, filters (if any), then the list or main content. Each page has one `h1`, and the title names the business object.
- The primary action on a list page is **Add**. Place it in the grid toolbar when the list has one, or in the title area otherwise. Keep one primary action per surface. Once a modal is open, Save is the primary action inside it.
- All admin pages use 100% of the available main content width beside the sidebar. Use the shared layout's responsive padding and `min-w-0`, and keep page-level containers free of maximum-width constraints. Component-level width limits may be used for dialogs, popovers, and individual controls. Content groups usually use `space-y-6`, with `gap-2` / `gap-4` inside groups. Avoid redundant nested containers and meaningless cards.
- Reuse the existing fonts. Page titles are usually `text-3xl font-bold`; descriptions use `text-sm text-on-surface-variant`; metadata uses `text-xs`; model IDs, paths, and protocol fields use a monospace font.
- Use DuskMoon semantic tokens: pages use `bg-surface text-on-surface`, cards use surface containers, and descriptions use `text-on-surface-variant`. Backgrounds and foregrounds must be paired.
- Primary actions use `primary`, ordinary actions use `outline` / `ghost`, and destructive actions use `error`. `success`, `warning`, `error`, and `info` express status only.
- New pages must not hard-code colors or use Tailwind's fixed palette. Follow the shared layout and Appearance theme settings; do not copy existing centralized brand variables or compatibility rules into pages.
- Support both `sunshine` and `moonlight`; do not pin a theme within a page. Preserve keyboard focus styles and respect `prefers-reduced-motion`.

## 4. Lists and Table Actions

- Use Duskmoon Data Grid for tabular data. Use `admin_data_grid` for HEEx cells and `enhance_data_grid` around native markup with custom headers or rows. LiveView owns the native controls and server-rendered table, including the accessible table shown before JavaScript loads. Give columns clear names, display status as text, and keep row actions in a separate **Actions** column.
- Give each independent attribute its own column. For example, show a provider's name and enabled status in separate columns. A column can contain several values of the same attribute, such as tags or supported protocols.
- Start shared grids in compact density with 13px type. Pin the row's identifying column and any separate selection column on the left. Pin row actions on the right. Keep long repository URLs and descriptions in scrollable columns, and leave room to read those columns at mobile widths. Give the grid an explicit identity column when the first visible field describes a different property. Grid settings let operators change density, font size and pinning. [DuskMoon DataGrid demos](https://duskmoon-dev.github.io/duskmoon-web/react/components/data-grid/)
- Use the Data Grid search box and its Advanced search popover for column criteria. Give fields with a defined set of values a multi-select with labeled options. Match any selected value within one condition and require all active conditions to match. Label the keyword input **Search loaded rows** when it searches the window loaded by LiveView. Keep server-side filters, cursors, and bulk selection on their owning LiveView. Keep business forms outside the grid's search form and connect row inputs with the HTML `form` attribute.
- Use the shared `:toolbar` slot for list controls beside search and settings. Keep Add available when the list is empty. LiveView owns the native controls during patches, just as it owns the grid cells.
- Use icon buttons for row and toolbar actions. In compact grids, center the ghost icons in the Actions column and use a filled square plus for Add. Use small soft badges for status. Page-level Add and modal Save / Cancel keep their text labels.
- Place bulk actions at the right end of the title row in the page or section that owns the list, including on mobile. Long descriptions can wrap below this row. Render the same compact icon buttons from the first paint. Use native `disabled` while the selection is empty and enable each action when the selected rows are eligible. Preserve permission, connectivity and in-progress restrictions.
- Selecting or clearing rows must leave the heading, filters and first table row in place on desktop and mobile. Keep selection counts in the pagination bar. When an action needs input or destructive confirmation, open a dialog. A form's Save or Publish action follows the validity of the pending changes, including a valid empty selection.
- Use `dm_btn` for buttons. Buttons in the same table share size and shape. Give each icon a labeled button or link as a click target. Icons beside a label are decorative by default.
- Every button needs an accessible name and a tooltip. The `aria-label` includes the action and the object, for example `Edit openai route`; the tooltip is short, for example `Edit`; `sr-only` text may be added. Tooltips work on both hover and keyboard focus.
- The trigger attributes returned by `dm_tooltip` must be taken with `:let` and passed to the actual button; do not merely wrap the button in the component and lose the attributes.
- Pass `patch` / `navigate` / `href` directly to `dm_btn` for navigation. It renders a link for navigation and a native button for actions. Pass tooltip attributes to that same control.
- Action order is edit, enable/disable, other business actions, then delete. Use `ui:edit`, `ui:disable`, `ui:enable` and `ui:trash` for those actions.
- The enable/disable button expresses **the action it will perform**: an enabled item shows Disable, a disabled item shows Enable. The current state appears as a text badge in the Status column and must not rely on color alone.
- Delete uses destructive styling and requires confirmation. The confirmation states the object and the impact; cancelling must not trigger a write.
- Row actions keep stable, unique DOM IDs. Asynchronous actions need a visible in-progress state and must prevent duplicate submission; a failed request must never appear successful.
- An empty list states that nothing is configured yet and points to Add. "No search results" and "nothing configured yet" get different messages; when pagination or filters exist, their state must remain understandable.
- Use Duskmoon Data Grid pagination for loaded rows and Duskmoon Phoenix pagination through `Backplane.Admin.Components.Pagination` for server-paged lists. Both offer page sizes of 10, 20, 50, 100, 200, 500 and 1000. Group the inclusive result range and cross-page selection count on the left, for example `1–20/398 · 3 selected`. Align the controls on the right with Refresh immediately before the pager. On narrow screens, stack the counts on the left and let the controls wrap on the right. Refresh reads current data while retaining the page, filters and valid selections. Disable previous and next at the corresponding boundaries.
- Fix the pagination bar to the bottom of the viewport within the main column. Where several tables share a page, show the bar for the active table as the operator scrolls or interacts with it. Put a dialog's pagination in its footer.

Icon button example (adjust the accessible name to the business object):

```heex
<.dm_tooltip :let={tooltip_attrs} content="Edit" position="bottom">
  <.dm_btn
    {tooltip_attrs}
    id={"edit-service-#{service.id}"}
    type="button"
    size="xs"
    shape="circle"
    variant="outline"
    aria-label={"Edit #{service.provider.name} route"}
    phx-click={JS.push("edit", value: %{id: service.id}) |> JS.push_focus()}
  >
    <.dm_icon name="ui:edit" class="h-4 w-4" />
    <span class="sr-only">Edit</span>
  </.dm_btn>
</.dm_tooltip>
```

## 5. Add / Edit Modal Forms

- Configuration lists create items through **Add → modal form**, and the edit icon opens the same kind of form. Do not keep a full creation form permanently above a list. Dedicated workflows or complex detail editing must document their interaction design separately.
- Use `dm_modal` with native dialog behavior; the title distinguishes Add / Edit and names the object. Do not stack your own fixed overlays to imitate a modal.
- On open, focus the first sensible input; Tab navigates within the modal; on close, focus returns to the triggering button. Support Cancel, the close button, and Escape.
- Cancel, close, and Escape all discard unsaved values and clear errors; the next Add must open a clean form with nothing left over from the previously edited object.
- On successful save, close the modal, refresh the list, and show success feedback. On validation failure, keep the input and the modal open and show correctable errors. Never clear the form or close the modal on failure.
- LiveView controls whether the form exists and which object is being edited; the dialog's browser state is coordinated through components/hooks. A DOM patch must not unexpectedly close a form that is still valid.
- Every field has an explicit label; hints explain format, units, required limits, and optionality. A placeholder cannot replace a label. Use existing components such as `dm_input`, `dm_select`, and `dm_textarea`.
- Forms explicitly use `phx-submit`; non-submit buttons set `type="button"`. While submitting, lock the save action and show progress text to prevent repeated submission.
- Forms collect only the information that configuration requires. The default Base URL and credential references are configured once in Providers. Shared headers, protocol-specific endpoint overrides, headers and backend parameters are configured in LLM. Conversation APIs are configured in LLM, and other API policies on their corresponding capability pages; per-API limits, optional model allowlists and defaults belong in collapsed advanced settings. New native API configurations accept client model IDs without mandatory catalog entry. Explicit API capability selection is distinct from the Provider's enabled state.

Provider creation/editing remains a dedicated connection form for its preset, credentials and a single Base URL. LLM configuration uses dedicated Add and Edit pages. Other API capability pages use Add/Edit modal forms. Conversation model discovery and editing use the model-management route linked from LLM. Provider and LLM forms use dedicated pages.

## 6. Default Enablement and State Management

- **New configuration that has an enabled/active state is enabled by default. Creation forms do not show an enable/disable field, checkbox, switch, or hidden state field.**
- The creation default must be consistent across the domain schema/context and the database default; do not rely only on front-end prefill. Form handlers accept only permitted fields, so an extra submitted enabled value cannot bypass the rule.
- After saving, state is changed through the list's enable/disable icon; ordinary Edit forms also have no enable switch, and editing other fields must preserve the existing state.
- Changing a default affects only future creations; do not bulk-change the enabled/disabled state of existing configuration.
- Distinguish configured enablement from actual availability. For example, if a route is enabled but its Provider is disabled or its credential is unavailable, show the specific reason instead of merging both into one success state.
- This convention applies to configuration enablement. Connection results, job execution status, OAuth authorization status, and similar states still come from the actual business process; a default must never fabricate "connected" or "authorized".

## 7. Feedback, Copy, and Data Boundaries

- The UI keeps its current English terminology; the same object has the same name in menus, titles, buttons, and hints. Use short action verbs and specific errors, and avoid exposing irrelevant implementation details.
- Distinguish loading, empty, success, failure, and stale data; asynchronous refresh must not block the whole page. Errors must not be masked by empty lists, fabricated zero values, or old success messages.
- Show state in the relevant area: form errors inside the modal, action results through the shared flash/alert. Keep a path for the user to correct or retry.
- Opening a configuration page, an Add/Edit modal, or an ordinary save must not implicitly run paid API probes; connection tests, refreshes, and other external operations use explicit, separate actions.
- Configuration pages show credential names or references and never echo plaintext keys. Logs, audit records, and error messages must not contain secrets or raw sensitive requests; dedicated flows such as one-time credential issuance follow their existing contracts.

## 8. Responsive Layout and Accessibility

- Verify at least a desktop viewport and a mobile viewport about 390px wide. The page as a whole must not overflow horizontally because of long URLs, model IDs, or tables; wrap long text where needed.
- Wide tables scroll inside their own `overflow-x-auto` container, keeping understandable column headers and the actions column; do not solve mobile layout by hiding key actions.
- Form fields use a single column on narrow screens; modals are constrained to the viewport height, their body scrolls, and Save / Cancel remain reachable.
- Native buttons, links, form labels, heading levels, and `aria-current` must keep correct semantics. Every action is usable by keyboard, and icon buttons must not depend on hover to be understood.
- Tooltips, menus, confirmations, and modals must not be clipped by table scroll containers. Browser verification must actually open, focus, and close them; checking that nodes exist in the HTML is not enough.

## 9. Implementation References and Acceptance

Refer to the matching responsibilities in the currently installed version and the following code; do not copy whole pages blindly:

| Location | Reference for |
| --- | --- |
| `apps/backplane_admin/lib/backplane/admin/components/layouts.ex` | Navigation definitions, grouping, and active items |
| `apps/backplane_admin/lib/backplane/admin/components/layouts/` | Shared page shell and responsive navigation |
| `apps/backplane_admin/lib/backplane/admin/live/openai_proxy_live.ex` | Independent API configuration referencing canonical Provider connections |
| `apps/backplane_admin/lib/backplane/admin/live/llm_live.ex` | Conversation API configuration and model-management links |
| `apps/backplane_admin/assets/css/app.css` | Themes, shared styles, and documented compatibility handling |
| `apps/backplane_admin/test/backplane/admin/live/providers_live_test.exs` | Provider connection editing, API policy preservation and separate models |

For behavior changes, verify according to the scope of impact:

- Navigation ownership and the current item are correct; there are no duplicate entry points or unexpected top-level menus.
- Add/Edit opens the correct form, cancel writes nothing, success closes the modal, and validation failure keeps the input.
- New items are enabled by default; editing preserves the enable/disable state; list icons perform the correct action and have accessible names.
- Delete requires confirmation; save and asynchronous actions prevent duplicate submission; list and error feedback match the actual result.
- Desktop, mobile, both themes, and keyboard operation work; real assets and hooks load successfully, and LiveView is connected.
- Run the relevant LiveView/domain regressions, format checks on changed files, and appropriate compile/asset checks. DOM tests cannot prove that dialog focus, Escape, tooltips, or mobile scrolling work; those need browser verification.

Documentation-only changes need only documentation checks. When delivering, state what was actually verified and what was not; never describe existing pages or checks that were not run as meeting the guidelines site-wide.
