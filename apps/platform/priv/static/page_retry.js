// The page that waits while Burrow isn't available (task 01a2aa81 stage 4).
// PlatformWeb.ErrorHTML renders it; this brings the real page back.
//
// It asks /ready, a small address without a session, and NEVER the page's own
// address: a sign-in link does something once when it is opened, and the question
// would use it up. It reloads once, after a good answer only, so the page doesn't
// flicker through errors.
//
// Served as it is, and the tests run exactly this file.
;(function () {
  "use strict"
  var FIRST_MS = 2000
  var MOST_MS = 30000
  var GIVE_UP_MS = 10000
  var pause = FIRST_MS
  var timer = null
  var asking = false
  var done = false
  var asked = Date.now()

  // Each pause is drawn between half and full, so many pages don't come at once.
  function wait() {
    timer = setTimeout(ask, pause / 2 + (Math.random() * pause) / 2)
    pause = Math.min(pause * 2, MOST_MS)
  }

  function ask() {
    if (asking || done) return
    asking = true
    asked = Date.now()
    clearTimeout(timer)
    var control = new AbortController()
    var limit = setTimeout(function () { control.abort() }, GIVE_UP_MS)

    fetch("/ready", {cache: "no-store", credentials: "omit", redirect: "manual", signal: control.signal})
      .then(function (answer) { return answer.status === 204 }, function () { return false })
      .then(function (ready) {
        clearTimeout(limit)
        asking = false
        if (!ready) return wait()
        done = true
        window.location.reload()
      })
  }

  // The network is back, or somebody looks: at once, but at most once a second.
  function askNow() {
    if (Date.now() - asked >= 1000) ask()
  }

  window.addEventListener("online", askNow)
  document.addEventListener("visibilitychange", function () {
    if (document.visibilityState === "visible") askNow()
  })
  wait()
})()
