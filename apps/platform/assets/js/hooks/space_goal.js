// SpaceGoal hook: a space's Goal page (Partials.SpaceGoalPage). Loads the
// slider controller, js/lib/goal_slider.js, on the first Goal page. Without it
// the page still works: the server snaps and stores what the sliders send.
import { loadIsland } from "../lib/load_island.js"

const SpaceGoal = {
  mounted() {
    loadIsland("goal_slider", "__burrow_goal_slider")
      .then(({ GoalSliders }) => {
        if (this.gone) return
        this.sliders = new GoalSliders(this.el)
        this.sliders.sync()
        this.sliders.showPill()
      })
      .catch(() => {})
  },
  updated() {
    this.sliders?.sync()
  },
  destroyed() {
    this.gone = true
    this.sliders?.destroy()
  },
}

export default SpaceGoal
