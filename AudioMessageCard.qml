// SPDX-License-Identifier: GPL-3.0-or-later
// Author: Tito Valentin
// Name of Program: omarchy-signal audio message card
// Date Created: 2026-12-06
// Description: Inline audio message player with a play button and live voice-chat-style waveform during playback.
import QtQuick
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Calls.js" as Calls
import "Model.js" as Model

// Drawn inside a message row for voice notes and audio attachments. At rest it
// shows a play button, the title/size, a progress bar and duration; while it is
// playing, it opens the same HudWaveform burst used during voice calls so the
// audio swells and shrinks in place with the speaker.
Item {
  id: card

  required property string mediaKey
  required property string filePath
  property string title: "Voice message"
  property bool voiceNote: false
  property real sizeBytes: 0
  property bool outgoing: false
  property color fg: Commons.Color.popups.text
  property bool isCurrent: false
  property bool isPlaying: false
  property real positionMs: 0
  property real durationMs: 0
  property var liveLevels: []
  property real currentLevel: 0
  property real peakLevel: 0
  property bool loadingLevels: false
  property real animMs: 160

  signal togglePlay()
  signal seekRatio(real ratio)
  signal openExternal()

  readonly property color tone: card.outgoing ? Commons.Color.accent : card.fg
  readonly property real progress: card.isCurrent && card.durationMs > 0
                                   ? Math.max(0, Math.min(1, card.positionMs / card.durationMs)) : 0
  readonly property string clockText: {
    var dur = card.durationMs > 0 ? Calls.clock(card.durationMs) : ""
    if (card.isCurrent && (card.isPlaying || card.positionMs > 0)) {
      var pos = Calls.clock(card.positionMs) || "0:00"
      return dur ? (pos + " / " + dur) : pos
    }
    return dur || Model.sizeLabel(card.sizeBytes)
  }

  implicitHeight: body.implicitHeight + Style.space(16)

  Rectangle {
    anchors.fill: parent
    radius: Math.min(Style.cornerRadius, Style.space(4))
    color: card.isPlaying ? Util.alpha(Commons.Color.accent, 0.08) : Util.alpha(card.fg, 0.04)
    border.width: 1
    border.color: card.isPlaying ? Util.alpha(Commons.Color.accent, 0.55) : Util.alpha(card.fg, 0.14)
    Behavior on border.color { ColorAnimation { duration: card.animMs } }
  }

  HudFrame {
    anchors.fill: parent
    arm: Style.space(8)
    weight: 1
    color: card.isPlaying ? Commons.Color.accent : Util.alpha(card.fg, 0.3)
  }

  ColumnLayout {
    id: body
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.margins: Style.space(8)
    spacing: Style.space(6)

    // Controls row: play/pause button right next to the audio info and scrub bar.
    RowLayout {
      Layout.fillWidth: true
      spacing: Style.space(8)

      Button {
        objectName: "audioPlayButton"
        bordered: true
        selected: card.isPlaying
        iconText: card.isPlaying ? "\u{F03E4}" : "\u{F040A}"
        tooltipText: card.isPlaying ? "Pause audio" : "Play audio"
        foreground: card.isPlaying ? Commons.Color.accent : card.fg
        onClicked: card.togglePlay()
      }

      ColumnLayout {
        Layout.fillWidth: true
        spacing: Style.space(4)

        RowLayout {
          Layout.fillWidth: true
          spacing: Style.space(6)
          HudLabel {
            text: card.voiceNote ? "Voice note" : "Audio"
            foreground: card.isPlaying ? Commons.Color.accent : card.fg
            strength: card.isPlaying ? 1 : 0.7
            font.bold: true
          }
          Text {
            visible: !card.voiceNote && card.title.length > 0
            Layout.fillWidth: true
            text: card.title
            textFormat: Text.PlainText
            elide: Text.ElideMiddle
            color: Util.alpha(card.fg, 0.72)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
          Item {
            visible: card.voiceNote || card.title.length === 0
            Layout.fillWidth: true
          }
          HudLabel {
            visible: card.clockText.length > 0
            text: card.clockText
            foreground: card.isPlaying ? Commons.Color.accent : card.fg
            strength: card.isPlaying ? 0.95 : 0.6
          }
        }

        // Scrubbable progress bar.
        Item {
          id: track
          Layout.fillWidth: true
          implicitHeight: Style.space(12)

          Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            height: Math.max(3, Style.space(4))
            radius: height / 2
            color: Util.alpha(card.fg, 0.14)
            Rectangle {
              width: parent.width * card.progress
              height: parent.height
              radius: parent.radius
              color: card.outgoing || card.isPlaying ? Commons.Color.accent : Util.alpha(card.fg, 0.7)
            }
          }

          Rectangle {
            visible: card.isCurrent && card.durationMs > 0
            x: Math.max(0, Math.min(parent.width - width, parent.width * card.progress - width / 2))
            anchors.verticalCenter: parent.verticalCenter
            width: Math.max(7, Style.space(9))
            height: width
            radius: width / 2
            color: Commons.Color.accent
          }

          MouseArea {
            anchors.fill: parent
            cursorShape: card.isCurrent && card.durationMs > 0 ? Qt.PointingHandCursor : Qt.ArrowCursor
            onClicked: function(mouse) {
              if (!card.isCurrent) {
                card.togglePlay()
                return
              }
              if (track.width > 0 && card.durationMs > 0)
                card.seekRatio(Math.max(0, Math.min(1, mouse.x / track.width)))
            }
          }
        }
      }

      Button {
        iconText: "\u{F03CC}"
        tooltipText: "Open audio file"
        onClicked: card.openExternal()
      }
    }

    // Live playback waveform: identical HudWaveform style to voice calls,
    // shown while this audio message is playing back.
    Item {
      id: waveDrawer
      property real reveal: card.isPlaying ? 1 : 0
      Behavior on reveal { NumberAnimation { duration: card.animMs; easing.type: Easing.OutCubic } }
      Layout.fillWidth: true
      Layout.preferredHeight: waveContent.implicitHeight * reveal
      visible: reveal > 0.01
      opacity: reveal
      clip: true

      ColumnLayout {
        id: waveContent
        anchors.left: parent.left
        anchors.right: parent.right
        spacing: Style.space(4)

        RowLayout {
          Layout.fillWidth: true
          HudLabel {
            text: card.outgoing ? "YOU · TX" : "THEM · RX"
            foreground: card.tone
            strength: 0.9
            font.bold: true
          }
          Item { Layout.fillWidth: true }
          HudLabel {
            foreground: card.fg
            strength: 0.6
            text: card.loadingLevels ? "ANALYSING…" : ("LVL " + Math.round(card.currentLevel * 100) + "  PK " + Math.round(card.peakLevel * 100))
          }
        }

        Item {
          Layout.fillWidth: true
          implicitHeight: Style.space(50)
          HudWaveform {
            objectName: "audioMessageWave"
            anchors.fill: parent
            anchors.margins: Style.space(4)
            levels: card.isPlaying ? card.liveLevels : []
            foreground: card.fg
            bar: card.outgoing ? Commons.Color.accent : Commons.Color.popups.text
            live: card.isPlaying
          }
          HudFrame {
            anchors.fill: parent
            arm: Style.space(7)
            weight: 1
            color: Util.alpha(card.fg, 0.4)
          }
        }
      }
    }
  }
}
