import {cloneElement, createElement} from "react"
import {createRoot} from "react-dom/client"
import {createDuskmoonDataGrid} from "duskmoon_phoenix/react-data-grid"
import {useGridPagination} from "./grid_pagination.js"

const numberFormat = new Intl.NumberFormat("en")

function ClientUsageRows({grid, element}) {
  const pagination = useGridPagination(element, grid.props.onRetry, grid.props.loading)
  // Paging and filtering are local. Only a data request may supersede the refresh snapshot.
  return cloneElement(grid, {...pagination, onQueryChange: undefined})
}

const usageGrid = createDuskmoonDataGrid({
  mountRoot(mount) {
    const root = createRoot(mount)
    return {
      render(grid) {
        root.render(createElement(ClientUsageRows, {grid, element: mount.parentElement}))
      },
      unmount: () => root.unmount()
    }
  },
  renderers: {
    client(value, row) {
      return createElement(
        "span",
        {className: "inline-flex flex-wrap items-center gap-1 font-medium"},
        value,
        row.client_status && createElement(
          "span",
          {className: "badge badge-neutral badge-soft badge-sm"},
          row.client_status
        )
      )
    },
    code: (value) => createElement("code", null, value),
    number: (value) => numberFormat.format(value),
    input_tokens: (_value, row) => row.input_tokens_label,
    duration: (_value, row) => row.avg_duration_label
  }
})

export const ClientUsageGrid = {
  ...usageGrid,

  sendGrid(type, value) {
    if (type === "retry") {
      if (!this.gridRoot || !this.connected || this.restoring || this.grid.loading) return
      // In client mode the matching LiveView snapshot completes the refresh.
      this.grid = {...this.grid, loading: true, error: null}
    }
    return usageGrid.sendGrid.call(this, type, value)
  }
}
