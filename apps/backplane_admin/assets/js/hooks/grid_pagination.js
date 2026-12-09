import {createElement, Fragment, useState} from "react"
import {Button} from "@duskmoon-dev/components/button"
import {Tooltip} from "@duskmoon-dev/components/tooltip"

function RefreshButton({onRefresh, label, errorLabel}) {
  const [pending, setPending] = useState(false)
  const [failed, setFailed] = useState(false)

  async function refresh() {
    setPending(true)
    setFailed(false)
    try {
      await onRefresh()
    } catch {
      setFailed(true)
    } finally {
      setPending(false)
    }
  }

  return createElement("span", {className: "admin-pagination-refresh-slot"},
    createElement(Tooltip, {title: label, placement: "top"},
      createElement(Button, {
        type: "button", appearance: "outline", size: "sm",
        className: "admin-pagination-refresh", "aria-label": label,
        disabled: pending, onClick: refresh
      }, createElement("svg", {viewBox: "0 0 24 24", width: 16, height: 16, fill: "currentColor", "aria-hidden": true},
        createElement("path", {d: "M17.65 6.35A7.95 7.95 0 0 0 12 4a8 8 0 1 0 7.93 9h-2.02A6 6 0 1 1 12 6c1.66 0 3.14.69 4.22 1.78L13 11h7V4z"})))),
    failed && createElement("span", {role: "alert"}, errorLabel)
  )
}

export function gridPaginationProps(element, onRefresh) {
  return {
    pageSizes: JSON.parse(element.dataset.pageSizes),
    showTotal: (total, [first, last]) => createElement(Fragment, null,
      createElement("span", {className: "admin-pagination-summary"},
        createElement("span", {className: "admin-pagination-range"}, `${first}–${last}/${total ?? "?"}`),
        createElement("span", {"aria-hidden": true}, "·"),
        createElement("span", {className: "admin-pagination-selected", role: "status"}, element.dataset.selectedLabel)),
      createElement(RefreshButton, {onRefresh, label: element.dataset.refreshLabel, errorLabel: element.dataset.refreshError})
    )
  }
}
