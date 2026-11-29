import "phoenix_html"

const themeColors = {
  moonlight: "#d6d6d6",
  sunshine: "#d1a644"
}

function applyTheme(theme) {
  if (theme && theme !== "default") {
    document.documentElement.setAttribute("data-theme", theme)
  } else {
    document.documentElement.removeAttribute("data-theme")
  }

  const meta = document.querySelector('meta[name="theme-color"]')
  if (meta) {
    const resolvedTheme = theme === "default" ? "moonlight" : theme
    const color = themeColors[resolvedTheme] || "#d6d6d6"
    meta.setAttribute("content", color)
  }
}

function initThemeSwitchers(root = document) {
  root.querySelectorAll(".theme-controller-dropdown").forEach((switcher) => {
    if (switcher.dataset.themeSwitcherBound === "true") return

    switcher.dataset.themeSwitcherBound = "true"
    switcher.hidden = false

    let theme = localStorage.getItem("theme") || switcher.dataset.selectedTheme || switcher.dataset.theme || "default"
    applyTheme(theme)

    switcher.querySelectorAll(".theme-controller-item").forEach((input) => {
      input.checked = theme === input.value

      input.addEventListener("change", (event) => {
        theme = event.target.value
        applyTheme(theme)
        localStorage.setItem("theme", theme)
        switcher.removeAttribute("open")
      })
    })
  })
}

function initPage() {
  initThemeSwitchers()
  document.querySelectorAll("[data-password-toggle]").forEach((button) => {
    const input = document.getElementById(button.getAttribute("aria-controls"))
    if (!(input instanceof HTMLInputElement)) return

    button.hidden = false
    button.addEventListener("click", () => {
      const reveal = input.type === "password"
      input.type = reveal ? "text" : "password"
      button.setAttribute("aria-pressed", String(reveal))
    })
  })
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initPage)
} else {
  initPage()
}

window.addEventListener("phx:page-loading-stop", () => initThemeSwitchers())
