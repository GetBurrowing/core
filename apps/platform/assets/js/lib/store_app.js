// Whether this page runs inside the iPhone or Android app, whose stores have
// rules about buying (task 01a29583 stage 4). Sent with the LiveSocket's join as
// `store_app`; `Platform.Hosting.CreditPurchases.offer_buy?/2` decides by it. The Mac
// app is not a Capacitor shell and counts as a browser.
export function storeApp(win = window) {
  return win.Capacitor?.isNativePlatform?.() === true
}
