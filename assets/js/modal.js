// A dialog the server draws over the page (a fixed overlay with
// role="dialog" and aria-modal): focus goes into it when it opens, Tab
// keeps it there while it is open, and it goes back to what had it when
// the dialog closes, as a native modal <dialog> does.
//
// What gets focus first: what the dialog focuses itself (phx-mounted,
// autofocus), else the element marked data-modal-focus, else its first
// field or button.

const FOCUSABLE = [
  "a[href]",
  "button:not([disabled])",
  "input:not([disabled]):not([type=hidden])",
  "select:not([disabled])",
  "textarea:not([disabled])",
  "[tabindex]:not([tabindex='-1'])",
].join(",")

export const Modal = {
  mounted() {
    this.previous = document.activeElement
    this.onKeydown = event => {
      if (event.key === "Tab") this.trap(event)
    }
    // Focus that lands outside, on the page behind, comes back in.
    this.onFocusIn = event => {
      if (!this.el.contains(event.target)) this.focusFirst()
    }
    this.el.addEventListener("keydown", this.onKeydown)
    document.addEventListener("focusin", this.onFocusIn)
    this.settle()
  },

  // A step that replaced what had focus leaves it on the page: back in.
  updated() {
    this.settle()
  },

  destroyed() {
    document.removeEventListener("focusin", this.onFocusIn)
    if (this.previous?.isConnected) this.previous.focus({preventScroll: true})
  },

  settle() {
    requestAnimationFrame(() => {
      if (this.el.isConnected && !this.el.contains(document.activeElement)) this.focusFirst()
    })
  },

  focusables() {
    return [...this.el.querySelectorAll(FOCUSABLE)].filter(el => el.getClientRects().length > 0)
  },

  focusFirst() {
    const target =
      this.el.querySelector("[data-modal-focus]") ||
      this.el.querySelector("[autofocus]") ||
      this.focusables()[0]
    target?.focus({preventScroll: true})
  },

  trap(event) {
    const items = this.focusables()
    if (items.length === 0) return
    const first = items[0]
    const last = items[items.length - 1]

    if (event.shiftKey && document.activeElement === first) {
      event.preventDefault()
      last.focus()
    } else if (!event.shiftKey && document.activeElement === last) {
      event.preventDefault()
      first.focus()
    }
  },
}
