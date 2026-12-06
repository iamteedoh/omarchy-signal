// SPDX-License-Identifier: GPL-3.0-or-later
// Author: Tito Valentin
// Name of Program: omarchy-signal recording save bar
// Date Created: 2026-12-06
// Description: Reusable toggle/radio save control for audio and video preview screens with filename editing, default or per-clip folder selection, and separate-file saving for trimmed clips.
import QtQuick
import QtQuick.Controls as QQC
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

ColumnLayout {
  id: root

  property string kind: "audio"            // "audio" | "video"
  property bool saveEnabled: true          // master toggle (defaults ON)
  property bool perContactFolder: true     // create per-contact subfolder under default folder (defaults ON)
  property string contactName: ""          // person or group name for per-contact subfolder
  property string defaultFolder: "~/Signal Recordings"
  property string folder: "~/Signal Recordings"
  property string fileName: ""             // editable stem (without extension)
  property string extension: ".m4a"
  property bool isTrimmed: false
  property bool busy: false
  property bool saving: false
  property string savedFilename: ""
  property string savedDir: ""
  property string saveError: ""
  property bool dirty: false               // true when filename/folder changed since last save
  property bool trimmedSaved: false
  property string cliPath: ""
  property color fg: Commons.Color.popups.text

  signal toggleSaveEnabled(bool on)
  signal togglePerContactFolder(bool on)
  signal fileNameEdited(string name)
  signal folderChosen(string dir, bool setDefault)
  signal requestSave(string dir, string name, bool setDefault)

  property bool drawerOpen: false
  readonly property color recRed: "#ef4444"
  readonly property string contactSlug: Model.contactFileSlug(root.contactName)
  readonly property bool needsTrimSave: root.saveEnabled && root.isTrimmed && !root.trimmedSaved
  readonly property bool isDefaultFolder: (root.folder || "").trim() === Model.recordingSaveFolder(root.defaultFolder, root.contactName, root.perContactFolder)
  readonly property var quickFolders: root.kind === "video"
      ? [
          { label: "Signal Recordings", path: "~/Signal Recordings" },
          { label: "Videos", path: "~/Videos" },
          { label: "Downloads", path: "~/Downloads" },
          { label: "Desktop", path: "~/Desktop" }
        ]
      : [
          { label: "Signal Recordings", path: "~/Signal Recordings" },
          { label: "Music", path: "~/Music" },
          { label: "Downloads", path: "~/Downloads" },
          { label: "Desktop", path: "~/Desktop" }
        ]

  function shortFolder(dir) {
    var d = String(dir || "").trim()
    if (!d) return "~/Signal Recordings"
    if (d.length <= 24) return d
    var parts = d.split("/")
    var tail = parts[parts.length - 1] || d
    return "…/" + tail
  }

  onFileNameChanged: {
    if (nameField.text !== root.fileName) nameField.text = root.fileName
  }
  onFolderChanged: {
    if (folderField.text !== root.folder) folderField.text = root.folder
  }
  onSaveEnabledChanged: {
    if (!root.saveEnabled) root.drawerOpen = false
  }

  spacing: Style.space(5)

  // Hairline separator above the save strip
  Rectangle {
    Layout.fillWidth: true
    implicitHeight: 1
    color: Util.alpha(root.fg, 0.12)
  }

  // ---- Main save strip: unmistakable Auto-save switch on left, rename + folder + action button on right
  RowLayout {
    Layout.fillWidth: true
    spacing: Style.space(8)

    // Classic sliding toggle switch (ON by default) — clearly a preference switch, not a Save button
    Item {
      id: autoSaveSwitch
      implicitWidth: switchRow.implicitWidth + Style.space(4)
      implicitHeight: Style.spacing.controlHeight

      Row {
        id: switchRow
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(7)

        // Sliding pill track + thumb
        Rectangle {
          id: switchTrack
          anchors.verticalCenter: parent.verticalCenter
          width: Math.max(28, Style.space(30))
          height: Math.max(16, Style.space(16))
          radius: height / 2
          color: root.saveEnabled
                 ? Util.alpha(Commons.Color.accent, switchHover.containsMouse ? 0.42 : 0.30)
                 : Util.alpha(root.fg, switchHover.containsMouse ? 0.16 : 0.10)
          border.width: 1
          border.color: root.saveEnabled
                        ? Commons.Color.accent
                        : Util.alpha(root.fg, switchHover.containsMouse ? 0.45 : 0.32)

          Rectangle {
            id: switchThumb
            anchors.verticalCenter: parent.verticalCenter
            width: Math.max(10, switchTrack.height - 6)
            height: width
            radius: width / 2
            x: root.saveEnabled ? (switchTrack.width - width - 3) : 3
            color: root.saveEnabled ? Commons.Color.accent : Util.alpha(root.fg, 0.55)
            Behavior on x { NumberAnimation { duration: 120; easing.type: Easing.OutCubic } }
          }
        }

        Text {
          anchors.verticalCenter: parent.verticalCenter
          text: "Auto-save"
          textFormat: Text.PlainText
          color: root.saveEnabled ? root.fg : Util.alpha(root.fg, 0.6)
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
          font.bold: root.saveEnabled
        }
      }

      MouseArea {
        id: switchHover
        anchors.fill: parent
        hoverEnabled: true
        enabled: !root.busy
        cursorShape: Qt.PointingHandCursor
        onClicked: root.toggleSaveEnabled(!root.saveEnabled)
      }
    }

    // Off-state hint so the bar stays balanced when auto-save is turned off
    HudLabel {
      visible: !root.saveEnabled
      Layout.fillWidth: true
      text: "Off  ·  turn on to save clips automatically"
      foreground: root.fg
      strength: 0.48
      elide: Text.ElideRight
    }

    // Editable filename input (when save is enabled)
    TextField {
      id: nameField
      visible: root.saveEnabled
      Layout.fillWidth: true
      Layout.minimumWidth: Style.space(120)
      foreground: root.fg
      placeholderText: "Clip name"
      text: root.fileName
      verticalPadding: Style.space(4)
      enabled: !root.busy && !root.saving
      QQC.ContextMenu.menu: null
      PasteGuard { id: namePaste; target: nameField; cliPath: root.cliPath; singleLine: true; maxChars: 120 }
      onTextEdited: root.fileNameEdited(text)
      Keys.onPressed: function(event) {
        if (namePaste.handleKey(event)) return
        if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
          event.accepted = true
          root.requestSave(root.folder, nameField.text, false)
        }
      }
    }

    HudLabel {
      visible: root.saveEnabled && root.extension.length > 0
      text: root.extension
      foreground: root.fg
      strength: 0.55
    }

    // Folder selector button (opens folder drawer)
    Button {
      visible: root.saveEnabled
      bordered: true
      selected: root.drawerOpen
      iconText: "󰉋"
      text: root.shortFolder(root.folder)
      enabled: !root.busy && !root.saving
      tooltipText: "Folder: " + root.folder + (root.isDefaultFolder ? " (default)" : " (this clip only)") + " — click to change"
      onClicked: root.drawerOpen = !root.drawerOpen
    }

    // Explicit Save / Save trimmed / Saved button
    Button {
      visible: root.saveEnabled
      bordered: true
      iconText: root.saving ? "󰔟" : (root.needsTrimSave || root.dirty || root.savedFilename.length === 0 ? "󰆓" : "󰄬")
      text: root.saving ? "Saving…"
            : root.needsTrimSave ? "Save trimmed"
            : root.dirty ? "Save copy"
            : root.savedFilename.length > 0 ? "Saved" : "Save"
      foreground: root.needsTrimSave || root.dirty || root.savedFilename.length === 0 ? Commons.Color.accent : root.fg
      enabled: !root.busy && !root.saving && (nameField.text.trim().length > 0 || root.fileName.length > 0)
      tooltipText: root.needsTrimSave
                   ? "Save the trimmed clip as a separate new file"
                   : root.dirty
                   ? "Save a copy with this name and folder"
                   : root.savedFilename.length > 0
                   ? ("Saved as " + root.savedFilename + " in " + root.savedDir + " — click to save another copy")
                   : ("Save clip to " + root.folder)
      onClicked: root.requestSave(root.folder, nameField.text.trim() || root.fileName, false)
    }
  }

  // ---- Compact confirmation / error status line
  RowLayout {
    visible: root.saveEnabled && (root.saveError.length > 0 || root.savedFilename.length > 0 || root.needsTrimSave)
    Layout.fillWidth: true
    spacing: Style.space(6)

    HudLabel {
      Layout.fillWidth: true
      elide: Text.ElideMiddle
      foreground: root.saveError.length > 0 ? root.recRed : (root.needsTrimSave ? Commons.Color.accent : root.fg)
      strength: root.saveError.length > 0 ? 1.0 : (root.needsTrimSave ? 0.9 : 0.58)
      text: {
        if (root.saveError.length > 0) return "Save failed · " + Model.singleLine(root.saveError, 96)
        var parts = []
        if (root.savedFilename.length > 0) parts.push("Saved " + root.savedFilename + " → " + (root.savedDir || root.folder))
        if (root.needsTrimSave) parts.push("Trimmed clip will save as a new file")
        return parts.join("  ·  ")
      }
    }
  }

  // ---- Expandable folder picker drawer (choose another folder once OR update default)
  Rectangle {
    visible: root.saveEnabled && root.drawerOpen
    Layout.fillWidth: true
    implicitHeight: drawerCol.implicitHeight + Style.space(14)
    radius: Math.min(Style.cornerRadius, Style.space(4))
    color: Util.alpha(Commons.Color.background, 0.55)
    border.width: 1
    border.color: Util.alpha(root.fg, 0.16)

    ColumnLayout {
      id: drawerCol
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.margins: Style.space(7)
      spacing: Style.space(6)

      RowLayout {
        Layout.fillWidth: true
        spacing: Style.space(6)
        HudLabel {
          text: (root.kind === "video" ? "Default video folder: " : "Default audio folder: ") + root.defaultFolder
          foreground: root.fg
          strength: 0.68
          Layout.fillWidth: true
          elide: Text.ElideMiddle
        }
        // Per-contact subfolder toggle (ON by default)
        Item {
          implicitWidth: subRow.implicitWidth + Style.space(4)
          implicitHeight: Style.spacing.controlHeight
          Row {
            id: subRow
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(6)
            Rectangle {
              id: subTrack
              anchors.verticalCenter: parent.verticalCenter
              width: Math.max(26, Style.space(28))
              height: Math.max(14, Style.space(15))
              radius: height / 2
              color: root.perContactFolder
                     ? Util.alpha(Commons.Color.accent, subHover.containsMouse ? 0.42 : 0.30)
                     : Util.alpha(root.fg, subHover.containsMouse ? 0.16 : 0.10)
              border.width: 1
              border.color: root.perContactFolder ? Commons.Color.accent : Util.alpha(root.fg, 0.35)
              Rectangle {
                anchors.verticalCenter: parent.verticalCenter
                width: Math.max(8, subTrack.height - 6)
                height: width
                radius: width / 2
                x: root.perContactFolder ? (subTrack.width - width - 3) : 3
                color: root.perContactFolder ? Commons.Color.accent : Util.alpha(root.fg, 0.55)
                Behavior on x { NumberAnimation { duration: 120; easing.type: Easing.OutCubic } }
              }
            }
            Text {
              anchors.verticalCenter: parent.verticalCenter
              text: root.contactSlug.length > 0 ? ("Folder per contact (/" + root.contactSlug + ")") : "Folder per contact"
              textFormat: Text.PlainText
              color: root.perContactFolder ? root.fg : Util.alpha(root.fg, 0.6)
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.bold: root.perContactFolder
            }
          }
          MouseArea {
            id: subHover
            anchors.fill: parent
            hoverEnabled: true
            enabled: !root.busy
            cursorShape: Qt.PointingHandCursor
            onClicked: root.togglePerContactFolder(!root.perContactFolder)
          }
        }
        Button {
          iconText: "󰅖"
          tooltipText: "Close folder picker"
          onClicked: root.drawerOpen = false
        }
      }

      Flow {
        Layout.fillWidth: true
        spacing: Style.space(5)
        Repeater {
          model: root.quickFolders
          delegate: Button {
            required property var modelData
            readonly property string resolvedPath: Model.recordingSaveFolder(modelData.path, root.contactName, root.perContactFolder)
            bordered: true
            text: modelData.label + (modelData.path === root.defaultFolder ? " ★" : "")
            selected: folderField.text.trim() === resolvedPath || folderField.text.trim() === modelData.path
            tooltipText: resolvedPath
            onClicked: {
              folderField.text = resolvedPath
              root.folderChosen(resolvedPath, false)
            }
          }
        }
      }

      RowLayout {
        Layout.fillWidth: true
        spacing: Style.space(6)

        TextField {
          id: folderField
          Layout.fillWidth: true
          foreground: root.fg
          placeholderText: "~/Signal Recordings"
          text: root.folder
          verticalPadding: Style.space(4)
          QQC.ContextMenu.menu: null
          PasteGuard { id: folderPaste; target: folderField; cliPath: root.cliPath; singleLine: true; maxChars: 240 }
          Keys.onPressed: function(event) {
            if (folderPaste.handleKey(event)) return
            if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
              event.accepted = true
              var chosen = folderField.text.trim() || root.defaultFolder
              root.folderChosen(chosen, false)
              root.drawerOpen = false
            }
          }
        }

        Button {
          bordered: true
          text: "Use once"
          enabled: folderField.text.trim().length > 0
          tooltipText: "Use this folder for this clip only"
          onClicked: {
            root.folderChosen(folderField.text.trim(), false)
            root.drawerOpen = false
          }
        }

        Button {
          bordered: true
          text: root.kind === "video" ? "Set video default" : "Set audio default"
          foreground: Commons.Color.accent
          enabled: folderField.text.trim().length > 0
          tooltipText: root.kind === "video"
                       ? "Make this your default folder for all future video clips"
                       : "Make this your default folder for all future audio clips"
          onClicked: {
            root.folderChosen(folderField.text.trim(), true)
            root.drawerOpen = false
          }
        }
      }
    }
  }
}
