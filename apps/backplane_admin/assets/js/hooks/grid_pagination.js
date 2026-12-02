import {createElement, Fragment} from "react"

export function gridPaginationProps(element) {
  return {
    pageSizes: JSON.parse(element.dataset.pageSizes),
    showTotal: (total, [first, last]) => createElement(Fragment, null,
      createElement("span", {className: "admin-pagination-selected"}, element.dataset.selectedLabel),
      createElement("span", {className: "admin-pagination-range"}, `${first}–${last}/${total ?? "?"}`)
    )
  }
}
