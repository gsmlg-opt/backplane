import {createElement, useLayoutEffect, useRef, useState} from "react"
import {flushSync} from "react-dom"
import {createRoot} from "react-dom/client"
import {DataGrid} from "@duskmoon-dev/components/data-grid"
import {matchesFilter, normalizeText} from "@duskmoon-dev/data-grid-core"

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

function NativeCell({cell, grid}) {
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

  return createElement("div", {ref: target, className: "min-w-0 [overflow-wrap:anywhere]"})
}

function searchText(cell) {
  const copy = cell.cloneNode(true)
  copy.querySelectorAll("[popover], [hidden], .sr-only").forEach(node => node.remove())
  return copy.textContent.trim()
}

function cellValue(cell, type) {
  const value = cell.querySelector("[data-grid-value]")?.dataset.gridValue ??
    (type === "timestamp" ? cell.querySelector("time[datetime]")?.dateTime : searchText(cell))
  if (type === "number") return value && Number.isFinite(Number(value)) ? Number(value) : null
  return value ?? null
}

function ServerSearchGrid({rows, pagination, serverRules, serverKeyword, onQueryChange, ...props}) {
  // LiveView returns the accepted search and its rows. Preserve grid focus and view
  // state when a bookmark or browser navigation changes the accepted conditions.
  const confirmedQuery = JSON.stringify([serverKeyword, serverRules])
  const [confirmed, setConfirmed] = useState(confirmedQuery)
  const [query, setQuery] = useState(() => ({
    keyword: serverKeyword ?? "",
    filters: serverRules,
    sorting: [],
    pageIndex: 0,
    pageSize: 10
  }))
  const columns = new Map(props.columns.map(column => [column.id, column]))
  const filters = query.filters.filter(rule => !columns.get(rule.columnId)?.serverFilter)
  if (confirmed !== confirmedQuery) {
    const keyword = serverKeyword ?? query.keyword
    const active = filters.concat(serverRules)
    setConfirmed(confirmedQuery)
    if (keyword !== query.keyword || !serverRules.every(rule => query.filters.some(current =>
      current.columnId === rule.columnId && current.operator === rule.operator && JSON.stringify(current.value) === JSON.stringify(rule.value))) ||
      active.length !== query.filters.length) {
      setQuery({...query, keyword, filters: active, pageIndex: 0})
    }
  }

  const keyword = serverKeyword == null ? normalizeText(query.keyword.trim()) : ""
  // These criteria apply to the rows already fetched by LiveView.
  const filtered = filters.length || keyword ? rows.filter(row =>
    (!keyword || props.columns.some(column =>
      column.searchable && normalizeText(String(row[column.field] ?? "")).includes(keyword))) &&
    filters.every(rule => {
      const column = columns.get(rule.columnId)
      return column && matchesFilter(row[column.field], rule, column.valueType)
    })) : rows
  const {pageIndex, pageSize} = query

  return createElement(DataGrid, {
    ...props,
    mode: "server",
    query,
    rows: pagination ? filtered.slice(pageIndex * pageSize, (pageIndex + 1) * pageSize) : filtered,
    rowCount: filtered.length,
    pagination,
    onQueryChange: next => {
      setQuery(next)
      if (next.keyword !== query.keyword || next.filters !== query.filters) onQueryChange(next)
    }
  })
}

export function mountAdminDataGrid(element, updateFilters) {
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
      // LiveView's modal focus commands can run while the native table owns these nodes.
      source.hidden = false
      for (const [cell, target] of this.cells) moveChildren(target, cell)
    },

    render() {
      const table = source.querySelector("table")
      const headers = Array.from(table?.tHead?.rows[0]?.cells || [])
      const sourceRows = Array.from(table?.tBodies || []).flatMap(body => Array.from(body.rows))
      const metadata = JSON.parse(element.dataset.columns)
      const values = JSON.parse(element.dataset.filterValues)
      const keywordField = element.dataset.keywordField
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

      const columns = headers.map((header, index) => {
        const {id: columnId, filter_field: filterField, filter_options: filterOptions,
          filter_operators: operators, value_type: valueType = filterOptions ? "enum" : "text",
          filter_label: filterLabel, hidden, label: columnLabel} = metadata[index] || {}
        const id = columnId || filterField || String(index)
        const label = columnLabel || searchText(header) ||
          header.querySelector("[aria-label]")?.getAttribute("aria-label") || id
        const buttons = sourceRows.reduce((count, row) =>
          Math.max(count, row.cells[index].querySelectorAll("button.btn, a.btn").length), 0)
        const narrow = header.classList.contains("w-px") || sourceRows[0]?.cells[index].classList.contains("w-px")
        const width = buttons > 0 ? Math.max(96, buttons * 42 + 28) : narrow ? 64 : undefined

        const localFilter = buttons === 0 && !header.querySelector("input, select") &&
          !sourceRows.some(row => row.cells[index].querySelector('input[type="checkbox"]'))
        const filter = operators ? {control: valueType, operators,
          ...(valueType === "timestamp" && {presentation: "date-time-picker"})}
          : filterOptions ? {control: "enum", operators: ["eq"], options: filterOptions}
          : filterField ? {control: "text", operators: ["eq"]}
          : localFilter ? {control: "text", operators: ["contains", "eq"]} : undefined

        return {
          id, field: id, label: filterLabel || label, valueType, searchable: true,
          filter, serverFilter: Boolean(filterField),
          width, wrap: true, hidden, hideable: buttons === 0 && !header.querySelector("input, button, select"),
          renderHeader: () => createElement(NativeCell, {cell: header, grid: this}),
          renderCell: (_value, row) =>
            createElement(NativeCell, {cell: row.cells[index], grid: this})
        }
      })
      const rows = sourceRows.map(row => {
        if (!rowIds.has(row)) rowIds.set(row, String(++nextRowId))
        const record = {id: rowIds.get(row), cells: Array.from(row.cells)}
        record.cells.forEach((cell, index) => {
          const {id, valueType} = columns[index]
          record[id] = cellValue(cell, valueType)
        })
        return record
      })

      const serverRules = [...serverFields].flatMap(columnId => {
        const value = values[columnId]
        return value == null || value === "" ? [] :
          [typeof value === "object" && !Array.isArray(value) ? {columnId, ...value} :
            {columnId, operator: Array.isArray(value) ? "range" : "eq", value}]
      })
      const serverSearch = serverFields.size > 0 || keywordField

      display.hidden = false
      const active = document.activeElement
      const focus = source.contains(active) ? active : this.focus
      flushSync(() => root.render(createElement(serverSearch ? ServerSearchGrid : DataGrid, {
        gridId: element.id,
        columns,
        rows,
        getRowId: row => row.id,
        defaultView: this.view || {density: table.classList.contains("table-compact") ? "compact" : "default"},
        onViewChange: view => { this.view = view },
        ...(serverSearch && {
          serverRules,
          serverKeyword: keywordField ? values[keywordField] || "" : undefined,
          onQueryChange: query => {
            const filters = Object.fromEntries(
              query.filters.filter(rule => serverFields.has(rule.columnId)).map(({columnId, operator, value}) =>
                [columnId, ["eq", "range"].includes(operator) ? value : {operator, value}])
            )
            if (keywordField) filters[keywordField] = query.keyword
            if (Object.keys({...values, ...filters}).some(field =>
              JSON.stringify(filters[field] ?? "") !== JSON.stringify(values[field] ?? ""))) updateFilters(filters)
          }
        }),
        search: {label: element.dataset.searchLabel},
        pagination: element.dataset.pagination === "true",
        showTotal: true,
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
