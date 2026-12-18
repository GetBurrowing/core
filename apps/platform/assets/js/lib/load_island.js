// One loader for the small islands (the cohost face, the meeting audio
// helpers, the phone calendar): `/assets/js/<name>_island.js`, which defines
// `window[key]`. `doc` and `win` are test seams.
// Resolves with it; a failed load rejects and may be retried. Shared so each
// island costs app.js only its call site (app.js is at its size ceiling).
const loads = {}

export function loadIsland(name, key, doc, win = window) {
  if (win[key]) return Promise.resolve(win[key])
  return (loads[name] ||= new Promise((resolve, reject) => {
    doc ||= document
    const script = doc.createElement("script")
    script.src = `/assets/js/${name}_island.js`
    script.async = true
    script.onload = () => (win[key] ? resolve(win[key]) : reject())
    script.onerror = reject
    doc.head.appendChild(script)
  }).catch((error) => {
    delete loads[name]
    throw error
  }))
}
