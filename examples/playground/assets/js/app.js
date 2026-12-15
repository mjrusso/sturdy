import "phoenix_html"
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/sturdy_playground"
import topbar from "../vendor/topbar"
import {CodeEditorHook} from "../../deps/live_monaco_editor/priv/static/live_monaco_editor.esm"

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  params: {_csrf_token: csrfToken},
  hooks: {...colocatedHooks, CodeEditorHook},
})

topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

liveSocket.connect()

// Show compile errors and replay check refusals as markers in the editor.
let programEditor = null
window.addEventListener("lme:editor_mounted", event => {
  programEditor = event.detail.editor.standalone_code_editor
})
window.addEventListener("phx:editor_markers", event => {
  if (!programEditor || !window.monaco) return
  const model = programEditor.getModel()
  const markers = event.detail.markers.map(({line, message}) => ({
    startLineNumber: line,
    endLineNumber: line,
    startColumn: model.getLineFirstNonWhitespaceColumn(line) || 1,
    endColumn: model.getLineMaxColumn(line),
    message,
    severity: window.monaco.MarkerSeverity.Error,
  }))
  window.monaco.editor.setModelMarkers(model, "sturdy", markers)
})
