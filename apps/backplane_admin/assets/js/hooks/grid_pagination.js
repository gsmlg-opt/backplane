import {createElement, useRef, useState} from "react"

export function useGridPagination(element, refresh, snapshotLoading = false) {
  const pending = useRef(false)
  const [refreshing, setRefreshing] = useState(false)
  const [failed, setFailed] = useState(false)

  async function refreshRows() {
    if (pending.current || snapshotLoading) return
    pending.current = true
    setRefreshing(true)
    setFailed(false)
    try {
      await refresh()
    } catch {
      setFailed(true)
    } finally {
      pending.current = false
      setRefreshing(false)
    }
  }

  return {
    loading: refreshing || snapshotLoading,
    onRefresh: refresh ? refreshRows : undefined,
    pageSizes: JSON.parse(element.dataset.pageSizes),
    showTotal: (total, [first, last]) => createElement("span", {className: "admin-pagination-summary"},
      createElement("span", {className: "admin-pagination-range"}, `${first}–${last}/${total ?? "?"}`),
      createElement("span", {"aria-hidden": true}, "·"),
      createElement("span", {className: "admin-pagination-selected", role: "status"}, element.dataset.selectedLabel),
      failed && createElement("span", {role: "alert"}, element.dataset.refreshError)
    )
  }
}
