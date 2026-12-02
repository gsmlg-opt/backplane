const pagerSelector = ".admin-pagination, .data-grid-pagination"
const docked = "data-admin-pagination-docked"
const reserved = "data-admin-pagination-reserved"

function setPixels(element, property, value) {
  const pixels = `${value}px`
  if (element.style.getPropertyValue(property) !== pixels) {
    element.style.setProperty(property, pixels)
  }
}

export const AdminPaginationDock = {
  mounted() {
    this.schedule = () => {
      if (this.frame) return
      this.frame = requestAnimationFrame(() => {
        this.frame = null
        this.updateDock()
      })
    }

    this.resize = new ResizeObserver(this.schedule)
    this.resize.observe(this.el)
    this.changes = new MutationObserver(this.schedule)
    this.changes.observe(this.el, {
      subtree: true,
      childList: true,
      attributeFilter: ["open", "hidden", "style", docked, reserved]
    })
    // Short tables can share a viewport. Use the table the operator interacts with.
    this.activateTable = event => {
      const grid = event.target.closest("[data-grid-id]")
      if (!grid || grid.closest("dialog")) return
      this.interactedPager = Array.from(this.el.querySelectorAll(pagerSelector)).find(pager =>
        !pager.closest("dialog") && (grid.contains(pager) ||
          (grid.compareDocumentPosition(pager) & Node.DOCUMENT_POSITION_FOLLOWING)))
      this.schedule()
    }
    this.onScroll = event => {
      if (event.target === document) this.interactedPager = null
      this.schedule()
    }
    this.el.addEventListener("focusin", this.activateTable)
    this.el.addEventListener("pointerdown", this.activateTable)
    window.addEventListener("scroll", this.onScroll, {capture: true, passive: true})
    window.visualViewport?.addEventListener("resize", this.schedule)
    window.visualViewport?.addEventListener("scroll", this.schedule)
    this.schedule()
  },

  clearDock() {
    if (!this.pager) return
    this.resize.unobserve(this.pager)
    this.pager.removeAttribute(docked)
    this.slot.removeAttribute(reserved)
    this.slot.style.removeProperty("--admin-pagination-placeholder")
    this.el.removeAttribute("data-admin-pagination-active")
    this.pager = null
    this.slot = null
  },

  updateDock() {
    const screen = window.visualViewport
    const viewportBottom = screen ? screen.offsetTop + screen.height : window.innerHeight
    const bounds = this.el.getBoundingClientRect()
    const left = Math.max(0, bounds.left)
    const width = Math.min(bounds.width, document.documentElement.clientWidth - left)
    if (width <= 0 || bounds.top >= viewportBottom || this.el.querySelector("dialog[open]")) {
      this.clearDock()
      return
    }

    if (this.dockWidth !== width) {
      this.clearDock()
      this.dockWidth = width
      this.pagerHeights = new WeakMap()
    }

    const pagers = Array.from(this.el.querySelectorAll(pagerSelector))
      .filter(pager => !pager.closest("dialog") && pager.getClientRects().length > 0)
      .map(pager => {
        const height = Math.max(pager.getBoundingClientRect().height, this.pagerHeights.get(pager) || 0)
        this.pagerHeights.set(pager, height)
        return {pager, slot: pager.parentElement, height}
      })

    // The section boundary must stay stable when two bars wrap to different heights.
    const dockHeight = Math.max(0, ...pagers.map(({height}) => height))
    const selection = pagers.find(({pager}) => pager === this.interactedPager)
      ?? pagers.find(({slot}) => slot.getBoundingClientRect().bottom >= viewportBottom - dockHeight)
      ?? pagers.at(-1)
    if (!selection) {
      this.clearDock()
      return
    }

    const {pager, slot} = selection
    if (pager !== this.pager) {
      this.clearDock()
      this.pager = pager
      this.slot = slot
      this.slotHeight = pager.getBoundingClientRect().height
      this.resize.observe(pager)
    } else if (!pager.hasAttribute(docked)) {
      this.slotHeight = pager.getBoundingClientRect().height
    }

    // Keep other paginator positions stable when switching the docked section.
    if (pagers.length > 1) {
      setPixels(slot, "--admin-pagination-placeholder", this.slotHeight)
      if (!slot.hasAttribute(reserved)) slot.setAttribute(reserved, "")
    } else if (slot.hasAttribute(reserved)) {
      slot.removeAttribute(reserved)
      slot.style.removeProperty("--admin-pagination-placeholder")
    }

    setPixels(this.el, "--admin-pagination-left", left)
    setPixels(this.el, "--admin-pagination-width", width)
    setPixels(this.el, "--admin-pagination-bottom", Math.max(0, window.innerHeight - viewportBottom))
    if (!pager.hasAttribute(docked)) pager.setAttribute(docked, "")
    setPixels(this.el, "--admin-pagination-height", pager.getBoundingClientRect().height)
    if (!this.el.hasAttribute("data-admin-pagination-active")) {
      this.el.setAttribute("data-admin-pagination-active", "")
    }
  },

  destroyed() {
    this.clearDock()
    this.resize.disconnect()
    this.changes.disconnect()
    this.el.removeEventListener("focusin", this.activateTable)
    this.el.removeEventListener("pointerdown", this.activateTable)
    window.removeEventListener("scroll", this.onScroll, true)
    window.visualViewport?.removeEventListener("resize", this.schedule)
    window.visualViewport?.removeEventListener("scroll", this.schedule)
    cancelAnimationFrame(this.frame)
  }
}
