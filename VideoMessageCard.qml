// SPDX-License-Identifier: GPL-3.0-or-later
// Author: Tito Valentin
// Name of Program: omarchy-signal video message card
// Date Created: 2026-12-06
// Description: Inline video attachment player matching Signal Desktop: unobstructed poster/video above, filename and controls cleanly below.
import QtQuick
import QtQuick.Layouts
import QtMultimedia
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Calls.js" as Calls
import "Model.js" as Model

// Drawn inside a message row for video/* attachments. The thumbnail / video
// frame sits cleanly in the upper stage with nothing overlapping its bottom
// edge; the filename, duration, external-open button, and active playback
// controls sit in a dedicated bar directly below the frame.
Item {
  id: card

  required property string mediaKey
  required property string filePath
  property string title: "Video"
  property real videoW: 0
  property real videoH: 0
  property real sizeBytes: 0
  property string posterPath: ""
  property real posterDurationMs: 0
  property bool active: false
  property bool outgoing: false
  property var audioLevels: []             // 50 ms levels from bridge audioLevels
  property real audioFrameMs: 50
  property color fg: Commons.Color.popups.text
  property real animMs: 160

  signal activate()
  signal deactivate()
  signal openExternal()

  readonly property bool hasAudioTrack: Array.isArray(card.audioLevels) && card.audioLevels.length > 0

  readonly property real aspect: (card.videoW > 0 && card.videoH > 0)
                                 ? Math.max(0.45, Math.min(1.6, card.videoH / card.videoW))
                                 : (9.0 / 16.0)
  readonly property real stageHeight: Math.min(Style.space(260), Math.max(Style.space(140), Math.round(card.width * card.aspect)))

  implicitHeight: frameCol.implicitHeight

  Rectangle {
    anchors.fill: parent
    radius: Math.min(Style.cornerRadius, Style.space(4))
    color: Util.alpha(Commons.Color.background, 0.92)
    border.width: 1
    border.color: card.active ? Util.alpha(Commons.Color.accent, 0.6) : Util.alpha(card.fg, 0.16)
    clip: true

    ColumnLayout {
      id: frameCol
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      spacing: 0

      // ---- Unobstructed poster / video viewport
      Item {
        id: stageBox
        Layout.fillWidth: true
        Layout.preferredHeight: card.stageHeight
        clip: true

        // Poster frame while inactive.
        Image {
          anchors.fill: parent
          visible: card.posterPath.length > 0 && !card.active
          source: card.posterPath.length > 0 ? ("file://" + card.posterPath) : ""
          asynchronous: true
          cache: true
          smooth: true
          fillMode: Image.PreserveAspectFit
        }

        // Placeholder emblem when no poster frame could be extracted.
        Column {
          anchors.centerIn: parent
          visible: card.posterPath.length === 0 && !card.active
          spacing: Style.space(4)
          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: "󰕧"
            textFormat: Text.PlainText
            color: Util.alpha(card.fg, 0.35)
            font.family: Style.font.family
            font.pixelSize: Style.font.displayLarge
          }
          HudLabel {
            anchors.horizontalCenter: parent.horizontalCenter
            text: "Video"
            foreground: card.fg
            strength: 0.5
          }
        }

        // Active inline video surface (only instantiated for the one active video).
        Loader {
          id: playerLoader
          anchors.fill: parent
          active: card.active && card.filePath.length > 0
          sourceComponent: Item {
            id: stage
            anchors.fill: parent
            property bool muted: false
            property string playError: ""
            property var liveLevels: []
            property real currentLevel: 0
            property real peakLevel: 0
            readonly property bool playing: player.playbackState === MediaPlayer.PlayingState
            readonly property real posMs: Number(player.position) || 0
            readonly property real durMs: player.duration > 0 ? player.duration : card.posterDurationMs
            readonly property real frac: durMs > 0 ? Math.max(0, Math.min(1, posMs / durMs)) : 0

            function updateWave() {
              if (!playing || muted || !card.hasAudioTrack) { liveLevels = []; currentLevel = 0; return }
              var win = Calls.levelsAt(card.audioLevels, card.audioFrameMs || 50, Number(player.position) || 0)
              liveLevels = win
              var cur = win.length > 0 ? (Number(win[win.length - 1]) || 0) : 0
              currentLevel = cur
              if (cur > peakLevel) peakLevel = cur
            }

            Timer {
              interval: 50
              repeat: true
              running: stage.playing && !stage.muted && card.hasAudioTrack
              onTriggered: stage.updateWave()
            }

            function togglePlay() {
              if (playing) {
                player.pause()
              } else {
                if (player.playbackState === MediaPlayer.StoppedState) player.position = 0
                player.play()
              }
            }
            function seekRatio(r) {
              if (durMs > 0) player.position = Math.round(Math.max(0, Math.min(1, r)) * durMs)
            }
            function toggleMute() { stage.muted = !stage.muted }

            MediaPlayer {
              id: player
              property bool hasPlayed: false
              source: "file://" + card.filePath
              audioOutput: AudioOutput { muted: stage.muted }
              videoOutput: videoSurface
              Component.onCompleted: play()
              onPlaybackStateChanged: {
                if (playbackState === MediaPlayer.PlayingState) {
                  hasPlayed = true
                  stage.updateWave()
                } else if (playbackState === MediaPlayer.StoppedState && hasPlayed && stage.playError.length === 0) {
                  stage.liveLevels = []
                  card.deactivate()
                } else {
                  stage.liveLevels = []
                }
              }
              onMediaStatusChanged: {
                if (mediaStatus === MediaPlayer.EndOfMedia) card.deactivate()
              }
              onErrorOccurred: function(err, errStr) { stage.playError = Model.singleLine(errStr || "cannot play video", 120) }
            }

            VideoOutput {
              id: videoSurface
              anchors.fill: parent
              fillMode: VideoOutput.PreserveAspectFit
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: stage.togglePlay()
            }

            // Error fallback notice if codec is unsupported.
            Rectangle {
              visible: stage.playError.length > 0
              anchors.centerIn: parent
              width: Math.min(parent.width - Style.space(24), errCol.implicitWidth + Style.space(24))
              height: errCol.implicitHeight + Style.space(16)
              radius: Style.cornerRadius
              color: Util.alpha(Commons.Color.popups.background, 0.92)
              border.width: 1
              border.color: Commons.Color.urgent
              ColumnLayout {
                id: errCol
                anchors.centerIn: parent
                spacing: Style.space(6)
                Text {
                  text: stage.playError
                  textFormat: Text.PlainText
                  color: Commons.Color.urgent
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
                Button {
                  Layout.alignment: Qt.AlignHCenter
                  bordered: true
                  text: "Open in external player"
                  onClicked: card.openExternal()
                }
              }
            }
          }
        }

        // Click anywhere on poster to start inline playback.
        MouseArea {
          anchors.fill: parent
          visible: !card.active
          cursorShape: Qt.PointingHandCursor
          onClicked: card.activate()
        }

        // Centered play button over the poster while inactive.
        Rectangle {
          visible: !card.active
          anchors.centerIn: parent
          width: Style.space(46)
          height: width
          radius: width / 2
          color: Util.alpha(Commons.Color.background, 0.78)
          border.width: 2
          border.color: Commons.Color.accent
          Text {
            anchors.centerIn: parent
            text: "\u{F040A}"
            textFormat: Text.PlainText
            color: Commons.Color.accent
            font.family: Style.font.family
            font.pixelSize: Style.font.iconLarge
          }
        }
      }

      // Hairline separating the media stage from the footer bar below it.
      Rectangle {
        Layout.fillWidth: true
        implicitHeight: 1
        color: Util.alpha(card.fg, 0.12)
      }

      // ---- Dedicated footer bar BELOW the video/thumbnail (never encroaching on it)
      Rectangle {
        Layout.fillWidth: true
        implicitHeight: footerCol.implicitHeight + Style.space(10)
        color: Util.alpha(card.fg, 0.04)

        ColumnLayout {
          id: footerCol
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          anchors.leftMargin: Style.space(8)
          anchors.rightMargin: Style.space(6)
          spacing: Style.space(4)

          // Active playback controls row (when playing)
          RowLayout {
            visible: card.active && playerLoader.item !== null
            Layout.fillWidth: true
            spacing: Style.space(6)

            Button {
              iconText: playerLoader.item && playerLoader.item.playing ? "\u{F03E4}" : "\u{F040A}"
              tooltipText: playerLoader.item && playerLoader.item.playing ? "Pause" : "Play"
              foreground: Commons.Color.accent
              onClicked: if (playerLoader.item) playerLoader.item.togglePlay()
            }

            Item {
              id: vTrack
              Layout.fillWidth: true
              implicitHeight: Style.space(12)
              readonly property real frac: playerLoader.item ? playerLoader.item.frac : 0
              Rectangle {
                anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                height: Math.max(3, Style.space(4)); radius: height / 2
                color: Util.alpha(card.fg, 0.25)
                Rectangle { width: parent.width * vTrack.frac; height: parent.height; radius: parent.radius; color: Commons.Color.accent }
              }
              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: function(mouse) {
                  if (vTrack.width > 0 && playerLoader.item)
                    playerLoader.item.seekRatio(mouse.x / vTrack.width)
                }
              }
            }

            HudLabel {
              text: playerLoader.item
                    ? ((Calls.clock(playerLoader.item.posMs) || "0:00") + (playerLoader.item.durMs > 0 ? (" / " + Calls.clock(playerLoader.item.durMs)) : ""))
                    : ""
              foreground: card.fg
              strength: 0.9
            }

            Button {
              iconText: playerLoader.item && playerLoader.item.muted ? "\u{F0581}" : "\u{F057E}"
              tooltipText: playerLoader.item && playerLoader.item.muted ? "Unmute" : "Mute"
              onClicked: if (playerLoader.item) playerLoader.item.toggleMute()
            }

            Button {
              iconText: "\u{F03CC}"
              tooltipText: "Open in external player"
              onClicked: card.openExternal()
            }

            Button {
              iconText: "󰅖"
              tooltipText: "Stop video"
              onClicked: card.deactivate()
            }
          }

          // Live audio waveform during video playback (cleanly inside the footer below the video).
          Item {
            id: waveDrawer
            readonly property bool showWave: card.active && playerLoader.item !== null && playerLoader.item.playing && card.hasAudioTrack
            property real reveal: showWave ? 1 : 0
            Behavior on reveal { NumberAnimation { duration: card.animMs; easing.type: Easing.OutCubic } }
            Layout.fillWidth: true
            Layout.preferredHeight: waveCol.implicitHeight * reveal
            visible: reveal > 0.01
            opacity: reveal
            clip: true

            ColumnLayout {
              id: waveCol
              anchors.left: parent.left
              anchors.right: parent.right
              spacing: Style.space(3)
              RowLayout {
                Layout.fillWidth: true
                HudLabel {
                  text: (card.outgoing ? "YOU · TX" : "THEM · RX") + (playerLoader.item && playerLoader.item.muted ? "  ·  MUTED" : "")
                  foreground: card.outgoing ? Commons.Color.accent : card.fg
                  strength: 0.85
                  font.bold: true
                }
                Item { Layout.fillWidth: true }
                HudLabel {
                  visible: playerLoader.item !== null && !playerLoader.item.muted
                  foreground: card.fg
                  strength: 0.55
                  text: playerLoader.item ? ("LVL " + Math.round(playerLoader.item.currentLevel * 100) + "  PK " + Math.round(playerLoader.item.peakLevel * 100)) : ""
                }
              }
              Item {
                Layout.fillWidth: true
                implicitHeight: Style.space(40)
                HudWaveform {
                  anchors.fill: parent
                  anchors.margins: Style.space(3)
                  levels: playerLoader.item ? playerLoader.item.liveLevels : []
                  foreground: card.fg
                  bar: card.outgoing ? Commons.Color.accent : Commons.Color.popups.text
                  live: playerLoader.item !== null && playerLoader.item.playing && !playerLoader.item.muted
                }
                HudFrame {
                  anchors.fill: parent
                  arm: Style.space(6)
                  weight: 1
                  color: Util.alpha(card.fg, 0.35)
                }
              }
            }
          }

          // Filename & duration row (always cleanly below the thumbnail)
          RowLayout {
            visible: !card.active
            Layout.fillWidth: true
            spacing: Style.space(6)
            HudLabel {
              text: "Video"
              foreground: Commons.Color.accent
              strength: 0.95
              font.bold: true
            }
            Text {
              Layout.fillWidth: true
              text: card.title
              textFormat: Text.PlainText
              elide: Text.ElideMiddle
              color: card.fg
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }
            HudLabel {
              visible: card.posterDurationMs > 0 || card.sizeBytes > 0
              text: card.posterDurationMs > 0 ? Calls.clock(card.posterDurationMs) : Model.sizeLabel(card.sizeBytes)
              foreground: card.fg
              strength: 0.75
            }
            Button {
              iconText: "\u{F03CC}"
              tooltipText: "Open in external player"
              onClicked: card.openExternal()
            }
          }
        }
      }
    }
  }

  HudFrame {
    anchors.fill: parent
    anchors.margins: -Style.space(2)
    arm: Style.space(10)
    weight: 1
    color: card.active ? Commons.Color.accent : Util.alpha(card.fg, 0.4)
  }
}
