import {createElement, useLayoutEffect, useRef, useState} from "react"
import {flushSync} from "react-dom"
import {createRoot} from "react-dom/client"
import {DataGrid} from "@duskmoon-dev/components/data-grid"
import {compareValues, createGridDefaults, matchesFilter, normalizeText} from "@duskmoon-dev/data-grid-core"
import {useGridPagination} from "./grid_pagination.js"

export {ClientUsageGrid} from "./client_usage_grid.js"

function moveChildren(from, to) {
  while (from.firstChild) {
    const child = from.firstChild
    if (to.moveBefore && child.isConnected && to.isConnected) {
      to.moveBefore(child, null)
    } else {
      to.append(child)
    }
  }
}

function NativeCell({cell, grid, className = "min-w-0 [overflow-wrap:anywhere]"}) {
  const target = useRef(null)

  useLayoutEffect(() => {
    const element = target.current
    grid.cells.set(cell, element)
    moveChildren(cell, element)

    return () => {
      moveChildren(element, cell)
      grid.cells.delete(cell)
    }
  }, [cell, grid])

  return createElement("div", {ref: target, className})
}

function searchText(cell) {
  const copy = cell.cloneNode(true)
  copy.querySelectorAll("[popover], [hidden], .sr-only").forEach(node => node.remove())
  return copy.textContent.trim()
}

function cellValue(cell, type) {
  const explicit = cell.dataset.gridValue ?? cell.querySelector("[data-grid-value]")?.dataset.gridValue
  if (type === "timestamp") {
    const value = explicit ?? cell.querySelector("time[datetime], local-time[datetime]")?.getAttribute("datetime")
    // Ecto may supply microseconds. The grid compares zoned timestamps to millisecond precision.
    return value ? value.replace(/(\.\d{3})\d+(?=Z$|[+-]\d{2}:\d{2}$)/, "$1") : null
  }
  const value = explicit ?? searchText(cell)
  if (type === "number") return value && Number.isFinite(Number(value)) ? Number(value) : null
  return value ?? null
}

function columnRole(header, index, meta, rows, actionsLabel) {
  if (meta?.id === "actions" || (meta?.label || searchText(header)) === actionsLabel) return "actions"
  if (meta?.id === "selection") return "selection"
  if (index !== 0) return "data"

  // The plugin catalog puts both the checkbox and the plugin name in the first cell.
  const checkbox = 'input[type="checkbox"]'
  if (rows.length === 0) {
    return header.querySelector(checkbox) && !searchText(header) ? "selection" : "data"
  }
  return rows.some(row => row.cells[index].querySelector(checkbox)) &&
    rows.every(row => !searchText(row.cells[index])) ? "selection" : "data"
}

