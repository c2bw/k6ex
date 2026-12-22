// A crosshair and a tooltip for charts. The server sends the positions and texts.
const Chart = {
  mounted() {
    this.at = null
    this.el.addEventListener("pointermove", event => {
      const svg = this.el.querySelector("svg")
      const box = svg.getBoundingClientRect()
      const x = (event.clientX - box.left) / box.width * svg.viewBox.baseVal.width
      const xs = this.data().x
      let best = 0
      xs.forEach((value, i) => { if (Math.abs(value - x) < Math.abs(xs[best] - x)) best = i })
      this.show(best)
    })
    this.el.addEventListener("pointerleave", () => this.hide())
    this.el.addEventListener("blur", () => this.hide())
    this.el.addEventListener("keydown", event => {
      const step = {ArrowLeft: -1, ArrowRight: 1}[event.key]
      if (event.key === "Escape") this.hide()
      if (!step) return
      event.preventDefault()
      const last = this.data().x.length - 1
      this.show(this.at === null ? (step > 0 ? 0 : last) : Math.min(last, Math.max(0, this.at + step)))
    })
  },
  updated() { this.hide() },
  data() { return JSON.parse(this.el.dataset.hover) },
  show(i) {
    const data = this.data()
    const svg = this.el.querySelector("svg")
    const cross = this.el.querySelector(".cross")
    const tip = this.el.querySelector(".tip")
    this.at = i
    cross.setAttribute("x1", data.x[i])
    cross.setAttribute("x2", data.x[i])
    cross.classList.add("on")
    // Names come from recorded data, so they are only ever set as text.
    tip.replaceChildren(...[data.labels[i], ...data.names.map((name, n) => `${name}: ${data.rows[i][n]}`)].map(text => {
      const line = document.createElement("div")
      line.textContent = text
      return line
    }))
    tip.hidden = false
    const share = data.x[i] / svg.viewBox.baseVal.width
    const left = share * this.el.clientWidth
    tip.style.left = `${share > 0.6 ? left - tip.offsetWidth - 10 : left + 10}px`
  },
  hide() {
    this.at = null
    this.el.querySelector(".cross").classList.remove("on")
    this.el.querySelector(".tip").hidden = true
  }
}

const token = document.querySelector("meta[name='csrf-token']").content
const live = new LiveView.LiveSocket("/live", Phoenix.Socket, {hooks: {Chart}, params: {_csrf_token: token}})
live.connect()
