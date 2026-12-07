// SPDX-License-Identifier: GPL-3.0-or-later
// Author: Tito Valentin
// Name of Program: omarchy-signal video recorder bar
// Date Created: 2026-12-06
// Description: Record video messages from the default camera with quality presets, 10s flashing countdown, live & preview audio waveforms, compression fit guidance, thumbnail preview, and trimming.
import QtQuick
import QtQuick.Layouts
import QtMultimedia
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Calls.js" as Calls
import "Model.js" as Model

Item {
  id: bar

  property bool open: false
  property bool busy: false
  property bool telemetry: true
  property string statusMessage: ""
  property string capturePath: ""          // raw capture destination provided by the bridge
  property string previewPosterPath: ""    // frame extracted by the bridge once recording stops
  property string previewProxyPath: ""     // all-intra (-g 1) 420p proxy for instant real-time scrubbing
  property var previewAudioLevels: []      // extracted 50 ms levels of recordedPath for preview playback
  property real previewAudioFrameMs: 50
  property var micLevels: []               // live 50 ms mic levels from bridge while recording
  property real micCurrentLevel: 0
  property real micPeakLevel: 0
  property var presets: [
    { id: "best", label: "Best", width: 1920, height: 1080, videoBps: 8000000, audioBps: 128000, estBytesPerSec: 1020000, maxDurationMs: 97661, maxBytes: 99614720, summary: "1080p · Best" },
    { id: "high", label: "High", width: 1920, height: 1080, videoBps: 4500000, audioBps: 128000, estBytesPerSec: 585000, maxDurationMs: 170281, maxBytes: 99614720, summary: "1080p · High" },
    { id: "balanced", label: "Balanced", width: 1280, height: 720, videoBps: 2800000, audioBps: 96000, estBytesPerSec: 368000, maxDurationMs: 270692, maxBytes: 99614720, summary: "720p · Balanced" },
    { id: "compact", label: "Compact", width: 1280, height: 720, videoBps: 1800000, audioBps: 96000, estBytesPerSec: 242000, maxDurationMs: 411631, maxBytes: 99614720, summary: "720p · Compact" }
  ]
  property string quality: "best"          // always defaults to best quality
  property string capturedQuality: "best"  // preset used when recording; preview only allows equal or smaller
  property color fg: Commons.Color.popups.text
  property real animMs: 160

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

  // Internal state: "ready" | "recording" | "paused" | "preview"
  property string mode: "ready"
  property bool previewReady: false
  property string recordedPath: ""
  property real recordedDurationMs: 0
  property real trimStartMs: 0
  property real trimEndMs: 0
  property bool sendOnStop: false
  property bool limitReached: false
  property string localError: ""
  property bool useFallbackVideoCodec: false // switched on automatically if H264 (e.g. VA-API) fails to encode
  property real pendingFrameMs: -1

  signal requestClose()
  signal requestPrepare()
  signal requestDiscard(string path, bool deleteSavedFiles)
  signal requestPreviewAssets(string path)
  signal requestFrameAt(string path, real atMs)
  signal requestMicMeter(bool on)
  signal requestFinalizeAndSend(string path, string quality, real trimStartMs, real trimEndMs)
  signal toggleSaveEnabled(bool on)
  signal togglePerContactFolder(bool on)
  signal toggleMuteScrub(bool muted)
  signal saveFileNameEdited(string name)
  signal saveFolderChosen(string dir, bool setDefault)
  signal requestSaveClip(string path, string quality, real trimStartMs, real trimEndMs, bool isTrimmed, string dir, string name, bool setDefault)
  signal trimRangeChanged(real startMs, real endMs, bool trimmed)

  // Unmistakable recording red regardless of theme palette.
  readonly property color recRed: "#ef4444"

  function presetRank(id) {
    var list = Array.isArray(bar.presets) ? bar.presets : []
    for (var i = 0; i < list.length; i++) if (list[i] && list[i].id === id) return i
    return 0
  }

  function presetEstBytes(preset, durMs) {
    var bps = (preset && Number(preset.estBytesPerSec)) || 1020000
    return Math.round((Math.max(0, Number(durMs) || 0) / 1000.0) * bps)
  }

  function presetFits(preset, durMs) {
    var cap = (preset && Number(preset.maxBytes)) || bar.maxBytes
    return bar.presetEstBytes(preset, durMs) <= cap
  }

  readonly property var activePreset: {
    var list = Array.isArray(bar.presets) ? bar.presets : []
    for (var i = 0; i < list.length; i++) if (list[i] && list[i].id === bar.quality) return list[i]
    return list.length > 0 ? list[0] : ({ id: "best", label: "Best", width: 1920, height: 1080, videoBps: 8000000, audioBps: 128000, estBytesPerSec: 1020000, maxDurationMs: 97000, maxBytes: 99614720, summary: "1080p · Best" })
  }
  // In preview mode, only offer presets at or below the recorded quality (no fake upscaling).
  readonly property var selectablePresets: {
    var list = Array.isArray(bar.presets) ? bar.presets : []
    if (bar.mode !== "preview") return list
    var minRank = bar.presetRank(bar.capturedQuality)
    return list.slice(minRank)
  }
  // Absolute capture ceiling: Compact's 95 MB budget (so recording at Best can
  // run over Best's limit and still be compressed down to High/Balanced/Compact
  // in preview without cutting off mid-sentence).
  readonly property real hardMaxDurationMs: {
    var list = Array.isArray(bar.presets) ? bar.presets : []
    var last = list.length > 0 ? list[list.length - 1] : null
    if (last && Number(last.estBytesPerSec) > 0)
      return Math.floor(((Number(last.maxBytes) || bar.maxBytes) / Number(last.estBytesPerSec)) * 1000)
    return 410000
  }
  readonly property bool hasCamera: devices.videoInputs.length > 0
  readonly property string cameraName: bar.hasCamera ? Model.singleLine(devices.defaultVideoInput.description || "Default camera", 40) : ""
  readonly property real liveDurationMs: captureLoader.item ? captureLoader.item.durationMs : 0
  readonly property real maxBytes: Number(bar.activePreset.maxBytes) || (95 * 1024 * 1024)
  readonly property real estBytesPerSec: Number(bar.activePreset.estBytesPerSec) || 1020000
  readonly property real maxDurationMs: Math.floor((bar.maxBytes / bar.estBytesPerSec) * 1000)
  readonly property real liveEstBytes: Math.round((bar.liveDurationMs / 1000.0) * bar.estBytesPerSec)
  readonly property real liveRemainingMs: Math.max(0, bar.maxDurationMs - bar.liveDurationMs)
  readonly property bool liveOverPreset: bar.mode === "recording" && bar.liveDurationMs > bar.maxDurationMs
  // Flash red during the last 10 seconds before hitting the selected preset's limit (or once over it).
  readonly property bool finalCountdown: bar.mode === "recording" && bar.maxDurationMs > 0 && (bar.liveRemainingMs <= 10000 || bar.liveOverPreset || bar.limitReached)

  readonly property real effectiveTrimEndMs: bar.trimEndMs > 0 ? bar.trimEndMs : bar.recordedDurationMs
  readonly property real trimmedDurationMs: Math.max(0, bar.effectiveTrimEndMs - bar.trimStartMs)
  readonly property real trimmedEstBytes: Math.round((bar.trimmedDurationMs / 1000.0) * bar.estBytesPerSec)
  readonly property bool trimmedOverLimit: bar.trimmedEstBytes > bar.maxBytes
  readonly property bool isTrimmed: bar.trimStartMs > 0 || (bar.recordedDurationMs > 0 && bar.effectiveTrimEndMs < bar.recordedDurationMs - 100)
  // Highest-quality selectable preset that fits the trimmed clip under 95 MB, or null if even Compact is over.
  readonly property var recommendedPreset: {
    var list = bar.selectablePresets
    for (var i = 0; i < list.length; i++) {
      if (bar.presetFits(list[i], bar.trimmedDurationMs)) return list[i]
    }
    return null
  }
  readonly property var liveFallbackPreset: {
    var list = Array.isArray(bar.presets) ? bar.presets.slice(bar.presetRank(bar.capturedQuality)) : []
    for (var i = 0; i < list.length; i++) {
      if (bar.presetFits(list[i], bar.liveDurationMs)) return list[i]
    }
    return null
  }
  readonly property bool hasPreviewAudio: Array.isArray(bar.previewAudioLevels) && bar.previewAudioLevels.length > 0
  readonly property color frameTone: bar.mode === "recording" ? bar.recRed : Commons.Color.accent

  visible: bar.open
  implicitHeight: bar.open ? (content.implicitHeight + Style.space(20)) : 0

  MediaDevices { id: devices }

  // Small settle delay after MediaRecorder enters StoppedState so the MP4 moov
  // atom is guaranteed flushed to disk before MediaPlayer/ffmpeg read the file.
  Timer {
    id: previewAssetDelay
    interval: 180
    repeat: false
    onTriggered: {
      if (bar.mode === "preview" && bar.recordedPath.length > 0) {
        bar.previewReady = true
        bar.requestPreviewAssets(bar.recordedPath)
      }
    }
  }

  // Throttle frame extraction while dragging trim handles so preview updates smoothly without flooding ffmpeg.
  Timer {
    id: scrubFrameTimer
    interval: 110
    repeat: false
    onTriggered: {
      if (bar.mode === "preview" && bar.recordedPath.length > 0 && bar.pendingFrameMs >= 0) {
        var target = bar.pendingFrameMs
        bar.pendingFrameMs = -1
        bar.requestFrameAt(bar.recordedPath, target)
      }
    }
  }

  function scheduleFrameAt(ms, immediate) {
    if (bar.mode !== "preview" || bar.recordedPath.length === 0) return
    var cap = Math.max(0, bar.recordedDurationMs > 80 ? (bar.recordedDurationMs - 60) : 0)
    var clamped = Math.max(0, Math.min(cap, Math.round(Number(ms) || 0)))
    bar.pendingFrameMs = clamped
    if (immediate) {
      scrubFrameTimer.stop()
      bar.pendingFrameMs = -1
      bar.requestFrameAt(bar.recordedPath, clamped)
    } else if (!scrubFrameTimer.running) {
      scrubFrameTimer.start()
    }
  }

  function resetToReady() {
    previewAssetDelay.stop()
    scrubFrameTimer.stop()
    bar.pendingFrameMs = -1
    bar.confirmDiscardOpen = false
    bar.previewReady = false
    bar.requestMicMeter(false)
    bar.mode = "ready"
    bar.quality = "best"
    bar.capturedQuality = "best"
    bar.recordedPath = ""
    bar.recordedDurationMs = 0
    bar.trimStartMs = 0
    bar.trimEndMs = 0
    bar.sendOnStop = false
    bar.limitReached = false
    bar.localError = ""
  }

  function startCapture() {
    if (!bar.hasCamera || !bar.capturePath || bar.busy || !captureLoader.item) return
    bar.localError = ""
    bar.limitReached = false
    bar.sendOnStop = false
    bar.capturedQuality = bar.quality
    captureLoader.item.startRecording(bar.capturePath, bar.activePreset)
  }

  function pauseCapture() {
    if (captureLoader.item && bar.mode === "recording") {
      bar.requestMicMeter(false)
      captureLoader.item.pauseRecording()
    }
  }

  function resumeCapture() {
    if (captureLoader.item && bar.mode === "paused" && !bar.limitReached) captureLoader.item.resumeRecording()
  }

  function stopCapture(sendNow) {
    if (!captureLoader.item || (bar.mode !== "recording" && bar.mode !== "paused")) return
    bar.requestMicMeter(false)
    bar.sendOnStop = sendNow === true
    captureLoader.item.stopRecording()
  }

  function cancelAll(deleteSavedFiles) {
    previewAssetDelay.stop()
    bar.confirmDiscardOpen = false
    bar.requestMicMeter(false)
    if (captureLoader.item && (bar.mode === "recording" || bar.mode === "paused")) {
      bar.sendOnStop = false
      captureLoader.item.abortRecording()
    }
    if (bar.recordedPath.length > 0) bar.requestDiscard(bar.recordedPath, deleteSavedFiles === true)
    else if (bar.capturePath.length > 0) bar.requestDiscard(bar.capturePath, false)
    bar.resetToReady()
    bar.requestClose()
  }

  function retake() {
    previewAssetDelay.stop()
    scrubFrameTimer.stop()
    bar.pendingFrameMs = -1
    bar.confirmDiscardOpen = false
    bar.previewReady = false
    bar.requestMicMeter(false)
    if (bar.recordedPath.length > 0) bar.requestDiscard(bar.recordedPath, true)
    bar.recordedPath = ""
    bar.recordedDurationMs = 0
    bar.trimStartMs = 0
    bar.trimEndMs = 0
    bar.limitReached = false
    bar.localError = ""
    bar.quality = "best"
    bar.capturedQuality = "best"
    bar.mode = "ready"
    bar.requestPrepare()
  }

  function setTrimStart(ms) {
    var end = bar.effectiveTrimEndMs
    var next = Math.max(0, Math.min(Math.max(0, end - 500), Math.round(ms)))
    if (next !== bar.trimStartMs) {
      bar.trimStartMs = next
      bar.trimRangeChanged(bar.trimStartMs, bar.effectiveTrimEndMs, bar.isTrimmed)
    }
  }

  function setTrimEnd(ms) {
    var dur = bar.recordedDurationMs
    var next = Math.max(bar.trimStartMs + 500, Math.min(dur, Math.round(ms)))
    if (next !== bar.trimEndMs) {
      bar.trimEndMs = next
      bar.trimRangeChanged(bar.trimStartMs, bar.effectiveTrimEndMs, bar.isTrimmed)
    }
  }

  onOpenChanged: {
    if (bar.open) {
      bar.resetToReady()
    } else {
      if (captureLoader.item && (bar.mode === "recording" || bar.mode === "paused")) captureLoader.item.abortRecording()
      bar.resetToReady()
    }
  }

  Rectangle {
    anchors.fill: parent
    radius: Math.min(Style.cornerRadius, Style.space(4))
    color: Util.alpha(bar.frameTone, 0.06)
    border.width: 1
    border.color: Util.alpha(bar.frameTone, 0.5)
  }

  HudFrame {
    anchors.fill: parent
    arm: Style.space(10)
    color: bar.frameTone
  }

  ColumnLayout {
    id: content
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.margins: Style.space(10)
    spacing: Style.space(9)

    // ---- Header row
    RowLayout {
      Layout.fillWidth: true
      spacing: Style.space(8)

      Rectangle {
        implicitWidth: Math.max(8, Style.space(10))
        implicitHeight: implicitWidth
        radius: implicitWidth / 2
        color: bar.mode === "recording" ? bar.recRed : Commons.Color.accent
        opacity: 1
        SequentialAnimation on opacity {
          running: bar.mode === "recording"
          loops: Animation.Infinite
          alwaysRunToEnd: true
          NumberAnimation { to: 0.15; duration: bar.finalCountdown ? 240 : 420; easing.type: Easing.InOutQuad }
          NumberAnimation { to: 1.0; duration: bar.finalCountdown ? 240 : 420; easing.type: Easing.InOutQuad }
        }
      }

      HudLabel {
        text: bar.mode === "recording" ? ("Recording  " + (Calls.clock(bar.liveDurationMs) || "0:00"))
              : bar.mode === "paused" ? ("Paused  " + (Calls.clock(bar.liveDurationMs) || "0:00"))
              : bar.mode === "preview" ? ("Video preview  ·  " + (Calls.clock(bar.trimmedDurationMs) || "0:00"))
              : "Video message"
        foreground: bar.mode === "recording" ? bar.recRed : Commons.Color.accent
        strength: 1
        font.bold: true
      }

      HudLabel {
        Layout.fillWidth: true
        visible: bar.cameraName.length > 0 && bar.mode !== "preview"
        elide: Text.ElideMiddle
        foreground: bar.fg
        strength: 0.55
        text: "CAM " + bar.cameraName
      }
      Item { visible: bar.cameraName.length === 0 || bar.mode === "preview"; Layout.fillWidth: true }

      HudLabel {
        visible: bar.statusMessage.length > 0 || bar.localError.length > 0
        foreground: bar.localError.length > 0 ? bar.recRed : Commons.Color.accent
        strength: 0.95
        text: bar.localError.length > 0 ? bar.localError : bar.statusMessage
      }

      Button {
        iconText: "󰅖"
        tooltipText: "Cancel video message (Esc)"
        enabled: !bar.busy
        onClicked: {
          if (bar.mode === "preview" && bar.savedFileCount > 0) bar.confirmDiscardOpen = !bar.confirmDiscardOpen
          else bar.cancelAll(false)
        }
      }
    }

    // ---- Main row: video frame on the left, clean state-specific panel on the right
    RowLayout {
      Layout.fillWidth: true
      spacing: Style.space(12)

      Rectangle {
        Layout.preferredWidth: Style.space(264)
        Layout.preferredHeight: Style.space(156)
        Layout.alignment: Qt.AlignTop
        radius: Math.min(Style.cornerRadius, Style.space(4))
        color: Util.alpha(Commons.Color.background, 0.94)
        border.width: 1
        border.color: Util.alpha(bar.frameTone, 0.45)
        clip: true

        Column {
          anchors.centerIn: parent
          visible: !bar.hasCamera && bar.mode !== "preview"
          spacing: Style.space(4)
          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            text: "󰕧"
            textFormat: Text.PlainText
            color: bar.recRed
            font.family: Style.font.family
            font.pixelSize: Style.font.displayLarge
          }
          HudLabel {
            anchors.horizontalCenter: parent.horizontalCenter
            text: "No camera detected"
            foreground: bar.recRed
          }
        }

        // Live camera capture session (active only while in ready/recording/paused)
        Loader {
          id: captureLoader
          anchors.fill: parent
          active: bar.open && bar.hasCamera && bar.mode !== "preview"
          sourceComponent: Item {
            id: cap
            anchors.fill: parent
            property real durationMs: 0
            property bool aborting: false
            property bool retryingFallback: false
            property string lastPath: ""
            property var lastPreset: null

            Timer {
              id: fallbackRetryTimer
              interval: 80
              repeat: false
              onTriggered: {
                if (cap.retryingFallback && cap.lastPath.length > 0 && cap.lastPreset) {
                  cap.retryingFallback = false
                  cap.startRecording(cap.lastPath, cap.lastPreset)
                }
              }
            }

            function startRecording(path, preset) {
              fallbackRetryTimer.stop()
              aborting = false
              retryingFallback = false
              durationMs = 0
              lastPath = path
              lastPreset = preset
              rec.mediaFormat.fileFormat = MediaFormat.MPEG4
              rec.mediaFormat.videoCodec = bar.useFallbackVideoCodec
                ? MediaFormat.VideoCodec.MPEG4
                : MediaFormat.VideoCodec.H264
              rec.mediaFormat.audioCodec = MediaFormat.AudioCodec.AAC
              rec.videoResolution = Qt.size(preset.width || 1280, preset.height || 720)
              rec.videoBitRate = preset.videoBps || 4500000
              rec.audioBitRate = preset.audioBps || 128000
              rec.outputLocation = "file://" + path
              rec.record()
            }
            function pauseRecording() { rec.pause() }
            function resumeRecording() { rec.record() }
            function stopRecording() { rec.stop() }
            function abortRecording() {
              fallbackRetryTimer.stop()
              retryingFallback = false
              aborting = true
              rec.stop()
            }

            CaptureSession {
              camera: Camera {
                id: cam
                cameraDevice: devices.defaultVideoInput
                active: true
                onErrorOccurred: function(err, errStr) { bar.localError = Model.singleLine(errStr || "camera error", 100) }
              }
              audioInput: AudioInput {
                device: devices.defaultAudioInput
              }
              videoOutput: liveView
              recorder: MediaRecorder {
                id: rec
                onDurationChanged: function(duration) {
                  cap.durationMs = Number(duration) || 0
                  if (bar.mode === "recording" && cap.durationMs >= bar.hardMaxDurationMs) {
                    bar.limitReached = true
                    rec.stop()
                  }
                }
                onRecorderStateChanged: function(recorderState) {
                  if (recorderState === MediaRecorder.RecordingState) {
                    bar.mode = "recording"
                    bar.requestMicMeter(true)
                  } else if (recorderState === MediaRecorder.PausedState) {
                    bar.mode = "paused"
                    bar.requestMicMeter(false)
                  } else if (recorderState === MediaRecorder.StoppedState) {
                    bar.requestMicMeter(false)
                    if (cap.retryingFallback) {
                      cap.aborting = false
                      fallbackRetryTimer.restart()
                      return
                    }
                    if (cap.aborting) { cap.aborting = false; return }
                    if (bar.mode === "recording" || bar.mode === "paused") {
                      var outUrl = String(actualLocation || outputLocation || "")
                      var outPath = outUrl.replace(/^file:\/\//, "")
                      var dur = Math.max(250, Number(cap.durationMs) || 0)
                      bar.recordedPath = outPath || bar.capturePath
                      bar.recordedDurationMs = dur
                      bar.trimStartMs = 0
                      bar.trimEndMs = dur
                      if (bar.sendOnStop) {
                        bar.sendOnStop = false
                        bar.mode = "preview"
                        bar.requestFinalizeAndSend(bar.recordedPath, bar.quality, 0, dur)
                      } else {
                        bar.previewReady = false
                        bar.mode = "preview"
                        previewAssetDelay.restart()
                      }
                    }
                  }
                }
                onErrorOccurred: function(err, errStr) {
                  // Some VA-API drivers (e.g. Intel Kaby Lake iHD with Qt6's yuv420p
                  // surface choice) open h264_vaapi and then fail on frame 1 with
                  // "Input/output error". Retry once with software MPEG4; the bridge
                  // always transcodes final clips to Signal-compatible H.264 + AAC.
                  if (!bar.useFallbackVideoCodec && !cap.aborting && cap.durationMs < 250 && cap.lastPath.length > 0 && cap.lastPreset) {
                    bar.useFallbackVideoCodec = true
                    cap.aborting = true
                    cap.retryingFallback = true
                    bar.localError = ""
                    if (rec.recorderState === MediaRecorder.StoppedState) {
                      cap.aborting = false
                      fallbackRetryTimer.restart()
                    }
                    return
                  }
                  bar.requestMicMeter(false)
                  bar.localError = Model.singleLine(errStr || "video recorder error", 100)
                  bar.mode = "ready"
                }
              }
            }

            VideoOutput {
              id: liveView
              anchors.fill: parent
              fillMode: VideoOutput.PreserveAspectFit
            }

            // Live REC / PAUSED / 10s countdown badge in top-left of viewfinder
            Rectangle {
              visible: !!bar && (bar.mode === "recording" || bar.mode === "paused")
              anchors.left: parent.left
              anchors.top: parent.top
              anchors.margins: Style.space(6)
              width: recBadgeRow.implicitWidth + Style.space(12)
              height: recBadgeRow.implicitHeight + Style.space(6)
              radius: Style.cornerRadius
              color: !!bar && bar.finalCountdown ? Util.alpha(bar.recRed, 0.9) : Util.alpha(Commons.Color.background, 0.84)
              opacity: 1
              SequentialAnimation on opacity {
                running: !!bar && bar.finalCountdown
                loops: Animation.Infinite
                alwaysRunToEnd: true
                NumberAnimation { to: 0.28; duration: 300; easing.type: Easing.InOutQuad }
                NumberAnimation { to: 1.0; duration: 300; easing.type: Easing.InOutQuad }
              }
              Row {
                id: recBadgeRow
                anchors.centerIn: parent
                spacing: Style.space(5)
                Rectangle {
                  anchors.verticalCenter: parent.verticalCenter
                  width: Style.space(6); height: width; radius: width / 2
                  color: bar && bar.finalCountdown ? Commons.Color.background : (bar && bar.mode === "paused" ? Commons.Color.accent : bar.recRed)
                  opacity: 1
                  SequentialAnimation on opacity {
                    running: !!bar && bar.mode === "recording" && !bar.finalCountdown
                    loops: Animation.Infinite
                    alwaysRunToEnd: true
                    NumberAnimation { to: 0.15; duration: 420 }
                    NumberAnimation { to: 1.0; duration: 420 }
                  }
                }
                HudLabel {
                  anchors.verticalCenter: parent.verticalCenter
                  text: {
                    if (!bar) return ""
                    if (bar.mode === "paused") return "PAUSED " + (Calls.clock(cap.durationMs) || "0:00")
                    if (bar.liveOverPreset) return "OVER +" + (Calls.clock(cap.durationMs - bar.maxDurationMs) || "0:00")
                    if (bar.finalCountdown) return (Calls.clock(bar.liveRemainingMs) || "0:00") + " LEFT"
                    return "REC " + (Calls.clock(cap.durationMs) || "0:00")
                  }
                  foreground: bar && bar.finalCountdown ? Commons.Color.background : (bar && bar.mode === "paused" ? Commons.Color.accent : bar.recRed)
                  strength: 1
                  font.bold: true
                }
              }
            }
          }
        }

        // Recorded clip preview player (active only in "preview" mode; camera is off).
        // Uses the bridge's all-intra (-g 1) 420p scrub proxy as soon as it finishes (~1 s)
        // so dragging either In/Out trim handle decodes and paints every frame at ~30 fps in real time.
        Loader {
          id: previewLoader
          anchors.fill: parent
          active: bar.open && bar.mode === "preview" && bar.previewReady && bar.recordedPath.length > 0
          sourceComponent: Item {
            id: prev
            anchors.fill: parent
            property string activeSource: bar.previewProxyPath.length > 0 ? bar.previewProxyPath : bar.recordedPath
            property bool pendingProxySwap: false
            property bool userInteracted: false
            property bool priming: false
            property bool videoPrimed: false
            property bool scrubbing: false
            property real primeTargetMs: 0
            property real pendingSeekMs: -1
            property real scrubDisplayMs: 0
            property real lastScrubAudioAt: 0
            property real lastScrubAudioMs: -1000
            property var liveLevels: []
            property real currentLevel: 0
            property real peakLevel: 0
            readonly property bool playing: prevPlayer.playbackState === MediaPlayer.PlayingState && !prev.priming
            readonly property real posMs: prev.scrubbing ? prev.scrubDisplayMs : (Number(prevPlayer.position) || 0)
            readonly property real durMs: prevPlayer.duration > 0 ? prevPlayer.duration : bar.recordedDurationMs

            function swapToProxyNow(targetMs) {
              if (!bar.previewProxyPath || prev.activeSource === bar.previewProxyPath) return
              prev.pendingProxySwap = false
              prev.primeTargetMs = prev.clampPlayableMs(targetMs)
              prev.videoPrimed = false
              prev.priming = false
              prev.activeSource = bar.previewProxyPath
            }

            Connections {
              target: bar
              function onPreviewProxyPathChanged() {
                if (!bar.previewProxyPath || prev.activeSource === bar.previewProxyPath) return
                if (prev.playing) {
                  prev.pendingProxySwap = true
                } else {
                  prev.swapToProxyNow(prev.posMs)
                }
              }
            }

            function updateWave() {
              if (!playing || !bar.hasPreviewAudio) { liveLevels = []; currentLevel = 0; return }
              var win = Calls.levelsAt(bar.previewAudioLevels, bar.previewAudioFrameMs || 50, Number(prevPlayer.position) || 0)
              liveLevels = win
              var cur = win.length > 0 ? (Number(win[win.length - 1]) || 0) : 0
              currentLevel = cur
              if (cur > peakLevel) peakLevel = cur
            }

            function clampPlayableMs(ms) {
              var cap = durMs > 60 ? (durMs - 40) : durMs
              return Math.max(0, Math.min(cap, Math.round(Number(ms) || 0)))
            }

            function primeAt(ms) {
              prev.priming = true
              prev.primeTargetMs = prev.clampPlayableMs(ms)
              prevPlayer.play()
            }

            function applyLiveSeek(ms) {
              var target = prev.clampPlayableMs(ms)
              if (prev.pendingProxySwap && bar.previewProxyPath) {
                prev.swapToProxyNow(target)
                return
              }
              if (prevPlayer.playbackState === MediaPlayer.StoppedState) {
                prev.primeAt(target)
              } else {
                prevPlayer.position = target
              }
            }

            Timer {
              id: liveSeekTimer
              interval: 33
              repeat: false
              onTriggered: {
                if (prev.pendingSeekMs >= 0) {
                  var target = prev.pendingSeekMs
                  prev.pendingSeekMs = -1
                  prev.applyLiveSeek(target)
                }
              }
            }

            Timer {
              id: primeSettleTimer
              interval: 50
              repeat: false
              onTriggered: {
                if (!prev.playing && prevPlayer.playbackState === MediaPlayer.PausedState) {
                  var settlePos = prev.primeTargetMs > 0 ? prev.primeTargetMs : Math.min(40, Math.max(0, prev.durMs - 40))
                  prevPlayer.position = settlePos
                }
              }
            }

            Timer {
              id: scrubAudioStop
              interval: 120
              repeat: false
              onTriggered: if (scrubAudioPlayer.playbackState === MediaPlayer.PlayingState) scrubAudioPlayer.pause()
            }

            MediaPlayer {
              id: scrubAudioPlayer
              source: prev.activeSource.length > 0 ? ("file://" + prev.activeSource) : ""
              audioOutput: AudioOutput { muted: bar.muteScrubAudio }
            }

            function triggerScrubAudio(targetMs, force) {
              if (bar.muteScrubAudio || prev.playing) {
                scrubAudioStop.stop()
                if (scrubAudioPlayer.playbackState === MediaPlayer.PlayingState) scrubAudioPlayer.pause()
                return
              }
              var now = Date.now()
              if (!force && (now - prev.lastScrubAudioAt < 95 || Math.abs(targetMs - prev.lastScrubAudioMs) < 55)) return
              prev.lastScrubAudioAt = now
              prev.lastScrubAudioMs = targetMs
              scrubAudioPlayer.position = targetMs
              if (scrubAudioPlayer.playbackState !== MediaPlayer.PlayingState) scrubAudioPlayer.play()
              scrubAudioStop.restart()
            }

            function stopScrubAudio() {
              scrubAudioStop.stop()
              if (scrubAudioPlayer.playbackState === MediaPlayer.PlayingState) scrubAudioPlayer.pause()
            }

            Timer {
              interval: 50
              repeat: true
              running: prev.playing && bar.hasPreviewAudio
              onTriggered: prev.updateWave()
            }

            function togglePlay() {
              prev.userInteracted = true
              prev.stopScrubAudio()
              if (playing) {
                prevPlayer.pause()
                if (prev.pendingProxySwap && bar.previewProxyPath) prev.swapToProxyNow(prevPlayer.position)
              } else {
                prev.priming = false
                prev.scrubbing = false
                var s = bar.trimStartMs
                var e = bar.effectiveTrimEndMs
                if (prevPlayer.position < s || (e > 0 && prevPlayer.position >= e - 80)) prevPlayer.position = s
                prevPlayer.play()
              }
            }
            function seekTo(ms) {
              prev.userInteracted = true
              var target = prev.clampPlayableMs(ms)
              prev.scrubDisplayMs = target
              if (playing) {
                prevPlayer.position = target
              } else {
                prev.applyLiveSeek(target)
              }
            }
            function scrubTo(ms, immediate) {
              prev.userInteracted = true
              if (playing) prevPlayer.pause()
              var target = prev.clampPlayableMs(ms)
              prev.scrubDisplayMs = target
              prev.pendingSeekMs = target
              if (prev.scrubbing) prev.triggerScrubAudio(target, immediate === true)
              else prev.stopScrubAudio()
              if (prev.pendingProxySwap && bar.previewProxyPath) {
                prev.swapToProxyNow(target)
                return
              }
              if (immediate === true) {
                liveSeekTimer.stop()
                prev.pendingSeekMs = -1
                prev.applyLiveSeek(target)
              } else if (!liveSeekTimer.running) {
                liveSeekTimer.start()
              }
            }

            Connections {
              target: prevSurface.videoSink
              function onVideoFrameChanged() {
                // Ignore empty/cleared frames emitted when MediaPlayer changes source or stops.
                var hasFrame = prevSurface.videoSink && prevSurface.videoSink.videoSize.width > 0
                if (!hasFrame || prevPlayer.playbackState === MediaPlayer.StoppedState) return
                if (prev.priming) {
                  prev.priming = false
                  prev.videoPrimed = true
                  prevPlayer.pause()
                  primeSettleTimer.restart()
                } else if (!prev.videoPrimed) {
                  prev.videoPrimed = true
                }
              }
            }

            MediaPlayer {
              id: prevPlayer
              source: prev.activeSource.length > 0 ? ("file://" + prev.activeSource) : ""
              audioOutput: AudioOutput { id: prevAudio; muted: prev.priming }
              videoOutput: prevSurface
              onMediaStatusChanged: {
                if ((mediaStatus === MediaPlayer.LoadedMedia || mediaStatus === MediaPlayer.BufferedMedia)
                    && !prev.videoPrimed && !prev.priming) {
                  prev.primeAt(prev.primeTargetMs > 0 ? prev.primeTargetMs : bar.trimStartMs)
                } else if (mediaStatus === MediaPlayer.EndOfMedia) {
                  prev.primeAt(bar.trimStartMs)
                }
              }
              onPlaybackStateChanged: {
                if (playbackState === MediaPlayer.PlayingState && !prev.priming) {
                  prev.updateWave()
                } else {
                  prev.liveLevels = []
                }
              }
              onDurationChanged: {
                if (duration > 0 && bar.recordedDurationMs !== duration) {
                  var wasFull = bar.trimEndMs === 0 || Math.abs(bar.trimEndMs - bar.recordedDurationMs) < 300
                  bar.recordedDurationMs = duration
                  if (wasFull || bar.trimEndMs > duration) bar.trimEndMs = duration
                }
              }
              onPositionChanged: {
                if (prev.priming) return
                if (playbackState === MediaPlayer.PlayingState && bar.effectiveTrimEndMs > 0) {
                  var stopAt = Math.min(bar.effectiveTrimEndMs, Math.max(0, prev.durMs - 50))
                  if (position >= stopAt) {
                    pause()
                    position = bar.trimStartMs
                    if (prev.pendingProxySwap && bar.previewProxyPath) prev.swapToProxyNow(bar.trimStartMs)
                  }
                }
              }
            }

            VideoOutput {
              id: prevSurface
              anchors.fill: parent
              fillMode: VideoOutput.PreserveAspectFit
            }

            // Keep the guaranteed ffmpeg poster visible until the user actually plays or scrubs
            // (and whenever VideoOutput is still priming after a source swap) so preview is never blank.
            Rectangle {
              anchors.fill: parent
              visible: (!prev.userInteracted || !prev.videoPrimed) && bar.previewPosterPath.length > 0
              color: Util.alpha(Commons.Color.background, 0.96)
              Image {
                anchors.fill: parent
                source: bar.previewPosterPath.length > 0 ? ("file://" + bar.previewPosterPath) : ""
                asynchronous: true
                cache: false
                smooth: true
                fillMode: Image.PreserveAspectFit
              }
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: prev.togglePlay()
            }

            Rectangle {
              visible: !prev.playing && !prev.scrubbing
              anchors.centerIn: parent
              width: Style.space(42); height: width; radius: width / 2
              color: Util.alpha(Commons.Color.background, 0.78)
              border.width: 2; border.color: Commons.Color.accent
              Text {
                anchors.centerIn: parent
                text: "\u{F040A}"
                textFormat: Text.PlainText
                color: Commons.Color.accent
                font.family: Style.font.family
                font.pixelSize: Style.font.icon
              }
            }
          }
        }
      }

      // ---- Right panel
      ColumnLayout {
        Layout.fillWidth: true
        Layout.preferredHeight: Style.space(156)
        spacing: Style.space(7)

        // ==== STATE 1: READY
        ColumnLayout {
          visible: bar.mode === "ready"
          Layout.fillWidth: true
          Layout.fillHeight: true
          spacing: Style.space(8)

          HudLabel {
            text: "Quality  ·  " + (bar.activePreset.summary || "1080p · Best")
            foreground: bar.fg
            strength: 0.8
            font.bold: true
          }

          Flow {
            Layout.fillWidth: true
            spacing: Style.space(5)
            Repeater {
              model: bar.presets
              delegate: Button {
                required property var modelData
                bordered: true
                text: modelData.label
                selected: bar.quality === modelData.id
                enabled: !bar.busy
                tooltipText: modelData.summary + " — up to " + (Calls.clock(modelData.maxDurationMs) || "") + " under 95 MB"
                onClicked: bar.quality = modelData.id
              }
            }
          }

          Flow {
            Layout.fillWidth: true
            spacing: Style.space(6)
            HudChip {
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
          }

          Item { Layout.fillHeight: true }

          RowLayout {
            Layout.fillWidth: true
            spacing: Style.space(8)
            Button {
              bordered: true
              iconText: "\u{F044A}"
              text: "Start recording"
              foreground: bar.recRed
              enabled: bar.hasCamera && bar.capturePath.length > 0 && !bar.busy
              tooltipText: "Start recording video from " + (bar.cameraName || "default camera")
              onClicked: bar.startCapture()
            }
            Item { Layout.fillWidth: true }
          }
        }

        // ==== STATE 2: RECORDING / PAUSED
        ColumnLayout {
          visible: bar.mode === "recording" || bar.mode === "paused"
          Layout.fillWidth: true
          Layout.fillHeight: true
          spacing: Style.space(7)

          RowLayout {
            Layout.fillWidth: true
            HudLabel {
              text: "Telemetry  ·  " + (bar.activePreset.summary || "1080p · Best")
              foreground: bar.fg
              strength: 0.75
              font.bold: true
            }
            Item { Layout.fillWidth: true }
            HudLabel {
              text: bar.limitReached ? "MAX LIMIT REACHED"
                    : bar.liveOverPreset ? ("OVER " + bar.activePreset.label.toUpperCase() + (bar.liveFallbackPreset ? (" · " + bar.liveFallbackPreset.label.toUpperCase() + " FITS") : ""))
                    : ("LEFT  " + (Calls.clock(bar.liveRemainingMs) || "0:00"))
              foreground: bar.finalCountdown ? bar.recRed : Commons.Color.accent
              strength: 1
              font.bold: true
              opacity: 1
              SequentialAnimation on opacity {
                running: bar.finalCountdown
                loops: Animation.Infinite
                alwaysRunToEnd: true
                NumberAnimation { to: 0.2; duration: 300; easing.type: Easing.InOutQuad }
                NumberAnimation { to: 1.0; duration: 300; easing.type: Easing.InOutQuad }
              }
            }
          }

          // Budget progress bar (flashes red during the last 10 seconds!)
          Item {
            Layout.fillWidth: true
            implicitHeight: Style.space(7)
            readonly property real frac: bar.maxDurationMs > 0 ? Math.max(0, Math.min(1, bar.liveDurationMs / bar.maxDurationMs)) : 0
            Rectangle {
              anchors.fill: parent
              radius: height / 2
              color: Util.alpha(bar.fg, 0.14)
              Rectangle {
                width: parent.width * parent.parent.frac
                height: parent.height
                radius: parent.radius
                color: bar.finalCountdown ? bar.recRed : Commons.Color.accent
                opacity: 1
                SequentialAnimation on opacity {
                  running: bar.finalCountdown
                  loops: Animation.Infinite
                  alwaysRunToEnd: true
                  NumberAnimation { to: 0.25; duration: 300 }
                  NumberAnimation { to: 1.0; duration: 300 }
                }
              }
            }
          }

          Flow {
            Layout.fillWidth: true
            spacing: Style.space(6)
            HudChip {
              foreground: bar.fg
              label: "Est size"
              value: "~" + (Model.sizeLabel(bar.liveEstBytes) || "0 B") + " / " + Model.sizeLabel(bar.maxBytes)
              tone: bar.finalCountdown ? bar.recRed : Commons.Color.accent
              toned: bar.finalCountdown
            }
            HudChip {
              foreground: bar.fg
              label: "Max"
              value: Calls.clock(bar.maxDurationMs) || ""
            }
          }

          Item { Layout.fillHeight: true }

          RowLayout {
            Layout.fillWidth: true
            spacing: Style.space(6)
            Button {
              bordered: true
              selected: bar.mode === "paused"
              iconText: bar.mode === "paused" ? "\u{F040A}" : "\u{F03E4}"
              text: bar.mode === "paused" ? "Resume" : "Pause"
              enabled: !bar.busy && !(bar.mode === "paused" && bar.limitReached)
              tooltipText: bar.mode === "paused" ? "Continue recording video" : "Pause recording without losing footage"
              onClicked: bar.mode === "paused" ? bar.resumeCapture() : bar.pauseCapture()
            }
            Button {
              bordered: true
              iconText: "\u{F04DB}"
              text: "Stop"
              enabled: !bar.busy
              tooltipText: "Stop recording to preview and trim before sending"
              onClicked: bar.stopCapture(false)
            }
            Item { Layout.fillWidth: true }
            Button {
              bordered: true
              iconText: "󰒊"
              text: "Send"
              foreground: Commons.Color.accent
              enabled: !bar.busy
              tooltipText: "Finish and send video right away"
              onClicked: bar.stopCapture(true)
            }
          }
        }

        // ==== STATE 3: PREVIEW (downward-only compression + fit guidance + Retake / Discard / Send)
        ColumnLayout {
          visible: bar.mode === "preview"
          Layout.fillWidth: true
          Layout.fillHeight: true
          spacing: Style.space(6)

          HudLabel {
            text: bar.selectablePresets.length > 1
                  ? ("Compress output  ·  " + (bar.activePreset.summary || ""))
                  : ("Output  ·  " + (bar.activePreset.summary || ""))
            foreground: bar.fg
            strength: 0.8
            font.bold: true
          }

          Flow {
            visible: bar.selectablePresets.length > 1
            Layout.fillWidth: true
            spacing: Style.space(5)
            Repeater {
              model: bar.selectablePresets
              delegate: Button {
                required property var modelData
                readonly property bool fits: bar.presetFits(modelData, bar.trimmedDurationMs)
                readonly property real estBytes: bar.presetEstBytes(modelData, bar.trimmedDurationMs)
                bordered: true
                text: modelData.label + (bar.trimmedOverLimit && fits ? " ✓" : "")
                selected: bar.quality === modelData.id
                foreground: !fits ? bar.recRed : (bar.trimmedOverLimit && fits ? Commons.Color.accent : bar.fg)
                enabled: !bar.busy
                tooltipText: modelData.summary + " · ~" + (Model.sizeLabel(estBytes) || "0 B") + (fits ? " — fits under 95 MB" : " — over 95 MB limit")
                onClicked: bar.quality = modelData.id
              }
            }
          }

          // Clear guidance when selected quality exceeds Signal's limit: shows which compression preset makes it sendable.
          RowLayout {
            visible: bar.trimmedOverLimit
            Layout.fillWidth: true
            spacing: Style.space(6)
            HudLabel {
              Layout.fillWidth: true
              elide: Text.ElideRight
              foreground: bar.recommendedPreset ? Commons.Color.accent : bar.recRed
              strength: 1
              font.bold: true
              text: bar.recommendedPreset
                    ? ("Too large at " + bar.activePreset.label + " · " + bar.recommendedPreset.label + " (~" + Model.sizeLabel(bar.presetEstBytes(bar.recommendedPreset, bar.trimmedDurationMs)) + ") fits")
                    : ("Too large even at Compact · Trim shorter to send")
            }
            Button {
              visible: bar.recommendedPreset !== null
              bordered: true
              text: bar.recommendedPreset ? ("Use " + bar.recommendedPreset.label) : ""
              foreground: Commons.Color.accent
              enabled: !bar.busy
              onClicked: if (bar.recommendedPreset) bar.quality = bar.recommendedPreset.id
            }
          }

          Flow {
            Layout.fillWidth: true
            spacing: Style.space(6)
            HudChip {
              foreground: bar.fg
              label: "Clip"
              value: Calls.clock(bar.trimmedDurationMs) || "0:00"
            }
            HudChip {
              foreground: bar.fg
              label: "Est size"
              value: "~" + (Model.sizeLabel(bar.trimmedEstBytes) || "0 B") + " / " + Model.sizeLabel(bar.maxBytes)
              tone: bar.trimmedOverLimit ? bar.recRed : Commons.Color.accent
              toned: bar.trimmedOverLimit
            }
          }

          Item { Layout.fillHeight: true }

          RowLayout {
            Layout.fillWidth: true
            spacing: Style.space(6)
            Button {
              bordered: true
              text: "Retake"
              enabled: !bar.busy
              tooltipText: bar.savedFileCount > 0 ? "Delete saved file(s) and record again" : "Discard this clip and record again"
              onClicked: bar.retake()
            }
            Button {
              bordered: true
              text: "Discard"
              selected: bar.confirmDiscardOpen
              enabled: !bar.busy
              tooltipText: bar.savedFileCount > 0 ? "Discard from chat or also delete saved file(s)" : "Cancel and delete this recording"
              onClicked: {
                if (bar.savedFileCount > 0) bar.confirmDiscardOpen = !bar.confirmDiscardOpen
                else bar.cancelAll(false)
              }
            }
            Item { Layout.fillWidth: true }
            Button {
              bordered: true
              iconText: "󰒊"
              text: bar.busy ? "Compressing…" : "Send video"
              foreground: bar.trimmedOverLimit ? bar.recRed : Commons.Color.accent
              enabled: !bar.busy && bar.recordedPath.length > 0 && bar.trimmedDurationMs >= 250
              tooltipText: bar.trimmedOverLimit ? "Select a fitting compression preset (✓) or trim shorter" : "Compress and send video message"
              onClicked: bar.requestFinalizeAndSend(bar.recordedPath, bar.quality, bar.trimStartMs, bar.effectiveTrimEndMs)
            }
          }
        }
      }
    }

    // ---- Live mic waveform while recording video
    ColumnLayout {
      visible: bar.mode === "recording" || bar.mode === "paused"
      Layout.fillWidth: true
      spacing: Style.space(3)
      RowLayout {
        Layout.fillWidth: true
        HudLabel {
          text: bar.mode === "paused" ? "Audio  ·  Paused" : "Audio  ·  Mic"
          foreground: bar.mode === "paused" ? bar.fg : Commons.Color.accent
          strength: 0.85
          font.bold: true
        }
        Item { Layout.fillWidth: true }
        HudLabel {
          visible: bar.mode === "recording"
          foreground: bar.fg
          strength: 0.55
          text: "LVL " + Math.round(bar.micCurrentLevel * 100) + "  PK " + Math.round(bar.micPeakLevel * 100)
        }
      }
      Item {
        Layout.fillWidth: true
        implicitHeight: Style.space(42)
        HudWaveform {
          anchors.fill: parent
          anchors.margins: Style.space(3)
          levels: bar.mode === "recording" ? bar.micLevels : []
          foreground: bar.fg
          bar: Commons.Color.accent
          live: bar.mode === "recording"
        }
        HudFrame {
          anchors.fill: parent
          arm: Style.space(6)
          weight: 1
          color: Util.alpha(bar.fg, 0.35)
        }
      }
    }

    // ---- Inline discard choice when saved video file(s) exist in the folder
    Rectangle {
      visible: bar.mode === "preview" && bar.confirmDiscardOpen && bar.savedFileCount > 0
      Layout.fillWidth: true
      implicitHeight: videoDiscardRow.implicitHeight + Style.space(12)
      radius: Math.min(Style.cornerRadius, Style.space(4))
      color: Util.alpha(bar.recRed, 0.08)
      border.width: 1
      border.color: Util.alpha(bar.recRed, 0.45)

      RowLayout {
        id: videoDiscardRow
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
          onClicked: bar.cancelAll(false)
        }
        Button {
          bordered: true
          text: bar.savedFileCount > 1 ? "Delete files & discard" : "Delete file & discard"
          foreground: bar.recRed
          enabled: !bar.busy
          tooltipText: "Discard from this chat AND permanently delete the saved file(s) from your folder"
          onClicked: bar.cancelAll(true)
        }
        Button {
          bordered: true
          text: "Cancel"
          onClicked: bar.confirmDiscardOpen = false
        }
      }
    }

    // ---- Dedicated trim strip (preview mode only)
    Rectangle {
      visible: bar.mode === "preview" && bar.recordedDurationMs > 500
      Layout.fillWidth: true
      implicitHeight: 1
      color: Util.alpha(bar.fg, 0.12)
    }

    ColumnLayout {
      visible: bar.mode === "preview" && bar.recordedDurationMs > 500
      Layout.fillWidth: true
      spacing: Style.space(6)

      RowLayout {
        Layout.fillWidth: true
        spacing: Style.space(6)

        Button {
          bordered: true
          iconText: previewLoader.item && previewLoader.item.playing ? "\u{F03E4}" : "\u{F040A}"
          tooltipText: previewLoader.item && previewLoader.item.playing ? "Pause preview" : "Play trimmed clip"
          foreground: Commons.Color.accent
          enabled: !bar.busy && previewLoader.item !== null
          onClicked: if (previewLoader.item) previewLoader.item.togglePlay()
        }

        HudLabel {
          text: "Trim  " + (Calls.clock(bar.trimStartMs) || "0:00") + " → " + (Calls.clock(bar.effectiveTrimEndMs) || "0:00")
          foreground: bar.trimmedOverLimit ? bar.recRed : bar.fg
          strength: 0.85
          font.bold: true
        }

        HudLabel {
          visible: previewLoader.item !== null
          text: "·  at " + (previewLoader.item ? (Calls.clock(previewLoader.item.posMs) || "0:00") : "0:00")
          foreground: bar.fg
          strength: 0.55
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
          enabled: !bar.busy && previewLoader.item !== null
          tooltipText: "Set trim start to the current playhead"
          onClicked: if (previewLoader.item) bar.setTrimStart(previewLoader.item.posMs)
        }
        Button {
          bordered: true
          text: "Out"
          enabled: !bar.busy && previewLoader.item !== null
          tooltipText: "Set trim end to the current playhead"
          onClicked: if (previewLoader.item) bar.setTrimEnd(previewLoader.item.posMs)
        }
        Button {
          bordered: true
          text: "Reset"
          visible: bar.isTrimmed
          enabled: !bar.busy
          tooltipText: "Reset trim back to the full clip"
          onClicked: {
            bar.trimStartMs = 0
            bar.trimEndMs = bar.recordedDurationMs
            bar.trimRangeChanged(0, bar.recordedDurationMs, false)
            if (previewLoader.item) previewLoader.item.scrubTo(0, true)
          }
        }
      }

      Item {
        id: trimTrack
        Layout.fillWidth: true
        implicitHeight: Style.space(18)
        readonly property real dur: Math.max(1, bar.recordedDurationMs)
        readonly property real startFrac: Math.max(0, Math.min(1, bar.trimStartMs / dur))
        readonly property real endFrac: Math.max(startFrac, Math.min(1, bar.effectiveTrimEndMs / dur))
        readonly property real playFrac: previewLoader.item ? Math.max(0, Math.min(1, previewLoader.item.posMs / dur)) : startFrac

        // Clicking or dragging along the bar scrubs smoothly; In/Out handles are the primary trim controls
        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          function scrubAt(xPos, immediate) {
            if (trimTrack.width <= 0 || !previewLoader.item) return
            var frac = Math.max(0, Math.min(1, xPos / trimTrack.width))
            previewLoader.item.scrubTo(frac * trimTrack.dur, immediate)
          }
          onPressed: function(mouse) {
            if (previewLoader.item) previewLoader.item.scrubbing = true
            scrubAt(mouse.x, true)
          }
          onPositionChanged: function(mouse) {
            if (pressed) scrubAt(mouse.x, false)
          }
          onReleased: function(mouse) {
            if (previewLoader.item) previewLoader.item.scrubbing = false
            scrubAt(mouse.x, true)
          }
          onCanceled: if (previewLoader.item) { previewLoader.item.scrubbing = false; previewLoader.item.stopScrubAudio() }
        }

        Rectangle {
          anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
          height: Style.space(8); radius: height / 2
          color: Util.alpha(bar.fg, 0.14)
        }
        Rectangle {
          x: trimTrack.width * trimTrack.startFrac
          width: Math.max(4, trimTrack.width * (trimTrack.endFrac - trimTrack.startFrac))
          anchors.verticalCenter: parent.verticalCenter
          height: Style.space(8); radius: height / 2
          color: bar.trimmedOverLimit ? Util.alpha(bar.recRed, 0.75) : Util.alpha(Commons.Color.accent, 0.65)
        }
        // Subtle playback position indicator shown only while playing
        Rectangle {
          visible: previewLoader.item !== null && previewLoader.item.playing
          x: Math.max(0, Math.min(trimTrack.width - width, trimTrack.width * trimTrack.playFrac - width / 2))
          anchors.top: parent.top; anchors.bottom: parent.bottom
          width: Math.max(2, Style.space(2))
          color: bar.fg
        }
        // Left (In) trim handle — smoothly scrubs real-time video frames as you drag
        Rectangle {
          x: Math.max(0, Math.min(trimTrack.width - width, trimTrack.width * trimTrack.startFrac - width / 2))
          anchors.verticalCenter: parent.verticalCenter
          width: Style.space(10); height: Style.space(18); radius: Style.space(3)
          color: Commons.Color.accent
          MouseArea {
            anchors.fill: parent; anchors.margins: -Style.space(4)
            cursorShape: Qt.SizeHorCursor
            onPressed: if (previewLoader.item) previewLoader.item.scrubbing = true
            onPositionChanged: function(mouse) {
              if (!pressed || trimTrack.width <= 0) return
              var pt = mapToItem(trimTrack, mouse.x, 0)
              bar.setTrimStart((pt.x / trimTrack.width) * trimTrack.dur)
              if (previewLoader.item) previewLoader.item.scrubTo(bar.trimStartMs, false)
            }
            onReleased: {
              if (previewLoader.item) {
                previewLoader.item.scrubbing = false
                previewLoader.item.scrubTo(bar.trimStartMs, true)
              }
            }
            onCanceled: if (previewLoader.item) { previewLoader.item.scrubbing = false; previewLoader.item.stopScrubAudio() }
          }
        }
        // Right (Out) trim handle — smoothly scrubs real-time video frames as you drag
        Rectangle {
          x: Math.max(0, Math.min(trimTrack.width - width, trimTrack.width * trimTrack.endFrac - width / 2))
          anchors.verticalCenter: parent.verticalCenter
          width: Style.space(10); height: Style.space(18); radius: Style.space(3)
          color: Commons.Color.accent
          MouseArea {
            anchors.fill: parent; anchors.margins: -Style.space(4)
            cursorShape: Qt.SizeHorCursor
            onPressed: if (previewLoader.item) previewLoader.item.scrubbing = true
            onPositionChanged: function(mouse) {
              if (!pressed || trimTrack.width <= 0) return
              var pt = mapToItem(trimTrack, mouse.x, 0)
              bar.setTrimEnd((pt.x / trimTrack.width) * trimTrack.dur)
              if (previewLoader.item) previewLoader.item.scrubTo(Math.max(bar.trimStartMs, bar.effectiveTrimEndMs - 50), false)
            }
            onReleased: {
              if (previewLoader.item) {
                previewLoader.item.scrubbing = false
                previewLoader.item.scrubTo(Math.max(bar.trimStartMs, bar.effectiveTrimEndMs - 50), true)
              }
            }
            onCanceled: if (previewLoader.item) { previewLoader.item.scrubbing = false; previewLoader.item.stopScrubAudio() }
          }
        }
      }
    }

    // ---- Save clip bar (preview mode only: radio toggle, rename, folder picker, save trimmed as new file)
    RecordingSaveBar {
      visible: bar.mode === "preview" && bar.recordedPath.length > 0
      Layout.fillWidth: true
      kind: "video"
      saveEnabled: bar.saveEnabled
      perContactFolder: bar.perContactFolder
      contactName: bar.contactName
      defaultFolder: bar.defaultSaveFolder
      folder: bar.saveFolder
      fileName: bar.saveFileName
      extension: ".mp4"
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
        bar.requestSaveClip(bar.recordedPath, bar.quality, bar.trimStartMs, bar.effectiveTrimEndMs, bar.isTrimmed, dir, name, setDefault)
      }
    }

    // ---- Preview playback audio waveform (expands smoothly while preview plays)
    Item {
      id: previewWaveDrawer
      readonly property bool showWave: bar.mode === "preview" && previewLoader.item !== null && previewLoader.item.playing && bar.hasPreviewAudio
      property real reveal: showWave ? 1 : 0
      Behavior on reveal { NumberAnimation { duration: bar.animMs; easing.type: Easing.OutCubic } }
      Layout.fillWidth: true
      Layout.preferredHeight: previewWaveCol.implicitHeight * reveal
      visible: reveal > 0.01
      opacity: reveal
      clip: true

      ColumnLayout {
        id: previewWaveCol
        anchors.left: parent.left
        anchors.right: parent.right
        spacing: Style.space(3)
        RowLayout {
          Layout.fillWidth: true
          HudLabel {
            text: "Audio  ·  Preview"
            foreground: Commons.Color.accent
            strength: 0.85
            font.bold: true
          }
          Item { Layout.fillWidth: true }
          HudLabel {
            foreground: bar.fg
            strength: 0.55
            text: previewLoader.item ? ("LVL " + Math.round(previewLoader.item.currentLevel * 100) + "  PK " + Math.round(previewLoader.item.peakLevel * 100)) : ""
          }
        }
        Item {
          Layout.fillWidth: true
          implicitHeight: Style.space(42)
          HudWaveform {
            anchors.fill: parent
            anchors.margins: Style.space(3)
            levels: previewLoader.item ? previewLoader.item.liveLevels : []
            foreground: bar.fg
            bar: Commons.Color.accent
            live: previewLoader.item !== null && previewLoader.item.playing
          }
          HudFrame {
            anchors.fill: parent
            arm: Style.space(6)
            weight: 1
            color: Util.alpha(bar.fg, 0.35)
          }
        }
      }
    }
  }
}
