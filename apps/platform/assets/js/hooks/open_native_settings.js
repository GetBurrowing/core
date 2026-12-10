// OpenNativeSettings: the "Open iOS Settings" control beside blocked
// notifications in the iOS app (task 01a23377 stage 3). The server renders it
// only for native_platform "ios"; a tap opens Burrow's page in iOS Settings.
import { openNativeSettings, iosVoicePlugin } from "../lib/open_native_settings.js"

const OpenNativeSettings = {
  mounted() {
    this.onClick = (e) => {
      if (e && typeof e.preventDefault === "function") e.preventDefault()
      openNativeSettings(iosVoicePlugin(window))
    }
    this.el.addEventListener("click", this.onClick)
  },

  destroyed() {
    this.el.removeEventListener("click", this.onClick)
  },
}

export default OpenNativeSettings
