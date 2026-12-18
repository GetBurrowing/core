// The meeting-only renderer is an island, so ordinary pages pay only for
// this loader. A destroyed LiveView hook must never mount a late download.
import { loadIsland } from "../lib/load_island"

const loadFace = () => loadIsland("cohost_face", "__burrowCohostFace")
export default {
  mounted() {
    loadFace().then(runtime => {
      if (this.faceGone) return
      this.faceRuntime = runtime
      for (const key of Object.keys(runtime)) {
        if (key !== "mounted" && key !== "destroyed") this[key] = runtime[key]
      }
      runtime.mounted.call(this)
    }).catch(() => {
      if (this.faceGone) return
      this.el.querySelector("[data-face-open]").textContent = "Face unavailable — reload"
    })
  },
  destroyed() {
    this.faceGone = true
    this.faceRuntime?.destroyed.call(this)
  }
}
