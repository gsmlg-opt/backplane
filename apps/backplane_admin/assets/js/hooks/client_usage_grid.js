import {cloneElement, createElement} from "react"
import {createRoot} from "react-dom/client"
import {createDuskmoonDataGrid} from "duskmoon_phoenix/react-data-grid"
import {gridPaginationProps} from "./grid_pagination.js"

const numberFormat = new Intl.NumberFormat("en")

export const ClientUsageGrid = createDuskmoonDataGrid({
  mountRoot(mount) {
    const root = createRoot(mount)
    return {
      render(grid) {
        const pagination = gridPaginationProps(mount.parentElement, grid.props.onRetry)
        root.render(cloneElement(grid, pagination))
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
          {className: "badge badge-neutral badge-sm"},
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
