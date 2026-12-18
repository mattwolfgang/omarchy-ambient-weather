import QtQuick
import QtQuick.Controls as Controls
import qs.Ui as Ui

// A text field that never lets Qt read the clipboard itself. Qt's paste reads
// the whole clipboard offer before the field sees it, with no size or time
// limit, inside the shell; another program owning the clipboard could stream
// text into it without end. Here every paste gesture (Ctrl+V and its
// variants, Shift+Insert, the Paste key, the context menu, and middle-click
// for the primary selection) runs `fetch.py --paste` in a child process
// instead, which reads at most 4 KiB within 2 seconds, and only that text is
// inserted. Text dragged onto the field is discarded unread.
//
// Qt never sees this field as editable: readOnly stays true. An editable
// TextInput re-reads the clipboard each time it changes, to update canPaste
// (clipboard dataChanged -> q_canPasteChanged -> mimeData()->text()), with
// the same unbounded read, whether or not the user pastes. Every Qt read is
// skipped for a read-only field, so this component does the editing itself:
// typed text, Backspace, Delete (with Ctrl for a word) and Cut. Qt still
// handles cursor movement, selection, Copy, Select All and Enter (accepted).
//
// A reply is inserted only if nothing happened since the paste was asked
// for: each request gets a number, and typing, moving the cursor, changing
// the selection, or leaving the field moves the number on and stops the
// helper, so a late reply is dropped rather than compared against the text.
Ui.TextField {
  id: root

  // Path to fetch.py.
  property string helperScript: ""
  property string pasteError: ""
  property int pasteRequest: 0
  property int pendingRequest: -1
  property int pasteStart: 0
  property int pasteEnd: 0
  property bool applyingPaste: false
  readonly property bool pasteBusy: pasteHelper.waiting

  maximumLength: 256
  // Never set this false; see above.
  readOnly: true
  // Qt suppresses or clears the native caret on readOnly fields in Qt 6.12,
  // so draw our own caret directly from cursorRectangle below.
  cursorVisible: false
  // Nor does it take focus on a click.
  onPressed: forceActiveFocus()

  property bool caretOn: true
  function resetCaretBlink() {
    caretOn = true
    if (activeFocus && enabled) caretTimer.restart()
  }

  function invalidatePaste() {
    if (applyingPaste) return
    pasteRequest++
    pendingRequest = -1
    if (pasteHelper.waiting) pasteHelper.cancel()
  }

  function requestPaste(primary) {
    if (!enabled || pasteBusy || helperScript === "") return
    forceActiveFocus()
    pasteError = ""
    pasteStart = Math.min(selectionStart, selectionEnd)
    pasteEnd = Math.max(selectionStart, selectionEnd)
    pasteRequest++
    pendingRequest = pasteRequest
    if (!pasteHelper.run(["--paste", primary ? "primary" : "clipboard"], "")) {
      pendingRequest = -1
    }
  }

  function failPaste(message) {
    pendingRequest = -1
    pasteError = message
    errorTimer.restart()
  }

  function receivePaste(value, error) {
    var request = pendingRequest
    pendingRequest = -1
    if (request < 0 || request !== pasteRequest || !activeFocus || !enabled) return
    if (!value || value.ok !== true || typeof value.text !== "string") {
      failPaste(value && typeof value.error === "string" ? value.error.slice(0, 200)
        : (error === "Timed out" ? "The clipboard didn't answer in time" : "Couldn't paste the clipboard"))
      return
    }
    applyingPaste = true
    replaceRange(pasteStart, pasteEnd, value.text)
    applyingPaste = false
    pasteRequest++
  }

  // Replaces text[start, end) with value, cut to fit maximumLength, and puts
  // the cursor after it. insert() and remove() work on a read-only field.
  function replaceRange(start, end, value) {
    var room = Math.max(0, maximumLength - (length - (end - start)))
    var incoming = String(value).slice(0, room)
    remove(start, end)
    insert(start, incoming)
    cursorPosition = start + incoming.length
  }

  function hasSelection() { return selectionStart !== selectionEnd }

  function deleteSelection() {
    replaceRange(Math.min(selectionStart, selectionEnd), Math.max(selectionStart, selectionEnd), "")
  }

  // Where Ctrl+Backspace / Ctrl+Delete stop: across spaces, then a word.
  function wordBefore(pos) {
    var t = text.slice(0, pos)
    return t.length - t.match(/\S*\s*$/)[0].length
  }

  function wordAfter(pos) {
    return pos + text.slice(pos).match(/^\s*\S*/)[0].length
  }

  // One character before / after pos, keeping a surrogate pair (emoji) whole.
  function charBefore(pos) {
    var lo = text.charCodeAt(pos - 1), hi = text.charCodeAt(pos - 2)
    return pos >= 2 && lo >= 0xDC00 && lo <= 0xDFFF && hi >= 0xD800 && hi <= 0xDBFF ? pos - 2 : pos - 1
  }

  function charAfter(pos) {
    var hi = text.charCodeAt(pos), lo = text.charCodeAt(pos + 1)
    return hi >= 0xD800 && hi <= 0xDBFF && lo >= 0xDC00 && lo <= 0xDFFF ? pos + 2 : pos + 1
  }

  // Printable text only: no control characters.
  function typeable(value) {
    return value.length > 0 && !/[\u0000-\u001f\u007f-\u009f]/.test(value)
  }

  function cutSelection() {
    if (!hasSelection() || password) return
    copy()
    deleteSelection()
  }

  onTextEdited: { invalidatePaste(); resetCaretBlink() }
  onTextChanged: resetCaretBlink()
  onCursorPositionChanged: { invalidatePaste(); resetCaretBlink() }
  onSelectionStartChanged: { invalidatePaste(); resetCaretBlink() }
  onSelectionEndChanged: { invalidatePaste(); resetCaretBlink() }
  onActiveFocusChanged: {
    if (!activeFocus) invalidatePaste()
    resetCaretBlink()
  }
  onEnabledChanged: { invalidatePaste(); resetCaretBlink() }

  Keys.priority: Keys.BeforeItem
  Keys.onPressed: function(event) {
    var ctrl = (event.modifiers & Qt.ControlModifier) !== 0
    var shift = (event.modifiers & Qt.ShiftModifier) !== 0
    if (event.matches(StandardKey.Paste) || event.key === Qt.Key_Paste
        || (ctrl && event.key === Qt.Key_V) || (shift && event.key === Qt.Key_Insert)) {
      event.accepted = true
      root.requestPaste(false)
      return
    }
    if (!root.enabled) return
    var alt = (event.modifiers & (Qt.AltModifier | Qt.MetaModifier)) !== 0
    var pos = root.cursorPosition
    if (event.matches(StandardKey.Cut)) {
      event.accepted = true
      root.cutSelection()
    } else if (event.key === Qt.Key_Backspace && !alt) {
      event.accepted = true
      if (root.hasSelection()) root.deleteSelection()
      else if (pos > 0) root.replaceRange(ctrl ? root.wordBefore(pos) : root.charBefore(pos), pos, "")
    } else if (event.key === Qt.Key_Delete && !alt && !shift) {
      event.accepted = true
      if (root.hasSelection()) root.deleteSelection()
      else if (pos < root.length) root.replaceRange(pos, ctrl ? root.wordAfter(pos) : root.charAfter(pos), "")
    } else if (!ctrl && !alt && root.typeable(event.text)) {
      event.accepted = true
      root.replaceRange(Math.min(root.selectionStart, root.selectionEnd),
                        Math.max(root.selectionStart, root.selectionEnd), event.text)
    }
  }

  // Takes the whole middle-button gesture before the field can paste the
  // primary selection, and the right button for the menu below.
  MouseArea {
    anchors.fill: parent
    acceptedButtons: Qt.MiddleButton | Qt.RightButton
    cursorShape: Qt.IBeamCursor
    onPressed: function(mouse) {
      root.forceActiveFocus()
      if (mouse.button === Qt.MiddleButton) {
        root.cursorPosition = root.positionAt(mouse.x, mouse.y)
        root.requestPaste(true)
      } else {
        menu.popup()
      }
    }
  }

  // Accepted so nothing else reads a drop, and never read here.
  DropArea {
    anchors.fill: parent
    onEntered: function(drag) { drag.accepted = true }
    onDropped: function(drop) { drop.accepted = true }
  }

  // Replaces the style's menu, whose Paste would use Qt's own reader.
  Controls.ContextMenu.menu: menu
  Controls.Menu {
    id: menu
    Controls.MenuItem { text: qsTr("Cut"); enabled: root.selectedText.length > 0 && root.enabled && !root.password; onTriggered: root.cutSelection() }
    Controls.MenuItem { text: qsTr("Copy"); enabled: root.selectedText.length > 0 && !root.password; onTriggered: root.copy() }
    Controls.MenuItem { text: qsTr("Paste"); enabled: root.enabled && !root.pasteBusy; onTriggered: root.requestPaste(false) }
    Controls.MenuItem { text: qsTr("Select all"); onTriggered: root.selectAll() }
  }

  // The helper stops itself after 2 seconds; this deadline is the backstop.
  Helper {
    id: pasteHelper
    script: root.helperScript
    timeoutMs: 4000
    replyLimit: 64 * 1024
    onDone: function(data, error) { root.receivePaste(data, error) }
  }

  // Explicit blinking caret for readOnly fields, anchored to Qt's exact
  // cursorRectangle (which already accounts for padding and text scrolling).
  Rectangle {
    id: caret
    z: 2
    visible: root.activeFocus && root.enabled && root.caretOn && !root.hasSelection()
    x: Math.round(root.cursorRectangle.x)
    y: Math.round(root.cursorRectangle.y + 1)
    width: 1.5
    height: Math.max(10, Math.round(root.cursorRectangle.height - 2))
    color: root.foreground
  }

  Timer {
    id: caretTimer
    interval: 530
    repeat: true
    running: root.activeFocus && root.enabled && !root.hasSelection()
    onTriggered: root.caretOn = !root.caretOn
  }

  Timer {
    id: errorTimer
    interval: 6000
    onTriggered: root.pasteError = ""
  }
}
