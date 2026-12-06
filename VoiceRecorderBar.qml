// SPDX-License-Identifier: GPL-3.0-or-later
// Author: Tito Valentin
// Name of Program: omarchy-signal voice recorder bar
// Date Created: 2026-12-06
// Description: Voice note recording (with pause/resume, live waveform, and size/time telemetry) and pre-send preview panel above the composer.
import QtQuick
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Calls.js" as Calls
import "Model.js" as Model

// Three states above the composer (matching VideoRecorderBar):
//   1. Ready: telemetry chips (max length, size cap, codec) + Start recording button.
//   2. Recording / Paused: pulsing dot, elapsed clock, pause/resume, live
//      HudWaveform from the microphone, remaining-time & size telemetry chips,
//      plus Cancel, Stop (to preview) and Send now.
//   3. Preview: stopped voice note ready to listen to (with playback waveform),
//      trim with In/Out handles, auto-save / rename / folder picker, retake,
//      discard or send as a Signal voice message.
Item {
  id: bar

  property bool open: false
  property bool recording: false
  property bool paused: false
  property bool busy: false
  property real durationMs: 0
  property real estimatedBytes: 0
  property real maxBytes: 95 * 1024 * 1024
  property real maxDurationMs: 0
  property real remainingMs: 0
  property string codec: "AAC 64K"
  property bool limitReached: false
  property string micName: ""
  property var liveLevels: []
  property real currentLevel: 0
  property real peakLevel: 0
  property bool telemetry: true

  // Recorded-but-unsent voice note preview.
  property string draftPath: ""
  property real draftDurationMs: 0
  property real draftSizeBytes: 0
  property bool previewPlaying: false
  property real previewPositionMs: 0
  property var previewLevels: []
  property real previewCurrentLevel: 0
  property real previewPeakLevel: 0
  property real trimStartMs: 0
  property real trimEndMs: 0

  // Clip saving state (wired from ConversationView / Service).
  property bool saveEnabled: true
  property bool perContactFolder: true
  property string contactName: ""
  property bool muteScrubAudio: false
  property string defaultSaveFolder: "~/Signal Recordings"
  property string saveFolder: "~/Signal Recordings"
  property string saveFileName: ""
  property bool savingClip: false
  property string savedFilename: ""
  property string savedDir: ""
  property int savedFileCount: 0
  property string saveError: ""
  property bool saveDirty: false
  property bool trimmedSaved: false
  property bool confirmDiscardOpen: false
  property string cliPath: ""

  property color fg: Commons.Color.popups.text
  property real animMs: 160

  signal startRecord()
  signal closeRecorder()
  signal pauseRecord()
  signal resumeRecord()
  signal stopRecord(bool sendImmediately)
  signal cancelRecord()
  signal togglePreviewPlay()
  signal seekPreview(real ratio)
  signal scrubPreview(real ratio, bool active)
  signal sendDraft(real trimStartMs, real trimEndMs, bool isTrimmed)
  signal retakeDraft()
  signal discardDraft(bool deleteSavedFiles)
  signal trimRangeChanged(real startMs, real endMs, bool trimmed)
  signal toggleSaveEnabled(bool on)
  signal togglePerContactFolder(bool on)
  signal toggleMuteScrub(bool muted)
  signal saveFileNameEdited(string name)
  signal saveFolderChosen(string dir, bool setDefault)
  signal requestSaveClip(string path, real trimStartMs, real trimEndMs, bool isTrimmed, string dir, string name, bool setDefault)

  readonly property bool hasDraft: !bar.recording && bar.draftPath.length > 0
  readonly property bool isReady: bar.open && !bar.recording && !bar.hasDraft
  readonly property bool shown: bar.open || bar.recording || bar.hasDraft
  readonly property bool finalCountdown: bar.recording && !bar.paused && bar.maxDurationMs > 0 && (bar.limitReached || bar.remainingMs <= 10000)
  readonly property bool nearLimit: bar.maxDurationMs > 0 && (bar.limitReached || bar.remainingMs <= 30000)
  readonly property real effectiveTrimEndMs: bar.trimEndMs > 0 ? Math.min(bar.draftDurationMs, bar.trimEndMs) : bar.draftDurationMs
  readonly property real trimmedDurationMs: Math.max(0, bar.effectiveTrimEndMs - bar.trimStartMs)
  readonly property bool isTrimmed: bar.draftDurationMs > 500 && (bar.trimStartMs > 0 || bar.effectiveTrimEndMs < bar.draftDurationMs - 100)
  readonly property color recRed: "#ef4444"
  readonly property color tone: bar.recording ? (bar.paused && !bar.limitReached ? Commons.Color.accent : bar.recRed) : Commons.Color.accent

  onDraftPathChanged: {
    bar.trimStartMs = 0
    bar.trimEndMs = 0
    bar.confirmDiscardOpen = false
  }
  onRecordingChanged: if (bar.recording) bar.confirmDiscardOpen = false

  function setTrimStart(ms) {
    var end = bar.effectiveTrimEndMs
    var next = Math.max(0, Math.min(Math.max(0, end - 300), Math.round(ms)))
    if (next !== bar.trimStartMs) {
      bar.trimStartMs = next
      bar.trimRangeChanged(bar.trimStartMs, bar.effectiveTrimEndMs, bar.isTrimmed)
    }
  }

  function setTrimEnd(ms) {
    var dur = bar.draftDurationMs
    var next = Math.max(bar.trimStartMs + 300, Math.min(dur, Math.round(ms)))
    if (next !== bar.trimEndMs) {
      bar.trimEndMs = next
      bar.trimRangeChanged(bar.trimStartMs, bar.effectiveTrimEndMs, bar.isTrimmed)
    }
  }

  implicitHeight: shown ? (content.implicitHeight + Style.space(18)) : 0
  visible: shown

  Rectangle {
    anchors.fill: parent
    radius: Math.min(Style.cornerRadius, Style.space(4))
    color: Util.alpha(bar.tone, 0.06)
    border.width: 1
    border.color: Util.alpha(bar.tone, 0.5)
  }

  HudFrame {
    anchors.fill: parent
    arm: Style.space(10)
    color: bar.tone
  }

  ColumnLayout {
    id: content
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.margins: Style.space(9)
    spacing: Style.space(7)

    // ---- Ready state (opened via mic button; waits for explicit Start recording click)
    ColumnLayout {
      visible: bar.isReady
      Layout.fillWidth: true
      spacing: Style.space(8)

      RowLayout {
        Layout.fillWidth: true
        spacing: Style.space(8)

        Rectangle {
          implicitWidth: Math.max(8, Style.space(10))
          implicitHeight: implicitWidth
          radius: implicitWidth / 2
          color: Commons.Color.accent
        }

        HudLabel {
          text: "Voice message"
          foreground: Commons.Color.accent
          strength: 1
          font.bold: true
        }

        HudLabel {
          Layout.fillWidth: true
          visible: bar.micName.length > 0
          elide: Text.ElideMiddle
          foreground: bar.fg
          strength: 0.55
          text: "MIC " + Model.singleLine(bar.micName, 36)
        }
        Item { visible: bar.micName.length === 0; Layout.fillWidth: true }

        Button {
          iconText: "󰅖"
          tooltipText: "Close voice recorder (Esc)"
          enabled: !bar.busy
          onClicked: bar.closeRecorder()
        }
      }

      RowLayout {
        Layout.fillWidth: true
        spacing: Style.space(8)

        Button {
          objectName: "voiceStartButton"
          bordered: true
          iconText: "\u{F044A}"
          text: "Start recording"
          foreground: bar.recRed
          enabled: !bar.busy
          tooltipText: "Start recording voice message"
          onClicked: bar.startRecord()
        }

        Flow {
          Layout.fillWidth: true
          spacing: Style.space(6)
          HudChip {
            visible: bar.maxDurationMs > 0
            foreground: bar.fg
            label: "Max length"
            value: Calls.clock(bar.maxDurationMs) || ""
            tone: Commons.Color.accent
            toned: true
          }
          HudChip {
            foreground: bar.fg
            label: "Size cap"
            value: Model.sizeLabel(bar.maxBytes)
          }
          HudChip {
            visible: bar.telemetry && bar.codec.length > 0
            foreground: bar.fg
            label: "Codec"
            value: bar.codec
          }
        }
      }
    }

    // ---- Recording / Paused header and controls
    RowLayout {
      visible: bar.recording
      Layout.fillWidth: true
      spacing: Style.space(6)

      Rectangle {
        implicitWidth: Math.max(8, Style.space(10))
        implicitHeight: implicitWidth
        radius: implicitWidth / 2
        color: bar.paused && !bar.limitReached ? Commons.Color.accent : bar.recRed
        opacity: 1
        SequentialAnimation on opacity {
          running: bar.recording && !bar.paused
          loops: Animation.Infinite
          alwaysRunToEnd: true
          NumberAnimation { to: 0.15; duration: 420; easing.type: Easing.InOutQuad }
          NumberAnimation { to: 1.0; duration: 420; easing.type: Easing.InOutQuad }
        }
      }

      HudLabel {
        text: (bar.limitReached ? "Limit reached  " : bar.paused ? "Paused  " : "Recording  ") + (Calls.clock(bar.durationMs) || "0:00")
        foreground: bar.paused && !bar.limitReached ? Commons.Color.accent : bar.recRed
        strength: 1
        font.bold: true
      }

      HudLabel {
        Layout.fillWidth: true
        visible: bar.micName.length > 0
        elide: Text.ElideMiddle
        foreground: bar.fg
        strength: 0.5
        text: "MIC " + Model.singleLine(bar.micName, 32)
      }

      Item { visible: bar.micName.length === 0; Layout.fillWidth: true }

      HudLabel {
        visible: !bar.paused
        foreground: bar.fg
        strength: 0.6
        text: "LVL " + Math.round(bar.currentLevel * 100) + "  PK " + Math.round(bar.peakLevel * 100)
      }

      Button {
        bordered: true
        text: "Cancel"
        enabled: !bar.busy
        tooltipText: "Discard recording (Esc)"
        onClicked: bar.cancelRecord()
      }
      Button {
        objectName: "voicePauseButton"
        bordered: true
        selected: bar.paused
        iconText: bar.paused ? "\u{F040A}" : "\u{F03E4}"
        text: bar.paused ? "Resume" : "Pause"
        enabled: !bar.busy && !(bar.paused && bar.limitReached)
        tooltipText: bar.paused ? "Continue recording" : "Pause recording without losing audio"
        onClicked: bar.paused ? bar.resumeRecord() : bar.pauseRecord()
      }
      Button {
        bordered: true
        iconText: "\u{F04DB}"
        text: "Stop"
        enabled: !bar.busy
        tooltipText: "Stop and preview before sending"
        onClicked: bar.stopRecord(false)
      }
      Button {
        bordered: true
        iconText: "󰒊"
        text: "Send"
        foreground: Commons.Color.accent
        enabled: !bar.busy
        tooltipText: "Finish and send voice message"
        onClicked: bar.stopRecord(true)
      }
    }

    // ---- Audio recording telemetry chips (size & remaining time before Signal's limit)
    Flow {
      visible: bar.recording && bar.maxDurationMs > 0
      Layout.fillWidth: true
      spacing: Style.space(5)
      HudChip {
        foreground: bar.fg
        label: "Size"
        value: "~" + (Model.sizeLabel(bar.estimatedBytes) || "0 B") + " / " + Model.sizeLabel(bar.maxBytes)
        tone: bar.nearLimit ? Commons.Color.urgent : Commons.Color.accent
        toned: bar.nearLimit
      }
      HudChip {
        foreground: bar.fg
        label: "Left"
        value: Calls.clock(bar.remainingMs) || "0:00"
        tone: bar.finalCountdown ? bar.recRed : (bar.nearLimit ? Commons.Color.urgent : Commons.Color.accent)
        toned: bar.nearLimit || bar.finalCountdown
        opacity: 1
        SequentialAnimation on opacity {
          running: bar.finalCountdown
          loops: Animation.Infinite
          alwaysRunToEnd: true
          NumberAnimation { to: 0.2; duration: 320; easing.type: Easing.InOutQuad }
          NumberAnimation { to: 1.0; duration: 320; easing.type: Easing.InOutQuad }
        }
      }
      HudChip {
        visible: bar.telemetry
        foreground: bar.fg
        label: "Max"
        value: Calls.clock(bar.maxDurationMs) || ""
      }
      HudChip {
        visible: bar.telemetry && bar.codec.length > 0
        foreground: bar.fg
        label: "Codec"
        value: bar.codec
      }
    }

    Item {
      visible: bar.recording
      Layout.fillWidth: true
      implicitHeight: Style.space(52)
      HudWaveform {
        objectName: "voiceRecordWave"
        anchors.fill: parent
        anchors.margins: Style.space(4)
        levels: bar.paused ? [] : bar.liveLevels
        foreground: bar.fg
        bar: Commons.Color.accent
        live: bar.recording && !bar.paused
      }
      HudFrame {
        anchors.fill: parent
        arm: Style.space(7)
        weight: 1
        color: Util.alpha(bar.fg, 0.4)
      }
    }

    // ---- Preview state (stopped, ready to listen / trim / save / send / discard)
    ColumnLayout {
      visible: bar.hasDraft
      Layout.fillWidth: true
      spacing: Style.space(6)

      RowLayout {
        Layout.fillWidth: true
        spacing: Style.space(8)

        Button {
          bordered: true
          selected: bar.previewPlaying
          iconText: bar.previewPlaying ? "\u{F03E4}" : "\u{F040A}"
          tooltipText: bar.previewPlaying ? "Pause preview" : "Listen to recording"
          foreground: bar.previewPlaying ? Commons.Color.accent : bar.fg
          onClicked: bar.togglePreviewPlay()
        }

        HudLabel {
          text: "Voice note ready  ·  " + (Calls.clock(bar.trimmedDurationMs) || "0:00")
                + (bar.draftSizeBytes > 0 && !bar.isTrimmed ? ("  ·  " + Model.sizeLabel(bar.draftSizeBytes)) : "")
          foreground: Commons.Color.accent
          strength: 0.95
          font.bold: true
        }

        HudLabel {
          Layout.fillWidth: true
          foreground: bar.fg
          strength: 0.62
          text: bar.previewPlaying || bar.previewPositionMs > 0
                ? ("at " + (Calls.clock(bar.previewPositionMs) || "0:00"))
                : ""
        }

        Button {
          bordered: true
          text: "Retake"
          enabled: !bar.busy
          tooltipText: bar.savedFileCount > 0 ? "Delete saved file(s) and record again" : "Discard this clip and record again"
          onClicked: bar.retakeDraft()
        }
        Button {
          bordered: true
          text: "Discard"
          selected: bar.confirmDiscardOpen
          enabled: !bar.busy
          tooltipText: bar.savedFileCount > 0 ? "Discard from chat or also delete saved file(s)" : "Cancel and delete this recording"
          onClicked: {
            if (bar.savedFileCount > 0) bar.confirmDiscardOpen = !bar.confirmDiscardOpen
            else bar.discardDraft(false)
          }
        }
        Button {
          bordered: true
          iconText: "󰒊"
          text: bar.busy ? "Sending…" : "Send voice"
          foreground: Commons.Color.accent
          enabled: !bar.busy
          onClicked: bar.sendDraft(bar.trimStartMs, bar.effectiveTrimEndMs, bar.isTrimmed)
        }
      }

      // ---- Inline discard choice when file(s) were saved to the folder
      Rectangle {
        visible: bar.confirmDiscardOpen && bar.savedFileCount > 0
        Layout.fillWidth: true
        implicitHeight: voiceDiscardRow.implicitHeight + Style.space(12)
        radius: Math.min(Style.cornerRadius, Style.space(4))
        color: Util.alpha(bar.recRed, 0.08)
        border.width: 1
        border.color: Util.alpha(bar.recRed, 0.45)

        RowLayout {
          id: voiceDiscardRow
          anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
          anchors.margins: Style.space(6)
          spacing: Style.space(6)

          HudLabel {
            Layout.fillWidth: true
            elide: Text.ElideMiddle
            foreground: bar.fg
            strength: 0.9
            text: (bar.savedFileCount === 1 ? "Saved clip in " : (bar.savedFileCount + " saved clips in "))
                  + (bar.savedDir || bar.saveFolder)
          }
          Button {
            bordered: true
            text: "Keep file & discard"
            enabled: !bar.busy
            tooltipText: "Discard from this chat but keep the saved file in your folder"
            onClicked: { bar.confirmDiscardOpen = false; bar.discardDraft(false) }
          }
          Button {
            bordered: true
            text: bar.savedFileCount > 1 ? "Delete files & discard" : "Delete file & discard"
            foreground: bar.recRed
            enabled: !bar.busy
            tooltipText: "Discard from this chat AND permanently delete the saved file(s) from your folder"
            onClicked: { bar.confirmDiscardOpen = false; bar.discardDraft(true) }
          }
          Button {
            bordered: true
            text: "Cancel"
            onClicked: bar.confirmDiscardOpen = false
          }
        }
      }

      // ---- Audio trim header & draggable timeline
      RowLayout {
        visible: bar.draftDurationMs > 500
        Layout.fillWidth: true
        spacing: Style.space(6)

        HudLabel {
          text: "Trim  " + (Calls.clock(bar.trimStartMs) || "0:00") + " → " + (Calls.clock(bar.effectiveTrimEndMs) || "0:00")
          foreground: bar.fg
          strength: 0.82
          font.bold: true
        }

        Item { Layout.fillWidth: true }

        Button {
          bordered: true
          selected: bar.muteScrubAudio
          iconText: bar.muteScrubAudio ? "󰖁" : "󰕾"
          text: "Mute scrub"
          foreground: bar.muteScrubAudio ? Commons.Color.accent : bar.fg
          tooltipText: bar.muteScrubAudio ? "Scrub audio is muted — click to hear audio while scrubbing" : "Mute audio while scrubbing"
          onClicked: bar.toggleMuteScrub(!bar.muteScrubAudio)
        }
        Button {
          bordered: true
          text: "In"
          enabled: !bar.busy
          tooltipText: "Set trim start to current position"
          onClicked: bar.setTrimStart(bar.previewPositionMs)
        }
        Button {
          bordered: true
          text: "Out"
          enabled: !bar.busy
          tooltipText: "Set trim end to current position"
          onClicked: bar.setTrimEnd(bar.previewPositionMs)
        }
        Button {
          bordered: true
          text: "Reset"
          visible: bar.isTrimmed
          enabled: !bar.busy
          tooltipText: "Reset trim back to full voice note"
          onClicked: {
            bar.trimStartMs = 0
            bar.trimEndMs = bar.draftDurationMs
            bar.trimRangeChanged(0, bar.draftDurationMs, false)
            bar.seekPreview(0)
          }
        }
      }

      Item {
        id: previewTrack
        Layout.fillWidth: true
        implicitHeight: Style.space(18)
        readonly property real dur: Math.max(1, bar.draftDurationMs)
        readonly property real startFrac: Math.max(0, Math.min(1, bar.trimStartMs / dur))
        readonly property real endFrac: Math.max(startFrac, Math.min(1, bar.effectiveTrimEndMs / dur))
        readonly property real playFrac: Math.max(0, Math.min(1, bar.previewPositionMs / dur))

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onPressed: function(mouse) { if (previewTrack.width > 0) bar.scrubPreview(Math.max(0, Math.min(1, mouse.x / previewTrack.width)), true) }
          onPositionChanged: function(mouse) { if (pressed && previewTrack.width > 0) bar.scrubPreview(Math.max(0, Math.min(1, mouse.x / previewTrack.width)), true) }
          onReleased: function(mouse) { if (previewTrack.width > 0) bar.scrubPreview(Math.max(0, Math.min(1, mouse.x / previewTrack.width)), false) }
          onCanceled: bar.scrubPreview(previewTrack.playFrac, false)
        }
        Rectangle {
          anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
          height: Math.max(4, Style.space(6)); radius: height / 2
          color: Util.alpha(bar.fg, 0.14)
        }
        Rectangle {
          x: previewTrack.width * previewTrack.startFrac
          width: Math.max(4, previewTrack.width * (previewTrack.endFrac - previewTrack.startFrac))
          anchors.verticalCenter: parent.verticalCenter
          height: Math.max(4, Style.space(6)); radius: height / 2
          color: Util.alpha(Commons.Color.accent, 0.65)
        }
        // Subtle playback position line shown while listening
        Rectangle {
          visible: bar.previewPlaying
          x: Math.max(0, Math.min(previewTrack.width - width, previewTrack.width * previewTrack.playFrac - width / 2))
          anchors.top: parent.top; anchors.bottom: parent.bottom
          width: Math.max(2, Style.space(2))
          color: bar.fg
        }
        Rectangle {
          visible: bar.draftDurationMs > 500
          x: Math.max(0, Math.min(previewTrack.width - width, previewTrack.width * previewTrack.startFrac - width / 2))
          anchors.verticalCenter: parent.verticalCenter
          width: Style.space(10); height: Style.space(16); radius: Style.space(3)
          color: Commons.Color.accent
          MouseArea {
            anchors.fill: parent; anchors.margins: -Style.space(4)
            cursorShape: Qt.SizeHorCursor
            onPressed: bar.scrubPreview(bar.trimStartMs / previewTrack.dur, true)
            onPositionChanged: function(mouse) {
              if (!pressed || previewTrack.width <= 0) return
              var pt = mapToItem(previewTrack, mouse.x, 0)
              bar.setTrimStart((pt.x / previewTrack.width) * previewTrack.dur)
              bar.scrubPreview(bar.trimStartMs / previewTrack.dur, true)
            }
            onReleased: bar.scrubPreview(bar.trimStartMs / previewTrack.dur, false)
            onCanceled: bar.scrubPreview(bar.trimStartMs / previewTrack.dur, false)
          }
        }
        Rectangle {
          visible: bar.draftDurationMs > 500
          x: Math.max(0, Math.min(previewTrack.width - width, previewTrack.width * previewTrack.endFrac - width / 2))
          anchors.verticalCenter: parent.verticalCenter
          width: Style.space(10); height: Style.space(16); radius: Style.space(3)
          color: Commons.Color.accent
          MouseArea {
            anchors.fill: parent; anchors.margins: -Style.space(4)
            cursorShape: Qt.SizeHorCursor
            onPressed: bar.scrubPreview(Math.max(bar.trimStartMs, bar.effectiveTrimEndMs - 150) / previewTrack.dur, true)
            onPositionChanged: function(mouse) {
              if (!pressed || previewTrack.width <= 0) return
              var pt = mapToItem(previewTrack, mouse.x, 0)
              bar.setTrimEnd((pt.x / previewTrack.width) * previewTrack.dur)
              bar.scrubPreview(Math.max(bar.trimStartMs, bar.effectiveTrimEndMs - 150) / previewTrack.dur, true)
            }
            onReleased: bar.scrubPreview(Math.max(bar.trimStartMs, bar.effectiveTrimEndMs - 150) / previewTrack.dur, false)
            onCanceled: bar.scrubPreview(Math.max(bar.trimStartMs, bar.effectiveTrimEndMs - 150) / previewTrack.dur, false)
          }
        }
      }

      // Always keep the preview waveform container visible at a fixed height so
      // scrubbing audio grains never shifts the trim handles up and down.
      Item {
        Layout.fillWidth: true
        implicitHeight: Style.space(44)
        HudWaveform {
          anchors.fill: parent
          anchors.margins: Style.space(4)
          levels: bar.previewLevels
          foreground: bar.fg
          bar: Commons.Color.accent
          live: bar.previewPlaying
        }
        HudFrame {
          anchors.fill: parent
          arm: Style.space(7)
          weight: 1
          color: Util.alpha(bar.fg, 0.4)
        }
      }

      // ---- Save voice clip bar (radio toggle, rename, folder picker, save trimmed as new file)
      RecordingSaveBar {
        Layout.fillWidth: true
        kind: "audio"
        saveEnabled: bar.saveEnabled
        perContactFolder: bar.perContactFolder
        contactName: bar.contactName
        defaultFolder: bar.defaultSaveFolder
        folder: bar.saveFolder
        fileName: bar.saveFileName
        extension: bar.draftPath.endsWith(".wav") ? ".wav" : ".m4a"
        isTrimmed: bar.isTrimmed
        busy: bar.busy
        saving: bar.savingClip
        savedFilename: bar.savedFilename
        savedDir: bar.savedDir
        saveError: bar.saveError
        dirty: bar.saveDirty
        trimmedSaved: bar.trimmedSaved
        cliPath: bar.cliPath
        fg: bar.fg
        onToggleSaveEnabled: function(on) { bar.toggleSaveEnabled(on) }
        onTogglePerContactFolder: function(on) { bar.togglePerContactFolder(on) }
        onFileNameEdited: function(name) { bar.saveFileNameEdited(name) }
        onFolderChosen: function(dir, setDefault) { bar.saveFolderChosen(dir, setDefault) }
        onRequestSave: function(dir, name, setDefault) {
          bar.requestSaveClip(bar.draftPath, bar.trimStartMs, bar.effectiveTrimEndMs, bar.isTrimmed, dir, name, setDefault)
        }
      }
    }
  }
}