function SearchGrid({rows, pagination, serverRules = [], serverKeyword, serverSorting = [], serverPage, onQueryChange, ...props}) {
  // LiveView returns the accepted search and its rows. Preserve grid focus and view
  // state when a bookmark or browser navigation changes the accepted conditions.
  const confirmedQuery = JSON.stringify([serverKeyword, serverRules, serverPage ? serverSorting : null])
  const [confirmed, setConfirmed] = useState(confirmedQuery)
  const [query, setQuery] = useState(() => onQueryChange ? {
    keyword: serverKeyword ?? "",
    filters: serverRules,
    sorting: serverSorting,
    pageIndex: 0,
    pageSize: 10
  } : createGridDefaults(props.columns).query)
  const columns = new Map(props.columns.map(column => [column.id, column]))
  const filters = query.filters.filter(rule => !columns.get(rule.columnId)?.serverFilter)
  if (confirmed !== confirmedQuery) {
    const keyword = serverKeyword ?? query.keyword
    const active = filters.concat(serverRules)
    const sorting = serverPage ? serverSorting : query.sorting
    setConfirmed(confirmedQuery)
    if (JSON.stringify([keyword, active, sorting]) !==
        JSON.stringify([query.keyword, query.filters, query.sorting])) {
      setQuery({...query, keyword, filters: active, sorting, pageIndex: 0})
    }
  }

  const keyword = serverKeyword == null ? normalizeText(query.keyword.trim()) : ""
  // These criteria apply to the rows already fetched by LiveView.
  const filtered = filters.length || keyword ? rows.filter(row =>
    (!keyword || row.enumLabels.some(label => label.includes(keyword)) || props.columns.some(column =>
      column.searchable && normalizeText(String(row[column.field] ?? "")).includes(keyword))) &&
    filters.every(rule => {
      const column = columns.get(rule.columnId)
      return column && matchesFilter(row[column.field], rule, column.valueType)
    })) : rows
  const sorted = !serverPage && query.sorting.length ? filtered.toSorted((left, right) => {
    for (const {columnId, direction} of query.sorting) {
      const column = columns.get(columnId)
      if (!column) continue
      const result = compareValues(left[column.field], right[column.field], column.valueType)
      if (result) return direction === "desc" ? -result : result
    }
    return 0
  }) : filtered
  const {pageIndex, pageSize} = query

  return createElement(DataGrid, {
    ...props,
    mode: "server",
    query,
    rows: pagination ? sorted.slice(pageIndex * pageSize, (pageIndex + 1) * pageSize) : sorted,
    rowCount: filtered.length,
    pagination,
    onQueryChange: next => {
      setQuery(next)
      if (JSON.stringify([next.keyword, next.filters, next.sorting]) !==
          JSON.stringify([query.keyword, query.filters, query.sorting])) onQueryChange?.(next)
    }
  })
}

function RefreshableGrid({component, element, refresh, ...props}) {
  const pagination = useGridPagination(element, refresh)
  return createElement(component, {...props, ...pagination})
}

function filterParams(rules, fullRules) {
  if (fullRules) return {rules}
  return Object.fromEntries(rules.map(({columnId, operator, value}) =>
    [columnId, ["eq", "in", "range"].includes(operator) ? value : {operator, value}]))
}

