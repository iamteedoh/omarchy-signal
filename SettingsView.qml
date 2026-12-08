// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as QQC
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

// Native settings screen for the GUI client, shared by the chat window
// (ConversationView.qml) and the standalone dialog opened from the bar widget
// (Service.qml). Reads the schema and values from `omarchy-signal settings --json`
// so the GUI never drifts from config.py, and writes changes through the same
// CLI so live keys reload the bridge and shell at once.
Item {
  id: root

  required property string cliPath
  property bool active: true
  property string configFile: ""
  property var items: []
  property string activeSection: "All"
  property string filterText: ""
  property string statusNotice: ""
  property bool statusError: false
  property bool loading: false
  property var saveQueue: []
  property var inflightSave: null

  signal requestClose()

  readonly property color fg: Commons.Color.popups.text
  readonly property color dim: Util.alpha(Commons.Color.popups.text, 0.58)
  readonly property color hairline: Util.alpha(Commons.Color.popups.text, 0.14)

  readonly property var sections: {
    var list = ["All"]
    var seen = {}
    for (var i = 0; i < root.items.length; i++) {
      var sec = root.items[i].section || "General"
      if (!seen[sec]) { seen[sec] = true; list.push(sec) }
    }
    return list
  }

  readonly property var visibleRows: {
    var q = Model.singleLine(root.filterText, 80).toLowerCase()
    var rows = []
    var lastSec = ""
    for (var i = 0; i < root.items.length; i++) {
      var it = root.items[i]
      if (!q && root.activeSection !== "All" && it.section !== root.activeSection) continue
      if (q) {
        var hay = ((it.label || "") + " " + (it.key || "") + " " + (it.help || "") + " " + (it.section || "")).toLowerCase()
        if (hay.indexOf(q) < 0) continue
      }
      if (it.section !== lastSec) {
        lastSec = it.section
        rows.push({ isHeader: true, section: it.section, key: "hdr:" + it.section })
      }
      rows.push({ isHeader: false, item: it, key: it.key })
    }
    return rows
  }

  function load() {
    root.loading = true
    root.statusError = false
    root.filterText = ""
    filterField.text = ""
    loadProc.run([root.cliPath, "settings", "--json"])
    Qt.callLater(function() { if (root.active) filterField.forceActiveFocus() })
  }

  function applyLocalValue(key, val) {
    var next = root.items.slice()
    for (var i = 0; i < next.length; i++) {
      if (next[i].key === key) {
        var copy = Object.assign({}, next[i])
        copy.value = val
        next[i] = copy
        break
      }
    }
    root.items = next
  }

  function saveSetting(key, val) {
    root.applyLocalValue(key, val)
    root.statusError = false
    var q = root.saveQueue.slice()
    var replaced = false
    for (var i = 0; i < q.length; i++) {
      if (q[i].key === key) { q[i] = { key: key, value: val }; replaced = true; break }
    }
    if (!replaced) q.push({ key: key, value: val })
    root.saveQueue = q
    root.flushQueue()
  }

  function stepInt(item, delta) {
    var cur = Number(item.value) || 0
    var step = Number(item.step) || 1
    var lo = Number(item.min)
    var hi = Number(item.max)
    var next = cur + delta * step
    if (item.key === "window_opacity") {
      if (cur === 0 && delta > 0) next = 50
      else if (cur <= 50 && delta < 0) next = 0
    }
    if (isFinite(lo)) next = Math.max(lo, next)
    if (isFinite(hi)) next = Math.min(hi, next)
    if (next !== cur) root.saveSetting(item.key, next)
  }

  function flushQueue() {
    if (saveProc.busy || root.saveQueue.length === 0) return
    var q = root.saveQueue.slice()
    var job = q.shift()
    root.saveQueue = q
    root.inflightSave = job
    var strVal = typeof job.value === "boolean" ? (job.value ? "true" : "false") : String(job.value)
    saveProc.run([root.cliPath, "settings", "--json", job.key, strVal])
  }

  BoundedProcess {
    id: loadProc
    maxChars: 256 * 1024
    timeoutMs: 10000
    onFinished: function(ok, text) {
      root.loading = false
      if (!ok) { root.statusError = true; root.statusNotice = "Could not read settings"; return }
      var obj = null
      try { obj = JSON.parse(text) } catch (e) { obj = null }
      if (!obj || !Array.isArray(obj.items)) { root.statusError = true; root.statusNotice = "Invalid settings output"; return }
      root.configFile = String(obj.configFile || "")
      root.items = obj.items
    }
  }

  BoundedProcess {
    id: saveProc
    maxChars: 64 * 1024
    timeoutMs: 15000
    onFinished: function(ok, text) {
      var job = root.inflightSave
      root.inflightSave = null
      var obj = null
      try { obj = JSON.parse(text) } catch (e) { obj = null }
      if (ok && obj && !obj.error) {
        if (job && "value" in obj) root.applyLocalValue(job.key, obj.value)
        root.statusError = false
        root.statusNotice = obj.restartRequired
          ? "Saved — takes effect after restarting omarchy-signal"
          : "Saved"
        noticeTimer.restart()
      } else {
        root.statusError = true
        root.statusNotice = Model.singleLine((obj && obj.error) || "Could not save setting", 160)
        loadProc.run([root.cliPath, "settings", "--json"])
      }
      root.flushQueue()
    }
  }

  Timer {
    id: noticeTimer
    interval: 4000
    onTriggered: if (!root.statusError) root.statusNotice = ""
  }

  ColumnLayout {
    anchors.fill: parent
    spacing: Style.space(10)

    // Header
    RowLayout {
      Layout.fillWidth: true
      spacing: Style.space(10)
      Text {
        text: "󰒓"
        textFormat: Text.PlainText
        color: Commons.Color.accent
        font.family: Style.font.family
        font.pixelSize: Style.font.iconLarge
      }
      Text {
        text: "Settings"
        textFormat: Text.PlainText
        color: root.fg
        font.family: Style.font.family
        font.pixelSize: Style.font.title
        font.bold: true
        font.capitalization: Font.AllUppercase
        font.letterSpacing: Math.max(0.5, Style.font.title * 0.08)
      }
      HudLabel {
        Layout.fillWidth: true
        text: root.configFile ? root.configFile.replace(/^\/home\/[^/]+/, "~") : "// config"
        elide: Text.ElideMiddle
        foreground: root.fg
        strength: 0.45
      }
      Button {
        iconText: "󰅖"
        tooltipText: "Close settings (Esc)"
        onClicked: root.requestClose()
      }
    }

    HudRule { Layout.fillWidth: true; foreground: root.fg }

    // Section tabs + search filter
    RowLayout {
      Layout.fillWidth: true
      spacing: Style.space(6)
      Flow {
        Layout.fillWidth: true
        Layout.preferredWidth: 0
        spacing: Style.space(4)
        Repeater {
          model: root.sections
          delegate: Button {
            required property string modelData
            bordered: true
            text: modelData
            fontSize: Style.font.caption
            horizontalPadding: Style.space(8)
            verticalPadding: Style.space(3)
            selected: root.filterText.length === 0 && root.activeSection === modelData
            onClicked: {
              root.activeSection = modelData
              root.filterText = ""
              filterField.text = ""
              settingsList.contentY = 0
            }
          }
        }
      }
      TextField {
        id: filterField
        Layout.preferredWidth: Style.space(180)
        foreground: root.fg
        verticalPadding: Style.space(4)
        placeholderText: "Filter settings…"
        onTextChanged: { root.filterText = text; settingsList.contentY = 0 }
        QQC.ContextMenu.menu: null
        PasteGuard { id: settingsFilterPaste; target: filterField; cliPath: root.cliPath; singleLine: true }
        Keys.onEscapePressed: function(e) {
          if (text.length > 0) text = ""
          else root.requestClose()
          e.accepted = true
        }
        Keys.onPressed: function(e) { settingsFilterPaste.handleKey(e) }
      }
    }

    // Settings list
    ListView {
      id: settingsList
      Layout.fillWidth: true
      Layout.fillHeight: true
      clip: true
      spacing: Style.space(6)
      boundsBehavior: Flickable.StopAtBounds
      model: root.visibleRows
      QQC.ScrollBar.vertical: QQC.ScrollBar { policy: QQC.ScrollBar.AsNeeded }

      delegate: Item {
        id: rowRoot
        required property var modelData
        width: settingsList.width - Style.space(8)
        implicitHeight: modelData.isHeader ? hdrRow.implicitHeight + Style.space(8) : itemBox.implicitHeight

        // Section heading
        RowLayout {
          id: hdrRow
          visible: rowRoot.modelData.isHeader === true
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          spacing: Style.space(8)
          HudLabel {
            text: rowRoot.modelData.section || ""
            foreground: Commons.Color.accent
            strength: 1
            font.bold: true
          }
          Rectangle {
            Layout.fillWidth: true
            height: 1
            color: root.hairline
          }
        }

        // Setting card
        Rectangle {
          id: itemBox
          visible: rowRoot.modelData.isHeader !== true
          width: parent.width
          implicitHeight: itemLayout.implicitHeight + Style.space(16)
          radius: Style.cornerRadius
          color: Style.normalFillFor(Commons.Color.popups.text, Commons.Color.accent)
          border.width: 1
          border.color: root.hairline

          readonly property var spec: rowRoot.modelData.item || ({})

          ColumnLayout {
            id: itemLayout
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: Style.space(8)
            spacing: Style.space(4)

            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(10)

              ColumnLayout {
                Layout.fillWidth: true
                spacing: Style.space(2)
                RowLayout {
                  Layout.fillWidth: true
                  spacing: Style.space(6)
                  Text {
                    text: itemBox.spec.label || itemBox.spec.key || ""
                    textFormat: Text.PlainText
                    color: root.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.body
                    font.bold: true
                  }
                  Text {
                    visible: itemBox.spec.restart === true
                    text: "(restart)"
                    textFormat: Text.PlainText
                    color: root.dim
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }
                  Item { Layout.fillWidth: true }
                }
                Text {
                  visible: (itemBox.spec.help || "").length > 0
                  Layout.fillWidth: true
                  text: itemBox.spec.help || ""
                  textFormat: Text.PlainText
                  wrapMode: Text.WordWrap
                  color: root.dim
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }

              // Bool toggle
              Button {
                visible: itemBox.spec.type === "bool"
                bordered: true
                selected: itemBox.spec.value === true
                text: itemBox.spec.value === true ? "On" : "Off"
                horizontalPadding: Style.space(12)
                onClicked: root.saveSetting(itemBox.spec.key, itemBox.spec.value !== true)
              }

              // Int stepper
              Row {
                visible: itemBox.spec.type === "int"
                spacing: Style.space(4)
                Button {
                  bordered: true
                  text: "−"
                  horizontalPadding: Style.space(8)
                  onClicked: root.stepInt(itemBox.spec, -1)
                }
                Rectangle {
                  width: Math.max(Style.space(52), intValText.implicitWidth + Style.space(12))
                  height: Style.spacing.controlHeight
                  radius: Style.cornerRadius
                  color: "transparent"
                  border.width: 1
                  border.color: root.hairline
                  Text {
                    id: intValText
                    anchors.centerIn: parent
                    text: String(itemBox.spec.value !== undefined ? itemBox.spec.value : "")
                    textFormat: Text.PlainText
                    color: root.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.body
                  }
                }
                Button {
                  bordered: true
                  text: "+"
                  horizontalPadding: Style.space(8)
                  onClicked: root.stepInt(itemBox.spec, 1)
                }
              }
            }

            // Choice buttons (wrapped below label when there are multiple choices)
            Flow {
              visible: itemBox.spec.type === "choice"
              Layout.fillWidth: true
              spacing: Style.space(4)
              Repeater {
                model: itemBox.spec.type === "choice" && Array.isArray(itemBox.spec.choices) ? itemBox.spec.choices : []
                delegate: Button {
                  required property string modelData
                  bordered: true
                  text: modelData
                  fontSize: Style.font.bodySmall
                  selected: itemBox.spec.value === modelData
                  onClicked: if (itemBox.spec.value !== modelData) root.saveSetting(itemBox.spec.key, modelData)
                }
              }
            }

            // Text / path input
            RowLayout {
              visible: itemBox.spec.type === "text" || itemBox.spec.type === "path"
              Layout.fillWidth: true
              spacing: Style.space(6)
              TextField {
                id: textValField
                Layout.fillWidth: true
                foreground: root.fg
                verticalPadding: Style.space(4)
                text: itemBox.spec.type === "text" || itemBox.spec.type === "path" ? String(itemBox.spec.value || "") : ""
                placeholderText: itemBox.spec.type === "path" ? "Empty = none" : ""
                QQC.ContextMenu.menu: null
                PasteGuard { id: valPaste; target: textValField; cliPath: root.cliPath; singleLine: true }
                Keys.onReturnPressed: root.saveSetting(itemBox.spec.key, textValField.text)
                Keys.onEscapePressed: function(e) { root.requestClose(); e.accepted = true }
                Keys.onPressed: function(e) { valPaste.handleKey(e) }
              }
              Button {
                bordered: true
                text: "Save"
                readonly property bool dirty: textValField.text !== String(itemBox.spec.value || "")
                enabled: dirty
                opacity: dirty ? 1 : 0.45
                onClicked: root.saveSetting(itemBox.spec.key, textValField.text)
              }
            }
          }
        }
      }

      Text {
        anchors.centerIn: parent
        visible: !root.loading && root.visibleRows.length === 0
        text: "No matching settings"
        textFormat: Text.PlainText
        color: root.dim
        font.family: Style.font.family
        font.pixelSize: Style.font.body
      }
    }

    // Status footer
    RowLayout {
      Layout.fillWidth: true
      spacing: Style.space(8)
      Text {
        Layout.fillWidth: true
        text: root.statusNotice.length > 0 ? root.statusNotice
              : (root.loading ? "Loading settings…" : "Live settings apply immediately · Esc closes")
        textFormat: Text.PlainText
        elide: Text.ElideRight
        color: root.statusError ? Commons.Color.urgent : (root.statusNotice.length > 0 ? Commons.Color.accent : root.dim)
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
      }
    }
  }
}
