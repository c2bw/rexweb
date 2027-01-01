// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/rex_web"
import {TerminalHook} from "./terminal/terminal_hook"
import {workspacePatchState, syncDocumentTitle} from "./hooks/workspace_patch_state"
import {FloatingLayerHook} from "./hooks/floating_layer"
import {SplitPaneHook} from "./hooks/split_pane"
import {PreferencesHook, AppearanceControlsHook, applyChromeTheme} from "./hooks/preferences"
import {handleActivitySoundEvent, installAudioUnlockListeners} from "./hooks/activity_sound"
import {CommandPaletteHook} from "./hooks/command_palette"
import {KeymapHook} from "./hooks/keymap"
import {MobileToolbarHook} from "./hooks/mobile_keyboard"
import {TabDragHook} from "./hooks/tab_drag"
import {PaneDragHook} from "./hooks/pane_drag"
import {SessionDragHook} from "./hooks/session_drag"
import {UsageChartHook} from "./hooks/usage_chart"
import {installDoneDrainSync} from "./hooks/done_drain"

applyChromeTheme()
window.addEventListener("rexweb:prefs-changed", () => applyChromeTheme())
installDoneDrainSync()

const selectionKey = "rexweb:workspace_session"
const WorkspaceSelection = {
  ...KeymapHook,
  mounted() {
    KeymapHook.mounted.call(this)
    this.removeAudioUnlock = installAudioUnlockListeners()
    this.handleEvent("activity:sound", (payload) => handleActivitySoundEvent(payload))
    this.updated()
  },
  destroyed() {
    if (typeof KeymapHook.destroyed === "function") {
      KeymapHook.destroyed.call(this)
    }
    if (typeof this.removeAudioUnlock === "function") {
      this.removeAudioUnlock()
      this.removeAudioUnlock = null
    }
  },
  beforeUpdate() {
    this.beforePatchFocus = document.activeElement
  },
  updated() {
    this.syncOverlay(this.beforePatchFocus)
    this.beforePatchFocus = null
    syncDocumentTitle(this.el)
    try {
      const session = this.el.dataset.sessionId
      if (session) sessionStorage.setItem(selectionKey, session)
      else sessionStorage.removeItem(selectionKey)
    } catch {
      // Navigation works with browser storage disabled.
    }
  },
}

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  dom: workspacePatchState,
  params: () => {
    let workspace_session = null
    try {
      workspace_session = sessionStorage.getItem(selectionKey)
    } catch {
      // Navigation works with browser storage disabled.
    }
    return {_csrf_token: csrfToken, workspace_session}
  },
  hooks: {
    ...colocatedHooks,
    TerminalHook,
    SplitPaneHook,
    FloatingLayerHook,
    PreferencesHook,
    AppearanceControlsHook,
    CommandPaletteHook,
    MobileToolbarHook,
    TabDragHook,
    PaneDragHook,
    SessionDragHook,
    UsageChartHook,
    WorkspaceSelection,
  },
})

// connect if there are any LiveViews on the page
liveSocket.connect()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}

