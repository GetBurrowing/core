// The page that waits while Burrow isn't available (task 01a2aa81 stage 4).
// PlatformWeb.ErrorHTML renders it; this brings the real page back.
//
// It asks /ready, a small address without a session, and NEVER the page's own
// address: a sign-in link does something once when it is opened, and the question
// would use it up. It reloads once, after a good answer only, so the page doesn't
// flicker through errors.
//
// A database with too much to do answers /ready and still fails the page. So the pause
// outlives the reload: a page that is back here within a minute goes on with the longer
// one, or every open page would load again every second or two.
//
// Served as it is, and the tests run exactly this file.
;(function () {
  "use strict"
  var FIRST_MS = 2000
  var MOST_MS = 30000
  var GIVE_UP_MS = 10000
  var BACK_SOON_MS = 60000
  // Nothing can be remembered: no first quick try, as it may be the hundredth.
  var FORGETFUL_MS = 15000
  var KEY = "burrow:page_retry"
  var pause = FIRST_MS
  var timer = null
  var asking = false
  var done = false
  var asked = Date.now()

  function remember() {
    window.sessionStorage.setItem(KEY, JSON.stringify({pause: pause, at: Date.now()}))
  }

  // Throws when the browser keeps nothing for this page.
  function goOn() {
    var last = JSON.parse(window.sessionStorage.getItem(KEY))
    var age = last ? Date.now() - last.at : -1
    if (age >= 0 && age < BACK_SOON_MS) pause = Math.min(Math.max(last.pause, FIRST_MS), MOST_MS)
    remember()
  }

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
        try { remember() } catch (_) {}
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
  try { goOn() } catch (_) { pause = FORGETFUL_MS }
  wait()
})()