export function mountAdminDataGrid(element, updateFilters, refresh) {
  const source = element.querySelector("[data-grid-source]")
  const display = element.querySelector("[data-grid-display]")
  const root = createRoot(display)
  const rowIds = new WeakMap()
  let nextRowId = 0

  const grid = {
    el: element,
    cells: new Map(),

    restore() {
      const active = document.activeElement
      this.focus = display.contains(active) ? active : null
      // Moving a focused trigger into the temporary table can scroll the page
      // to its new position. Restore these triggers after rendering instead.
      if (this.focus?.hasAttribute("data-grid-restore-focus")) this.focus.blur()
      // LiveView's modal focus commands can run while the native table owns these nodes.
      source.hidden = false
      for (const [cell, target] of this.cells) moveChildren(target, cell)
    },

    render() {
      const table = source.querySelector("table")
      const toolbar = source.querySelector("[data-grid-toolbar]")
      const headers = Array.from(table?.tHead?.rows[0]?.cells || [])
      const sourceRows = Array.from(table?.tBodies || []).flatMap(body => Array.from(body.rows))
      const metadata = JSON.parse(element.dataset.columns)
      const values = JSON.parse(element.dataset.filterValues)
      const keywordField = element.dataset.keywordField
      const serverPage = element.dataset.serverPage === "true"
      const serverFields = new Set(metadata.map(column => column.filter_field).filter(Boolean))
      const showGrid = sourceRows.length > 0 || serverFields.size > 0 || keywordField || element.dataset.showEmpty === "true"
      const valid = headers.length > 0 && showGrid &&
        sourceRows.every(row => row.cells.length === headers.length &&
          Array.from(row.cells).every(cell => cell.colSpan === 1 && cell.rowSpan === 1))

      if (!valid) {
        flushSync(() => root.render(null))
        source.hidden = false
        display.hidden = true
        return
      }

      const roles = headers.map((header, index) =>
        columnRole(header, index, metadata[index], sourceRows, element.dataset.actionsLabel))
      // The catalog shares its first column between the selection checkbox and name.
      const selectionIndex = headers.findIndex((header, index) =>
        roles[index] === "selection" || (index === 0 && header.querySelector('input[type="checkbox"]')))
      const firstVisibleData = headers.findIndex((_header, index) =>
        roles[index] === "data" && !metadata[index]?.hidden)
      const pinnedIdentity = metadata.findIndex((meta, index) =>
        meta.pin === "left" && !meta.hidden && roles[index] === "data")
      const identityIndex = pinnedIdentity >= 0 ? pinnedIdentity : firstVisibleData

      const columns = headers.map((header, index) => {
        const {id: columnId, filter_field: filterField,
          filter_options: filterOptions = JSON.parse(header.dataset.filterOptions || "null"),
          filter_operators: operators, value_type: valueType = filterOptions ? "enum" : "text",
          filter_label: filterLabel, hidden, label: columnLabel, pin, width: columnWidth, sort} = metadata[index] || {}
        const selection = roles[index] === "selection"
        const actions = roles[index] === "actions"
        const identity = index === identityIndex
        // Only unpinned columns without an explicit width can fill the remaining space.
        const fixedIdentity = identity && !metadata[index]?.expand
        const id = columnId || filterField || String(index)
        const label = columnLabel || searchText(header) ||
          header.querySelector("[aria-label]")?.getAttribute("aria-label") || id
        const buttons = sourceRows.reduce((count, row) =>
          Math.max(count, row.cells[index].querySelectorAll(":is(button, a).btn:not(:scope dialog *)").length), 0)
        const narrow = header.classList.contains("w-px") || sourceRows[0]?.cells[index].classList.contains("w-px")
        let width = columnWidth
        if (width == null) {
          if (selection) width = header.querySelector('input[type="checkbox"]') ? 40 : 72
          else if (fixedIdentity) width = 128
          else if (actions) width = Math.min(selectionIndex >= 0 ? 96 : 128, Math.max(72, 24 + buttons * 24))
          else if (buttons > 0) width = Math.max(96, buttons * 42 + 28)
          else if (narrow) width = 64
        }

        const localFilter = !serverPage && !actions && !selection && buttons === 0 && !header.querySelector("input, select") &&
          !sourceRows.some(row => row.cells[index].querySelector('input[type="checkbox"]'))
        const filter = filterOptions ? {control: "enum", operators: ["in"], options: filterOptions}
          : operators ? {control: valueType, operators,
          ...(valueType === "timestamp" && {presentation: "date-time-picker"})}
          : filterField ? {control: valueType, operators: ["eq"]}
          : localFilter ? {control: valueType, ...(valueType === "text" && {operators: ["contains", "eq"]})} : undefined
        const localIdentitySort = identity && localFilter && valueType === "text" && element.dataset.pagination === "true"

        return {
          id, field: id, label: filterLabel || label, valueType, searchable: !actions && !selection,
          align: actions || selection ? "center" : valueType === "number" ? "right" : undefined,
          filter, sort: sort ?? (localIdentitySort ? {} : undefined), serverFilter: Boolean(filterField),
          pin: pin ?? (actions ? "right" : selection || fixedIdentity ? "left" : undefined),
          width, wrap: true, hidden, hideable: !actions && !selection && buttons === 0 && !header.querySelector("input, button, select"),
          renderHeader: actions || header.childElementCount || (filterLabel && filterLabel !== label) ?
            () => createElement(NativeCell, {cell: header, grid: this,
              className: actions ? "admin-grid-actions-heading" : undefined}) : undefined,
          renderCell: (_value, row) =>
            createElement(NativeCell, {cell: row.cells[index], grid: this,
              className: actions ? "admin-grid-row-actions" : undefined})
        }
      })
      const rows = sourceRows.map(row => {
        if (!rowIds.has(row)) rowIds.set(row, String(++nextRowId))
        const id = row.dataset.gridRowId || row.querySelector("[data-grid-row-id]")?.dataset.gridRowId || row.id
        const record = {id: id || rowIds.get(row), cells: Array.from(row.cells), enumLabels: []}
        record.cells.forEach((cell, index) => {
          const {id, valueType} = columns[index]
          record[id] = cellValue(cell, valueType)
          // The select matches a stable value. Keyword search also uses the visible, translated cell.
          if (valueType === "enum") record.enumLabels.push(normalizeText(searchText(cell)))
        })
        return record
      })

      const rules = filters => filters.filter(rule => serverFields.has(rule.columnId))
        .map(({columnId, operator, value}) => ({columnId, operator, value}))
      const fullRules = Array.isArray(values.rules)
      const enumFields = new Set(columns.filter(column => column.valueType === "enum").map(column => column.id))
      const serverRules = fullRules ? rules(values.rules).map(rule =>
        enumFields.has(rule.columnId) && rule.operator === "eq"
          ? {...rule, operator: "in", value: [rule.value]} : rule
      ) : [...serverFields].flatMap(columnId => {
        const value = values[columnId]
        if (value == null || value === "" || (Array.isArray(value) && !value.length)) return []
        if (typeof value === "object" && !Array.isArray(value)) return [{columnId, ...value}]
        if (enumFields.has(columnId)) return [{columnId, operator: "in", value: Array.isArray(value) ? value : [value]}]
        return [{columnId, operator: Array.isArray(value) ? "range" : "eq", value}]
      })
      const sorting = list => (list || []).map(({columnId, direction}) => ({columnId, direction}))
      const serverSorting = sorting(values.sorting)
      const serverSearch = serverFields.size > 0 || keywordField

      display.hidden = false
      const active = document.activeElement
      const focus = source.contains(active) ? active : this.focus
      flushSync(() => root.render(createElement(RefreshableGrid, {
        component: serverSearch || enumFields.size > 0 ? SearchGrid : DataGrid,
        element,
        refresh,
        gridId: element.id,
        columns,
        rows,
        toolbar: toolbar && createElement(NativeCell, {cell: toolbar, grid: this, className: "admin-grid-tools"}),
        // Keep selection in LiveView, and let Duskmoon style the whole row including pinned cells.
        selection: {rowIds: rows.filter(row =>
          row.cells[selectionIndex]?.querySelector('input[type="checkbox"]:checked')).map(row => row.id)},
        getRowId: row => row.id,
        defaultView: this.view || {density: element.dataset.density, fontSize: 13},
        onViewChange: view => { this.view = view },
        ...(serverSearch && {
          serverRules,
          serverPage,
          serverKeyword: keywordField ? values[keywordField] || "" : undefined,
          serverSorting,
          onQueryChange: query => {
            const filters = filterParams(rules(query.filters), fullRules)
            const accepted = filterParams(serverRules, fullRules)
            if (keywordField) {
              filters[keywordField] = query.keyword
              accepted[keywordField] = values[keywordField]
            }
            if (serverPage && columns.some(column => column.sort)) {
              filters.sorting = sorting(query.sorting)
              accepted.sorting = serverSorting
            }
            if (Object.keys({...accepted, ...filters}).some(field =>
              JSON.stringify(filters[field] ?? "") !== JSON.stringify(accepted[field] ?? ""))) updateFilters(filters)
          }
        }),
        search: {label: element.dataset.searchLabel, placeholder: element.dataset.searchPlaceholder},
        pagination: element.dataset.pagination === "true",
        selectable: false,
        "aria-label": table.getAttribute("aria-label") || undefined,
        "aria-labelledby": table.getAttribute("aria-labelledby") || undefined
      })))

      // An unchanged React cell keeps its ref when LiveView patches its native contents.
      for (const [cell, target] of this.cells) moveChildren(cell, target)
      source.hidden = true
      if (focus?.isConnected && display.contains(focus) &&
          document.activeElement === document.body) focus.focus({preventScroll: true})
      this.focus = null
    },

    destroy() {
      root.unmount()
    }
  }

  grid.render()
  return grid
}
