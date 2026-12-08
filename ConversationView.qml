// SPDX-License-Identifier: GPL-3.0-or-later
import QtQuick
import QtQuick.Controls as QQC
import QtQuick.Layouts
import QtMultimedia
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model
import "Emoji.js" as Emoji
import "Telemetry.js" as Telemetry
import "Calls.js" as Calls

// One conversation: thread, composer, attachments, quote, reactions. Used by
// the click-to-reply popup and, unchanged, by the tabs of the chat window, so
// both look and behave the same. Everything shown is PlainText, except a
// message body with a link in it (see bodyText). Messages, reactions and
// deletes go to the bridge as requests on its socket (Bridge.qml); the two
// things that still start a program (the file listing for the attachment
// picker and reading the clipboard) run the CLI as an argv array.
//
// Colours, spacing, rounding and fonts all come from Omarchy's Style and Color
// singletons, so the view follows whatever theme is active. The instrument-panel
// look (corner brackets, spaced capitals, lit rules, the telemetry beside the
// thread) is drawn from those same tokens: there is not one colour of its own.
Item {
  id: view

  // Omarchy only grew Util.execArgv during the 4.0.x series (absent in 4.0.0,
  // present by 4.0.4), so calling it throws on an Omarchy that predates it and
  // every action here silently does nothing. Vendor it instead of depending on
  // the version. Same form as upstream: argv is passed as positional
  // parameters and never interpolated into a shell string, and `bash -lc`
  // keeps the login PATH that resolves omarchy-* helpers.
  function execArgv(argv) {
    Quickshell.execDetached(["bash", "-lc", 'exec "$@"', "bash"].concat(argv))
  }

  // Animation length in ms. Omarchy 4.5 added a duration helper that returns 0
  // while `omarchy toggle animations` has them off; older releases do not have
  // it, so it is looked up by name rather than relied on.
  function ms(d) {
    var f = Style["duration"]
    return typeof f === "function" ? f(d) : d
  }

  required property string cliPath
  required property var bridge             // Bridge.qml
  property string conversationKey: ""
  property string conversationName: ""
  property bool connected: false
  property bool linked: false
  property bool detached: false          // true inside the chat window
  property string account: ""            // our own number, for reacting to our own messages
  property bool emojiAutoconvert: true   // :smile: / :D become emoji after the space (setting)
  property bool thumbnails: true         // picture tiles in the attachment picker (setting); off = plain list
  property int scrollSpeed: 9            // trackpad/wheel multiplier (setting)
  property bool telemetry: true          // the readings beside the thread (setting; the header's switch asks to change it)
  property bool linkPreviews: false      // link preview cards under messages (setting, off by default)
  property bool saveRecordings: true     // save recorded voice/video clips locally (setting, on by default)
  property bool recordingsPerContactFolder: true
  property bool muteScrubAudio: false    // silence audio preview while scrubbing trim handles
  property string audioRecordingsDir: "~/Signal Recordings"
  property string videoRecordingsDir: "~/Signal Recordings"
  property bool active: true             // false while the surface this view is in is hidden: nothing ticks then
  property int totalUnread: 0            // unread across every conversation, for the telemetry
  property string bridgeVersion: ""

  readonly property color fg: Commons.Color.popups.text
  readonly property color dim: Util.alpha(Commons.Color.popups.text, 0.55)
  readonly property color faint: Util.alpha(Commons.Color.popups.text, 0.38)
  readonly property color hairline: Util.alpha(Commons.Color.popups.text, 0.12)
  readonly property bool isGroup: view.conversationKey.indexOf("group:") === 0
  readonly property bool noteToSelf: view.account !== "" && view.conversationKey === "number:" + view.account
  readonly property bool alarm: !view.connected || !view.linked     // the link is down: what marks it turns red

  // Qt Quick moves a Flickable by the raw trackpad pixel delta, which on a
  // Wayland touchpad is a few pixels per event; terminals and GTK apps scale
  // it. Take over wheel events and apply the multiplier ourselves.
  // Inertia: a swipe keeps gliding and eases out, a wheel notch glides
  // instead of stepping.
  property var kineticTarget: null
  property real velocity: 0          // px per second, positive = scrolling down
  property real lastWheelAt: 0

  // A ListView's content can start above y=0 (originY moves as rows get
  // measured), so the real bounds are relative to originY.
  function clampY(flick, y) {
    var minY = flick.originY !== undefined ? flick.originY : 0
    var maxY = Math.max(minY, minY + flick.contentHeight - flick.height)
    return Math.max(minY, Math.min(maxY, y))
  }

  function scrollBy(flick, ev) {
    if (view.scrollSpeed <= 0) { ev.accepted = false; return }   // 0 = leave scrolling to Qt
    var dy = 0
    var discrete = false
    if (ev.pixelDelta && ev.pixelDelta.y !== 0) dy = ev.pixelDelta.y * view.scrollSpeed
    else if (ev.angleDelta && ev.angleDelta.y !== 0) { dy = (ev.angleDelta.y / 120) * 60 * view.scrollSpeed; discrete = true }
    if (dy === 0) { ev.accepted = false; return }
    if (flick.moving) flick.cancelFlick()
    if (flick === list) view.markUserScrolling()
    var now = Date.now()
    var dt = Math.max(8, Math.min(120, now - view.lastWheelAt))
    view.lastWheelAt = now
    if (view.kineticTarget !== flick) { view.velocity = 0; view.kineticTarget = flick }
    if (discrete) {
      // Mouse wheel: each notch is a kick that the inertia loop plays out smoothly.
      view.velocity = view.velocity * 0.6 - dy * 14
      inertia.start()
    } else {
      // Trackpad: follow the finger now, remember its speed for the glide after release.
      flick.contentY = view.clampY(flick, flick.contentY - dy)
      var instant = -dy / (dt / 1000)
      view.velocity = view.velocity * 0.5 + instant * 0.5
      inertia.stop()
      gestureEnd.restart()
    }
    ev.accepted = true
  }

  Timer {
    id: gestureEnd
    interval: 70
    onTriggered: if (Math.abs(view.velocity) > 60) inertia.start(); else view.velocity = 0
  }

  // The glide runs on the display's frame clock, so it advances exactly once
  // per rendered frame whatever the refresh rate (no timer/vsync beating).
  FrameAnimation {
    id: inertia
    running: false
    onTriggered: {
      var flick = view.kineticTarget
      if (!flick) { stop(); return }
      var dt = Math.min(0.05, Math.max(0.001, frameTime))
      if (flick === list) view.markUserScrolling()
      var before = flick.contentY
      flick.contentY = view.clampY(flick, before + view.velocity * dt)
      view.velocity *= Math.pow(0.012, dt)          // friction: ~1.2% of the speed left after a second
      if (Math.abs(view.velocity) < 25 || flick.contentY === before) { view.velocity = 0; stop() }
    }
  }
  property bool stickToBottom: true      // follow new messages unless the user scrolled up
  property string typingName: ""

  signal requestClose()
  signal requestDetach()
  signal requestTerminal()
  signal requestRaise(string key)
  signal requestCloseTab(string key)
  signal requestTelemetry(bool on)       // the owner keeps the setting; this view only asks
  signal requestSaveRecordings(bool on)
  signal requestRecordingsPerContactFolder(bool on)
  signal requestMuteScrubAudio(bool muted)
  signal requestAudioRecordingsDir(string dir)
  signal requestVideoRecordingsDir(string dir)
  signal requestSettings()

  // ---- telemetry
  //
  // Everything the rail (TelemetryRail.qml) and the strip (TelemetryStrip.qml)
  // draw. The thread's figures are worked out from the history this view
  // already fetched (Telemetry.js); the link's come from asking the bridge for
  // its status four times a minute, which is also the round trip being timed.
  // With telemetry off, or the view hidden, none of it runs.
  // Responsive tiers: vertical right-hand rail at full/medium size (narrowing
  // gently below 860 px and tightening vertically when shorter), compact chip
  // strip when narrower or shorter, and auto-hidden in a very small window so
  // the chat pane stays uncluttered.
  readonly property bool wide: view.width >= Style.space(740) && view.height >= Style.space(440)
  readonly property bool stripFits: !view.wide && view.width >= Style.space(480) && view.height >= Style.space(350)
  readonly property bool teleOn: view.telemetry && view.conversationKey.length > 0
  readonly property bool railShown: view.teleOn && view.wide
  readonly property bool stripShown: view.teleOn && view.stripFits
  readonly property bool teleHiddenBySize: view.teleOn && !view.railShown && !view.stripShown
  readonly property real railWidth: view.width >= Style.space(860) ? Style.space(212) : Style.space(184)
  property var stats: Telemetry.emptyStats()
  property real now: Date.now()
  property real rttMs: -1                // the last round trip to the bridge, -1 = none
  property var rttSamples: []
  property real bridgeUpSince: 0         // when the bridge started, by our clock
  property var trust: Telemetry.trustSummary([], 0)
  property int members: 0                // of a group
  readonly property var payload: Telemetry.payloadStats(view.teleOn ? composer.text : "")   // not counted per keystroke while nobody is looking
  readonly property int tabCount: Array.isArray(view.siblings) ? view.siblings.length : 0
  readonly property int tabsUnread: (Array.isArray(view.siblings) ? view.siblings : []).filter(function(t) { return t && t.unread === true }).length

  function toggleTelemetry() { view.requestTelemetry(!view.telemetry) }

  // ---- calls. The owner (Service.qml) follows the bridge's "call" and
  // "callLevels" events and hands the one live call down; this view draws it
  // and sends what the person asks for.
  property var activeCall: null          // the bridge's record of the live (or just ended) call, whoever it is with
  property var callTx: []                // levels being sent, oldest first
  property var callRx: []                // levels arriving
  property bool callsAvailable: false
  property string callsReason: ""        // why not, in the bridge's words
  property var callDevices: null
  readonly property bool callLive: Calls.isLive(view.activeCall)
  readonly property bool canCall: view.conversationKey.length > 0 && !view.isGroup && !view.noteToSelf
  onCallLiveChanged: if (view.callLive) { view.stopAllMedia(); if (view.voiceRecording) view.cancelVoiceRecord(); view.voiceRecorderOpen = false; if (view.videoRecorderOpen) videoRecorderBar.cancelAll() }
  onActiveChanged: if (!view.active) { view.stopAllMedia(); if (view.voiceRecording) view.cancelVoiceRecord(); view.voiceRecorderOpen = false; if (view.videoRecorderOpen) videoRecorderBar.cancelAll() }

  // ---- inline audio & video playback, and voice note recording
  // One shared MediaPlayer handles every audio message and voice note preview
  // so two messages can never talk over each other, and one activeVideoKey
  // limits inline video decoding to a single message at a time.
  property bool voiceRecordAvailable: true
  property string voiceRecordReason: ""
  property string activeAudioKey: ""
  property string activeAudioPath: ""
  property var audioWaveCache: ({})        // path -> { levels, frameMs, durationMs }
  property var audioWaveLoading: ({})      // path -> true
  property var audioLiveLevels: []
  property real audioCurrentLevel: 0
  property real audioPeakLevel: 0
  property real audioPositionMs: 0
  readonly property bool audioPlaying: audioPlayer.playbackState === MediaPlayer.PlayingState

  property string activeVideoKey: ""
  property var videoPosterCache: ({})      // path -> { poster, durationMs, width, height }
  property var videoPosterRequested: ({})  // path -> true

  property bool voiceRecorderOpen: false
  property bool voiceRecording: false
  property bool voiceRecPaused: false
  property bool voiceBusy: false
  property string voiceRecId: ""
  property string voiceRecMic: ""
  property real voiceRecDurationMs: 0
  property real voiceRecEstBytes: 0
  property real voiceRecMaxBytes: 95 * 1024 * 1024
  property real voiceRecMaxDurationMs: 0
  property real voiceRecRemainingMs: 0
  property string voiceRecCodec: "AAC 64K"
  property bool voiceRecLimitReached: false
  property var voiceRecLevels: []
  property real voiceRecCurrentLevel: 0
  property real voiceRecPeakLevel: 0
  property string draftVoicePath: ""
  property real draftVoiceDurationMs: 0
  property real draftVoiceSizeBytes: 0

  property bool videoRecordAvailable: true
  property string videoRecordReason: ""
  property var videoRecordPresets: []
  property bool videoRecorderOpen: false
  property bool videoRecorderBusy: false
  property string videoCapturePath: ""
  property string videoPreviewPoster: ""
  property string videoPreviewProxy: ""
  property var videoPreviewAudioLevels: []
  property real videoPreviewAudioFrameMs: 50
  property var videoMicLevels: []
  property real videoMicCurrentLevel: 0
  property real videoMicPeakLevel: 0
  property string videoRecorderStatus: ""
  property string _posterRetryPath: ""
  property int _scrubReqSeq: 0

  // Clip saving state for voice & video preview screens.
  property string voiceSaveFolder: ""
  property string voiceSaveBaseName: ""
  property string voiceSaveFileName: ""
  property bool voiceSaveNameEdited: false
  property bool voiceSaving: false
  property string voiceSavedFilename: ""
  property string voiceSavedDir: ""
  property var voiceSavedPaths: []
  property string voiceSaveError: ""
  property bool voiceSaveDirty: false
  property bool voiceTrimmedSaved: false

  property string videoSaveFolder: ""
  property string videoSaveBaseName: ""
  property string videoSaveFileName: ""
  property bool videoSaveNameEdited: false
  property bool videoSaving: false
  property string videoSavedFilename: ""
  property string videoSavedDir: ""
  property var videoSavedPaths: []
  property string videoSaveError: ""
  property bool videoSaveDirty: false
  property bool videoTrimmedSaved: false
  property string videoAutoSavedPath: ""

  property var _saveQueue: []
  property var _saveCurrent: null
  property var _discardedSources: ({})

  function defaultClipName(prefix) {
    return Model.recordingClipName(view.conversationName, prefix === "video" ? "video" : "voice")
  }

  function defaultSaveFolderFor(kind) {
    var base = (kind === "video" ? view.videoRecordingsDir : view.audioRecordingsDir) || "~/Signal Recordings"
    return Model.recordingSaveFolder(base, view.conversationName, view.recordingsPerContactFolder)
  }

  function resetVoiceSaveState(initName) {
    view.voiceSaveFolder = view.defaultSaveFolderFor("audio")
    view.voiceSaveBaseName = initName ? view.defaultClipName("voice") : ""
    view.voiceSaveFileName = view.voiceSaveBaseName
    view.voiceSaveNameEdited = false
    view.voiceSaving = false
    view.voiceSavedFilename = ""
    view.voiceSavedDir = ""
    view.voiceSavedPaths = []
    view.voiceSaveError = ""
    view.voiceSaveDirty = false
    view.voiceTrimmedSaved = false
  }

  function resetVideoSaveState(initName) {
    view.videoSaveFolder = view.defaultSaveFolderFor("video")
    view.videoSaveBaseName = initName ? view.defaultClipName("video") : ""
    view.videoSaveFileName = view.videoSaveBaseName
    view.videoSaveNameEdited = false
    view.videoSaving = false
    view.videoSavedFilename = ""
    view.videoSavedDir = ""
    view.videoSavedPaths = []
    view.videoSaveError = ""
    view.videoSaveDirty = false
    view.videoTrimmedSaved = false
    if (!initName) view.videoAutoSavedPath = ""
  }

  function _drainSaveQueue() {
    if (saveMediaProc.busy || view._saveCurrent !== null || view._saveQueue.length === 0) return
    var next = view._saveQueue[0]
    view._saveQueue = view._saveQueue.slice(1)
    view._saveCurrent = next
    if (next.kind === "audio") { view.voiceSaving = true; view.voiceSaveError = "" }
    else { view.videoSaving = true; view.videoSaveError = "" }
    var argv = [view.cliPath, "save-media", "--source", next.source, "--kind", next.kind, "--dir", next.dir, "--name", next.name, "--json"]
    if (next.setDefault) argv.push("--set-default")
    saveMediaProc.run(argv)
  }

  function enqueueMediaSave(kind, source, dir, name, setDefault, isTrimmed) {
    if (!source || !view.cliPath) return
    var fallbackDir = view.defaultSaveFolderFor(kind)
    var folder = String(dir || fallbackDir).trim() || fallbackDir
    var stem = String(name || "").trim() || view.defaultClipName(kind === "audio" ? "voice" : "video")
    view._saveQueue = view._saveQueue.concat([{
      kind: kind,
      source: String(source),
      dir: folder,
      name: stem,
      setDefault: setDefault === true,
      isTrimmed: isTrimmed === true
    }])
    view._drainSaveQueue()
  }

  BoundedProcess {
    id: saveMediaProc
    maxChars: 16 * 1024
    timeoutMs: 30000
    onFinished: function(ok, text) {
      var job = view._saveCurrent
      view._saveCurrent = null
      var res = null
      try { res = JSON.parse(text) } catch (e) { res = null }
      var good = ok && res && res.ok === true
      if (job) {
        // If the user clicked Retake or "Delete file & discard" while this auto-save
        // was still in flight, remove the just-written file immediately.
        if (good && view._discardedSources[job.source] === true) {
          if (typeof res.path === "string" && res.path.length > 0) view.deleteSavedMediaFiles([res.path])
          if (job.kind === "audio") view.voiceSaving = false
          else view.videoSaving = false
          view._drainSaveQueue()
          return
        }
        if (job.kind === "audio") {
          view.voiceSaving = false
          if (good) {
            view.voiceSavedFilename = String(res.filename || "")
            view.voiceSavedDir = String(res.dir || job.dir)
            if (typeof res.path === "string" && res.path.length > 0 && view.voiceSavedPaths.indexOf(res.path) < 0)
              view.voiceSavedPaths = view.voiceSavedPaths.concat([res.path])
            view.voiceSaveError = ""
            view.voiceSaveDirty = false
            if (job.isTrimmed) view.voiceTrimmedSaved = true
          } else {
            view.voiceSaveError = (res && res.error) ? String(res.error) : "could not save audio clip"
          }
        } else {
          view.videoSaving = false
          if (good) {
            view.videoSavedFilename = String(res.filename || "")
            view.videoSavedDir = String(res.dir || job.dir)
            if (typeof res.path === "string" && res.path.length > 0 && view.videoSavedPaths.indexOf(res.path) < 0)
              view.videoSavedPaths = view.videoSavedPaths.concat([res.path])
            view.videoSaveError = ""
            view.videoSaveDirty = false
            if (job.isTrimmed) view.videoTrimmedSaved = true
          } else {
            view.videoSaveError = (res && res.error) ? String(res.error) : "could not save video clip"
          }
        }
        if (good && res.defaultUpdated && res.dir) {
          if (job.kind === "video") view.requestVideoRecordingsDir(String(res.dir))
          else view.requestAudioRecordingsDir(String(res.dir))
        }
      }
      view._drainSaveQueue()
    }
  }

  function deleteSavedMediaFiles(paths) {
    if (!Array.isArray(paths) || paths.length === 0 || !view.cliPath) return
    var argv = [view.cliPath, "save-media"]
    for (var i = 0; i < paths.length; i++) {
      var p = String(paths[i] || "")
      if (p.length > 0) { argv.push("--delete"); argv.push(p) }
    }
    if (argv.length <= 2) return
    argv.push("--json")
    deleteMediaProc.run(argv)
  }

  BoundedProcess {
    id: deleteMediaProc
    maxChars: 8 * 1024
    timeoutMs: 15000
    onFinished: function(ok, text) {
      var res = null
      try { res = JSON.parse(text) } catch (e) { res = null }
      if (ok && res && res.ok === true) {
        var n = Array.isArray(res.deleted) ? res.deleted.length : 0
        if (n > 0) {
          view.notice = n === 1 ? "deleted saved clip from folder" : ("deleted " + n + " saved clips from folder")
          noticeTimer.restart()
        }
      } else if (res && res.error) {
        view.error = Model.singleLine(String(res.error), 160)
      }
    }
  }

  property real _lastVoiceScrubAt: 0
  property real _lastVoiceScrubMs: -1000

  Timer {
    id: audioScrubStop
    interval: 120
    repeat: false
    onTriggered: {
      if (view.draftVoicePath.length > 0 && view.activeAudioKey === ("draft:" + view.draftVoicePath)
          && audioPlayer.playbackState === MediaPlayer.PlayingState) {
        audioPlayer.pause()
      }
    }
  }

  Timer {
    id: posterRetryTimer
    interval: 400
    repeat: false
    onTriggered: if (view.videoRecorderOpen && view._posterRetryPath.length > 0) view.fetchVideoPreviewAssets(view._posterRetryPath, false)
  }

  MediaPlayer {
    id: audioPlayer
    audioOutput: AudioOutput {}
    onPositionChanged: {
      if (playbackState === MediaPlayer.PlayingState && view.draftVoicePath.length > 0
          && view.activeAudioKey === ("draft:" + view.draftVoicePath)
          && voiceRecorderBar.effectiveTrimEndMs > 0
          && position >= voiceRecorderBar.effectiveTrimEndMs) {
        pause()
        position = voiceRecorderBar.trimStartMs
        view.audioPositionMs = voiceRecorderBar.trimStartMs
      }
    }
    onPlaybackStateChanged: {
      if (playbackState === MediaPlayer.PlayingState) {
        view.updateAudioWave()
      } else if (playbackState === MediaPlayer.StoppedState) {
        view.audioLiveLevels = []
        view.audioPositionMs = 0
        view.audioCurrentLevel = 0
        view.audioPeakLevel = 0
      } else {
        view.audioLiveLevels = []
      }
    }
    onErrorOccurred: function(err, errStr) {
      view.error = Model.singleLine(errStr || "could not play audio", 160)
      view.stopAudio()
    }
  }

  Timer {
    id: audioWaveTick
    interval: 50
    repeat: true
    running: view.audioPlaying
    onTriggered: view.updateAudioWave()
  }

  function audioDurationFor(path, key) {
    if (view.activeAudioKey === key && audioPlayer.duration > 0) return audioPlayer.duration
    var c = view.audioWaveCache[path]
    return (c && typeof c.durationMs === "number") ? c.durationMs : 0
  }

  function updateAudioWave() {
    var pos = Number(audioPlayer.position) || 0
    view.audioPositionMs = pos
    var cached = view.audioWaveCache[view.activeAudioPath]
    if (!cached || !Array.isArray(cached.levels) || cached.levels.length === 0) {
      view.audioLiveLevels = []
      view.audioCurrentLevel = 0
      return
    }
    var win = Calls.levelsAt(cached.levels, cached.frameMs || 50, pos)
    view.audioLiveLevels = win
    var cur = win.length > 0 ? (Number(win[win.length - 1]) || 0) : 0
    view.audioCurrentLevel = cur
    if (cur > view.audioPeakLevel) view.audioPeakLevel = cur
  }

  function fetchAudioLevels(path) {
    if (!path || !view.bridge || view.audioWaveCache[path] || view.audioWaveLoading[path]) return
    var loading = Object.assign({}, view.audioWaveLoading)
    loading[path] = true
    view.audioWaveLoading = loading
    view.bridge.request("audioLevels", { path: path }, function(ok, result) {
      var l2 = Object.assign({}, view.audioWaveLoading)
      delete l2[path]
      view.audioWaveLoading = l2
      if (!ok || !result || !Array.isArray(result.levels)) return
      var cache = Object.assign({}, view.audioWaveCache)
      cache[path] = {
        levels: result.levels,
        frameMs: Number(result.frameMs) || 50,
        durationMs: Number(result.durationMs) || 0
      }
      view.audioWaveCache = cache
      if (view.activeAudioPath === path && view.audioPlaying) view.updateAudioWave()
    }, 65000)
  }

  function toggleAudio(key, path) {
    if (!key || !path) return
    audioScrubStop.stop()
    if (view.activeVideoKey.length > 0) view.activeVideoKey = ""
    if (view.activeAudioKey === key) {
      if (audioPlayer.playbackState === MediaPlayer.PlayingState) {
        audioPlayer.pause()
      } else {
        if (key === ("draft:" + view.draftVoicePath) && view.draftVoicePath.length > 0) {
          var s = voiceRecorderBar.trimStartMs
          var e = voiceRecorderBar.effectiveTrimEndMs
          var cur = Number(view.audioPositionMs) || 0
          if (cur < s || (e > 0 && cur >= e - 80)) {
            audioPlayer.position = s
            view.audioPositionMs = s
          } else {
            audioPlayer.position = cur
          }
        } else if (audioPlayer.playbackState === MediaPlayer.StoppedState) {
          audioPlayer.position = 0
          view.audioPeakLevel = 0
        }
        audioPlayer.play()
        view.fetchAudioLevels(path)
      }
      return
    }
    audioPlayer.stop()
    view.activeAudioKey = key
    view.activeAudioPath = path
    var initPos = (key === ("draft:" + view.draftVoicePath) && view.draftVoicePath.length > 0) ? voiceRecorderBar.trimStartMs : 0
    view.audioPositionMs = initPos
    view.audioLiveLevels = []
    view.audioCurrentLevel = 0
    view.audioPeakLevel = 0
    audioPlayer.source = "file://" + path
    if (initPos > 0) audioPlayer.position = initPos
    audioPlayer.play()
    view.fetchAudioLevels(path)
  }

  function seekAudio(key, ratio) {
    if (view.activeAudioKey !== key) {
      if (view.draftVoicePath.length > 0 && key === ("draft:" + view.draftVoicePath)) {
        audioPlayer.stop()
        view.activeAudioKey = key
        view.activeAudioPath = view.draftVoicePath
        audioPlayer.source = "file://" + view.draftVoicePath
      } else {
        return
      }
    }
    var dur = view.audioDurationFor(view.activeAudioPath, key)
    if (dur <= 0 && key === ("draft:" + view.draftVoicePath)) dur = view.draftVoiceDurationMs
    if (dur <= 0) return
    var target = Math.round(Math.max(0, Math.min(1, ratio)) * dur)
    audioPlayer.position = target
    view.audioPositionMs = target
    if (view.audioPlaying) view.updateAudioWave()
  }

  function scrubVoiceDraft(ratio, active) {
    if (!view.draftVoicePath) return
    var key = "draft:" + view.draftVoicePath
    if (view.activeAudioKey !== key) {
      audioPlayer.stop()
      view.activeAudioKey = key
      view.activeAudioPath = view.draftVoicePath
      audioPlayer.source = "file://" + view.draftVoicePath
      view.fetchAudioLevels(view.draftVoicePath)
    }
    var dur = view.audioDurationFor(view.draftVoicePath, key)
    if (dur <= 0) dur = view.draftVoiceDurationMs
    if (dur <= 0) return
    var clampedRatio = Math.max(0, Math.min(1, Number(ratio) || 0))
    var target = Math.round(clampedRatio * dur)
    if (!active) {
      audioScrubStop.stop()
      if (audioPlayer.playbackState === MediaPlayer.PlayingState) audioPlayer.pause()
      audioPlayer.position = target
      view.audioPositionMs = target
      return
    }
    view.audioPositionMs = target
    if (view.muteScrubAudio) {
      audioScrubStop.stop()
      if (audioPlayer.playbackState === MediaPlayer.PlayingState) audioPlayer.pause()
      audioPlayer.position = target
      return
    }
    var now = Date.now()
    if (now - view._lastVoiceScrubAt >= 95 && Math.abs(target - view._lastVoiceScrubMs) >= 45) {
      view._lastVoiceScrubAt = now
      view._lastVoiceScrubMs = target
      audioPlayer.position = target
      if (audioPlayer.playbackState !== MediaPlayer.PlayingState) audioPlayer.play()
      audioScrubStop.restart()
    }
  }

  function stopAudio() {
    audioScrubStop.stop()
    if (audioPlayer.playbackState !== MediaPlayer.StoppedState) audioPlayer.stop()
    view.activeAudioKey = ""
    view.activeAudioPath = ""
    view.audioLiveLevels = []
    view.audioPositionMs = 0
    view.audioCurrentLevel = 0
    view.audioPeakLevel = 0
  }

  function stopAllMedia() {
    view.stopAudio()
    view.activeVideoKey = ""
  }

  function ensureVideoPoster(path) {
    if (!path || !view.bridge || view.videoPosterCache[path] || view.videoPosterRequested[path]) return
    var req = Object.assign({}, view.videoPosterRequested)
    req[path] = true
    view.videoPosterRequested = req
    view.bridge.request("videoPoster", { path: path }, function(ok, result) {
      if (!ok || !result) return
      var cache = Object.assign({}, view.videoPosterCache)
      cache[path] = {
        poster: typeof result.poster === "string" ? result.poster : "",
        durationMs: Number(result.durationMs) || 0,
        width: Number(result.width) || 0,
        height: Number(result.height) || 0
      }
      view.videoPosterCache = cache
    }, 15000)
  }

  function activateVideo(key, path) {
    view.stopAudio()
    view.activeVideoKey = key
    if (path) view.fetchAudioLevels(path)
  }

  function applyVoiceTelemetry(d) {
    if (!d) return
    if (typeof d.durationMs === "number") view.voiceRecDurationMs = d.durationMs
    if (typeof d.estimatedBytes === "number") view.voiceRecEstBytes = d.estimatedBytes
    if (typeof d.maxBytes === "number" && d.maxBytes > 0) view.voiceRecMaxBytes = d.maxBytes
    if (typeof d.maxDurationMs === "number") view.voiceRecMaxDurationMs = d.maxDurationMs
    if (typeof d.remainingMs === "number") view.voiceRecRemainingMs = d.remainingMs
    if (typeof d.codec === "string" && d.codec.length > 0) view.voiceRecCodec = d.codec
    if ("limitReached" in d) view.voiceRecLimitReached = d.limitReached === true
    if ("paused" in d) view.voiceRecPaused = d.paused === true
  }

  function openVoiceRecorder() {
    if (!view.linked || !view.bridge || view.voiceBusy) return
    if (view.callLive) { view.error = "Cannot record a voice message during a call"; return }
    if (!view.voiceRecordAvailable) { view.error = Model.singleLine(view.voiceRecordReason || "Voice recording is unavailable", 160); return }
    if (view.voiceRecording) { view.stopVoiceRecord(false); return }
    if (view.voiceRecorderOpen) {
      if (view.draftVoicePath.length > 0) view.discardVoiceDraft()
      else view.voiceRecorderOpen = false
      return
    }
    if (view.videoRecorderOpen) videoRecorderBar.cancelAll()
    view.stopAllMedia()
    if (view.draftVoicePath.length > 0) view.discardVoiceDraft()
    view.error = ""
    view.voiceRecorderOpen = true
    if (view.voiceRecMaxDurationMs <= 0) {
      view.bridge.request("status", {}, function(ok, st) {
        if (ok && st && st.voiceRecord) view.applyVoiceTelemetry(st.voiceRecord)
      }, 5000)
    }
  }

  function closeVoiceRecorder() {
    if (view.voiceRecording) { view.cancelVoiceRecord(); return }
    if (view.draftVoicePath.length > 0) { view.discardVoiceDraft(); return }
    view.voiceRecorderOpen = false
  }

  function startVoiceRecord() {
    if (!view.linked || !view.bridge || view.voiceBusy || view.voiceRecording) return
    if (view.callLive) { view.error = "Cannot record a voice message during a call"; return }
    if (!view.voiceRecordAvailable) { view.error = Model.singleLine(view.voiceRecordReason || "Voice recording is unavailable", 160); return }
    if (view.videoRecorderOpen) videoRecorderBar.cancelAll()
    view.stopAllMedia()
    if (view.draftVoicePath.length > 0) view.discardVoiceDraft()
    view.error = ""
    view.voiceRecorderOpen = true
    view.voiceBusy = true
    view.voiceRecPaused = false
    view.voiceRecLimitReached = false
    view.voiceRecLevels = []
    view.voiceRecDurationMs = 0
    view.voiceRecEstBytes = 0
    view.voiceRecCurrentLevel = 0
    view.voiceRecPeakLevel = 0
    view.bridge.request("voiceRecordStart", { conversation: view.conversationKey }, function(ok, result, err) {
      view.voiceBusy = false
      if (!ok || !result) {
        view.error = Model.singleLine(err || "could not start recording", 160)
        return
      }
      view.voiceRecording = true
      view.voiceRecId = String(result.id || "")
      view.voiceRecMic = String(result.mic || "")
      view.applyVoiceTelemetry(result)
    }, 10000)
  }

  function pauseVoiceRecord() {
    if (!view.voiceRecording || view.voiceRecPaused || view.voiceBusy || !view.bridge) return
    view.voiceBusy = true
    view.bridge.request("voiceRecordPause", {}, function(ok, result, err) {
      view.voiceBusy = false
      if (!ok) { view.error = Model.singleLine(err || "could not pause recording", 160); return }
      view.voiceRecPaused = true
      view.voiceRecLevels = []
      view.applyVoiceTelemetry(result)
    }, 10000)
  }

  function resumeVoiceRecord() {
    if (!view.voiceRecording || !view.voiceRecPaused || view.voiceBusy || !view.bridge) return
    view.error = ""
    view.voiceBusy = true
    view.bridge.request("voiceRecordResume", {}, function(ok, result, err) {
      view.voiceBusy = false
      if (!ok) { view.error = Model.singleLine(err || "could not resume recording", 160); return }
      view.voiceRecPaused = false
      view.applyVoiceTelemetry(result)
    }, 10000)
  }

  function stopVoiceRecord(sendImmediately) {
    if (!view.voiceRecording || view.voiceBusy || !view.bridge) return
    view.voiceBusy = true
    view.bridge.request("voiceRecordStop", {}, function(ok, result, err) {
      view.voiceBusy = false
      view.voiceRecording = false
      view.voiceRecPaused = false
      view.voiceRecLimitReached = false
      view.voiceRecId = ""
      view.voiceRecLevels = []
      if (!ok || !result || !result.path) {
        view.error = Model.singleLine(err || "could not finish recording", 160)
        return
      }
      var path = String(result.path)
      var dur = Number(result.durationMs) || 0
      if (Array.isArray(result.levels)) {
        var cache = Object.assign({}, view.audioWaveCache)
        cache[path] = { levels: result.levels, frameMs: Number(result.frameMs) || 50, durationMs: dur }
        view.audioWaveCache = cache
      }
      view.draftVoicePath = path
      view.draftVoiceDurationMs = dur
      view.draftVoiceSizeBytes = Number(result.size) || 0
      view.resetVoiceSaveState(true)
      if (view.saveRecordings) {
        view.enqueueMediaSave("audio", path, view.voiceSaveFolder, view.voiceSaveFileName, false, false)
      }
      if (sendImmediately === true) view.sendVoiceDraft(0, dur, false)
    }, 65000)
  }

  function cancelVoiceRecord() {
    if (!view.bridge) { view.voiceRecorderOpen = false; view.voiceRecording = false; view.voiceRecPaused = false; view.voiceRecLevels = []; return }
    view.voiceBusy = true
    view.bridge.request("voiceRecordCancel", {}, function() {
      view.voiceBusy = false
      view.voiceRecorderOpen = false
      view.voiceRecording = false
      view.voiceRecPaused = false
      view.voiceRecLimitReached = false
      view.voiceRecId = ""
      view.voiceRecLevels = []
      view.voiceRecDurationMs = 0
      view.voiceRecEstBytes = 0
      view.voiceRecCurrentLevel = 0
      view.voiceRecPeakLevel = 0
    }, 10000)
  }

  function markSourceDiscarded(srcPath) {
    if (!srcPath) return
    var d = Object.assign({}, view._discardedSources)
    d[srcPath] = true
    view._discardedSources = d
    // Drop any queued (not yet started) save jobs for this discarded source.
    if (view._saveQueue.length > 0) {
      view._saveQueue = view._saveQueue.filter(function(j) { return j && j.source !== srcPath })
    }
  }

  function discardVoiceDraft(deleteSavedFiles) {
    var path = view.draftVoicePath
    var saved = view.voiceSavedPaths.slice()
    view.voiceRecorderOpen = false
    audioScrubStop.stop()
    if (deleteSavedFiles === true) {
      if (path) view.markSourceDiscarded(path)
      if (saved.length > 0) view.deleteSavedMediaFiles(saved)
    }
    if (!path) { view.resetVoiceSaveState(false); return }
    if (view.activeAudioKey === "draft:" + path) view.stopAudio()
    view.draftVoicePath = ""
    view.draftVoiceDurationMs = 0
    view.draftVoiceSizeBytes = 0
    view.resetVoiceSaveState(false)
    if (view.bridge) view.bridge.request("voiceRecordCancel", { path: path }, null)
  }

  function retakeVoiceDraft() {
    var path = view.draftVoicePath
    var saved = view.voiceSavedPaths.slice()
    audioScrubStop.stop()
    if (path) view.markSourceDiscarded(path)
    if (saved.length > 0) view.deleteSavedMediaFiles(saved)
    if (path) {
      if (view.activeAudioKey === "draft:" + path) view.stopAudio()
      view.draftVoicePath = ""
      view.draftVoiceDurationMs = 0
      view.draftVoiceSizeBytes = 0
      view.resetVoiceSaveState(false)
      if (view.bridge) view.bridge.request("voiceRecordCancel", { path: path }, null)
    }
    view.voiceRecorderOpen = true
  }

  function saveVoiceClip(path, trimStartMs, trimEndMs, isTrimmed, dir, name, setDefault) {
    if (!path) return
    var targetDir = String(dir || view.voiceSaveFolder || view.defaultSaveFolderFor("audio")).trim()
    var targetName = String(name || view.voiceSaveFileName || view.defaultClipName("voice")).trim()
    view.voiceSaveFolder = targetDir
    view.voiceSaveFileName = targetName
    if (isTrimmed && view.bridge) {
      view.voiceSaving = true
      view.voiceSaveError = ""
      view.bridge.request("audioTrim", {
        path: path,
        trimStartMs: Math.max(0, Math.round(Number(trimStartMs) || 0)),
        trimEndMs: Math.max(0, Math.round(Number(trimEndMs) || 0))
      }, function(ok, result, err) {
        if (!ok || !result || !result.path) {
          view.voiceSaving = false
          view.voiceSaveError = Model.singleLine(err || "could not trim audio", 160)
          return
        }
        view.enqueueMediaSave("audio", String(result.path), targetDir, targetName, setDefault, true)
      }, 65000)
      return
    }
    view.enqueueMediaSave("audio", path, targetDir, targetName, setDefault, false)
  }

  function openVideoRecorder() {
    if (!view.linked || !view.bridge || view.videoRecorderBusy) return
    if (view.callLive) { view.error = "Cannot record a video message during a call"; return }
    if (!view.videoRecordAvailable) { view.error = Model.singleLine(view.videoRecordReason || "Video recording is unavailable", 160); return }
    if (view.videoRecorderOpen) { videoRecorderBar.cancelAll(); return }
    view.stopAllMedia()
    if (view.voiceRecording) view.cancelVoiceRecord()
    if (view.draftVoicePath.length > 0) view.discardVoiceDraft()
    view.voiceRecorderOpen = false
    view.error = ""
    view.videoRecorderStatus = ""
    view.videoCapturePath = ""
    view.videoPreviewPoster = ""
    view.videoPreviewProxy = ""
    view.videoPreviewAudioLevels = []
    view.videoMicLevels = []
    view.videoMicCurrentLevel = 0
    view.videoMicPeakLevel = 0
    view.resetVideoSaveState(false)
    view.videoRecorderOpen = true
    view.prepareVideoCapture()
  }

  function setMicMeter(on) {
    if (!view.bridge) return
    if (on) {
      view.videoMicLevels = []
      view.videoMicCurrentLevel = 0
      view.videoMicPeakLevel = 0
      view.bridge.request("micMeterStart", {}, null, 5000)
    } else {
      view.videoMicLevels = []
      view.videoMicCurrentLevel = 0
      view.bridge.request("micMeterStop", {}, null, 5000)
    }
  }

  function fetchVideoPreviewAssets(path, allowRetry) {
    if (allowRetry !== false) {
      view.videoPreviewPoster = ""
      view.videoPreviewProxy = ""
      view.videoPreviewAudioLevels = []
      view._posterRetryPath = ""
      view._scrubReqSeq += 1
      view.resetVideoSaveState(true)
      if (view.saveRecordings && path && view.videoAutoSavedPath !== path) {
        view.videoAutoSavedPath = path
        view.enqueueMediaSave("video", path, view.videoSaveFolder, view.videoSaveFileName, false, false)
      }
    }
    if (!path || !view.bridge) return
    var seq = view._scrubReqSeq
    view.bridge.request("videoPoster", { path: path }, function(ok, result) {
      if (seq !== view._scrubReqSeq) return
      if (ok && result && typeof result.poster === "string" && result.poster.length > 0 && view.videoRecorderOpen) {
        view.videoPreviewPoster = result.poster
        view._posterRetryPath = ""
      } else if (allowRetry !== false && view.videoRecorderOpen) {
        view._posterRetryPath = path
        posterRetryTimer.restart()
      }
    }, 15000)
    if (allowRetry !== false) {
      view.bridge.request("videoScrubProxy", { path: path }, function(ok, result) {
        if (ok && result && typeof result.proxy === "string" && result.proxy.length > 0 && view.videoRecorderOpen) {
          view.videoPreviewProxy = result.proxy
        }
      }, 60000)
    }
    view.bridge.request("audioLevels", { path: path }, function(ok, result) {
      if (ok && result && Array.isArray(result.levels) && view.videoRecorderOpen) {
        view.videoPreviewAudioLevels = result.levels
        view.videoPreviewAudioFrameMs = Number(result.frameMs) || 50
      }
    }, 65000)
  }

  function fetchVideoFrameAt(path, atMs) {
    if (!path || !view.bridge || !view.videoRecorderOpen) return
    view._scrubReqSeq += 1
    var seq = view._scrubReqSeq
    var ms = Math.max(0, Math.round(Number(atMs) || 0))
    view.bridge.request("videoPoster", { path: path, atMs: ms }, function(ok, result) {
      if (seq !== view._scrubReqSeq || !view.videoRecorderOpen) return
      if (ok && result && typeof result.poster === "string" && result.poster.length > 0) {
        view.videoPreviewPoster = result.poster
      }
    }, 12000)
  }

  function saveVideoClip(path, quality, trimStartMs, trimEndMs, isTrimmed, dir, name, setDefault) {
    if (!path) return
    var targetDir = String(dir || view.videoSaveFolder || view.defaultSaveFolderFor("video")).trim()
    var targetName = String(name || view.videoSaveFileName || view.defaultClipName("video")).trim()
    view.videoSaveFolder = targetDir
    view.videoSaveFileName = targetName
    if (isTrimmed && view.bridge) {
      view.videoSaving = true
      view.videoSaveError = ""
      view.videoRecorderStatus = "Trimming…"
      view.bridge.request("videoRecordFinalize", {
        path: path,
        quality: quality || "best",
        trimStartMs: Math.max(0, Math.round(Number(trimStartMs) || 0)),
        trimEndMs: Math.max(0, Math.round(Number(trimEndMs) || 0))
      }, function(ok, result, err) {
        view.videoRecorderStatus = ""
        if (!ok || !result || !result.path) {
          view.videoSaving = false
          view.videoSaveError = Model.singleLine(err || "could not trim video", 160)
          return
        }
        view.enqueueMediaSave("video", String(result.path), targetDir, targetName, setDefault, true)
      }, 185000)
      return
    }
    view.enqueueMediaSave("video", path, targetDir, targetName, setDefault, false)
  }

  function prepareVideoCapture() {
    if (!view.bridge) return
    view.videoRecorderBusy = true
    view.bridge.request("videoRecordPrepare", {}, function(ok, result, err) {
      view.videoRecorderBusy = false
      if (!ok || !result || !result.path) {
        view.error = Model.singleLine(err || "could not prepare video recording", 160)
        view.videoRecorderOpen = false
        return
      }
      view.videoCapturePath = String(result.path)
      if (Array.isArray(result.presets) && result.presets.length > 0)
        view.videoRecordPresets = result.presets
    }, 10000)
  }

  function discardVideoCapture(path, deleteSavedFiles) {
    var saved = view.videoSavedPaths.slice()
    if (deleteSavedFiles === true) {
      if (path) view.markSourceDiscarded(path)
      if (saved.length > 0) view.deleteSavedMediaFiles(saved)
    }
    if (!path || !view.bridge) return
    view.bridge.request("videoRecordDiscard", { path: path }, null)
  }

  function finalizeAndSendVideo(path, quality, trimStartMs, trimEndMs) {
    if (!path || !view.bridge || view.videoRecorderBusy || view.sending) return
    view.error = ""
    view.videoRecorderBusy = true
    view.videoRecorderStatus = "Compressing…"
    var req = {
      path: path,
      quality: quality || "best",
      trimStartMs: Math.max(0, Math.round(Number(trimStartMs) || 0)),
      trimEndMs: Math.max(0, Math.round(Number(trimEndMs) || 0))
    }
    view.bridge.request("videoRecordFinalize", req, function(ok, result, err) {
      if (!ok || !result || !result.path) {
        view.videoRecorderBusy = false
        view.videoRecorderStatus = ""
        view.error = Model.singleLine(err || "could not compress video message", 200)
        return
      }
      var finalPath = String(result.path)
      if (result.poster) {
        var pc = Object.assign({}, view.videoPosterCache)
        pc[finalPath] = {
          poster: String(result.poster),
          durationMs: Number(result.durationMs) || 0,
          width: Number(result.width) || 0,
          height: Number(result.height) || 0
        }
        view.videoPosterCache = pc
      }
      if (view.saveRecordings) {
        var wasTrimmed = videoRecorderBar.isTrimmed
            || req.trimStartMs > 0
            || (videoRecorderBar.recordedDurationMs > 0 && req.trimEndMs > 0 && req.trimEndMs < videoRecorderBar.recordedDurationMs - 100)
        var saveFolder = view.videoSaveFolder || view.defaultSaveFolderFor("video")
        if (wasTrimmed && !view.videoTrimmedSaved) {
          var trimName = view.videoSaveFileName || ((view.videoSaveBaseName || view.defaultClipName("video")) + "-trimmed")
          view.enqueueMediaSave("video", finalPath, saveFolder, trimName, false, true)
        } else if (view.videoAutoSavedPath !== path || view.videoSaveDirty || !view.videoSavedFilename) {
          view.videoAutoSavedPath = path
          var fullName = view.videoSaveFileName || view.videoSaveBaseName || view.defaultClipName("video")
          view.enqueueMediaSave("video", finalPath, saveFolder, fullName, false, false)
        }
      }
      view.videoRecorderStatus = "Sending…"
      var params = Model.sendParams(view.conversationKey, composer.text, [finalPath], view.quote)
      if (!params) {
        view.videoRecorderBusy = false
        view.videoRecorderStatus = ""
        return
      }
      view.sending = view.bridge.request("send", params, function(ok2, res2, err2) {
        view.sending = false
        view.videoRecorderBusy = false
        view.videoRecorderStatus = ""
        if (ok2 && res2 && res2.status !== "failed") {
          composer.text = ""
          delete view.drafts[view.conversationKey]
          view.quote = null
          view.videoRecorderOpen = false
          view.videoCapturePath = ""
          view.stickToBottom = true
          view.markRead(true)
          view.reload()
        } else {
          view.error = ok2 ? "Signal could not deliver that video message" : Model.singleLine(err2 || "send failed", 160)
          view.reload()
        }
      }, 120000)
      if (!view.sending) {
        view.videoRecorderBusy = false
        view.videoRecorderStatus = ""
        view.error = "the Signal bridge is offline"
      }
    }, 185000)
  }

  function _deliverVoicePath(sendPath) {
    var params = Model.sendParams(view.conversationKey, composer.text, [sendPath], view.quote, true)
    if (!params) return
    view.error = ""
    view.sending = view.bridge.request("send", params, function(ok, result, err) {
      view.sending = false
      if (ok && result && result.status !== "failed") {
        composer.text = ""
        delete view.drafts[view.conversationKey]
        view.quote = null
        view.voiceRecorderOpen = false
        view.draftVoicePath = ""
        view.draftVoiceDurationMs = 0
        view.draftVoiceSizeBytes = 0
        view.resetVoiceSaveState(false)
        view.stickToBottom = true
        view.markRead(true)
        view.reload()
      } else {
        view.error = ok ? "Signal could not deliver that voice message" : Model.singleLine(err || "send failed", 160)
        view.reload()
      }
    }, 120000)
    if (!view.sending) view.error = "the Signal bridge is offline"
  }

  function sendVoiceDraft(trimStartMs, trimEndMs, isTrimmed) {
    if (!view.draftVoicePath || view.sending || view.voiceBusy || !view.bridge) return
    var path = view.draftVoicePath
    if (view.activeAudioKey === "draft:" + path) view.stopAudio()
    var trimmed = isTrimmed === true
    if (trimmed) {
      view.error = ""
      view.voiceBusy = true
      view.bridge.request("audioTrim", {
        path: path,
        trimStartMs: Math.max(0, Math.round(Number(trimStartMs) || 0)),
        trimEndMs: Math.max(0, Math.round(Number(trimEndMs) || 0))
      }, function(ok, result, err) {
        view.voiceBusy = false
        if (!ok || !result || !result.path) {
          view.error = Model.singleLine(err || "could not trim voice message", 160)
          return
        }
        var trimmedPath = String(result.path)
        if (view.saveRecordings && !view.voiceTrimmedSaved) {
          var saveFolder = view.voiceSaveFolder || view.defaultSaveFolderFor("audio")
          var trimName = view.voiceSaveFileName || ((view.voiceSaveBaseName || view.defaultClipName("voice")) + "-trimmed")
          view.enqueueMediaSave("audio", trimmedPath, saveFolder, trimName, false, true)
        }
        view._deliverVoicePath(trimmedPath)
      }, 65000)
      return
    }
    if (view.saveRecordings && (view.voiceSaveDirty || !view.voiceSavedFilename)) {
      var folder = view.voiceSaveFolder || view.defaultSaveFolderFor("audio")
      var fname = view.voiceSaveFileName || view.voiceSaveBaseName || view.defaultClipName("voice")
      view.enqueueMediaSave("audio", path, folder, fname, false, false)
    }
    view._deliverVoicePath(path)
  }

  function callFailed(err, fallback) {
    view.error = Model.singleLine(err || fallback, 200)
  }
  function startCall() {
    if (!view.canCall || !view.bridge) return
    if (view.callLive) { view.notice = "you are already in a call"; noticeTimer.restart(); return }
    if (!view.callsAvailable) { view.callFailed("Calls are not available: " + (view.callsReason || "the bridge did not say why"), ""); return }
    view.error = ""
    view.bridge.request("callStart", { conversation: view.conversationKey }, function(ok, result, err) {
      if (!ok) view.callFailed(err, "could not start the call")
    }, 60000)
  }
  function callOp(op, extra) {
    if (!view.activeCall || !view.bridge) return
    var params = { call: String(view.activeCall.id) }
    for (var k in (extra || {})) params[k] = extra[k]
    view.bridge.request(op, params, function(ok, result, err) {
      if (!ok) view.callFailed(err, "that did not work")
    }, 45000)
  }
  function fetchCallDevices() {
    if (!view.bridge) return
    view.bridge.request("callDevices", {}, function(ok, result) { if (ok && result) view.callDevices = result })
  }
  function pickCallDevice(kind, name) {
    if (!view.bridge) return
    view.bridge.request("callSetDevice", { kind: kind, name: name }, function(ok, result, err) {
      if (ok && result) view.callDevices = result
      else view.callFailed(err, "could not switch the device")
    })
  }

  // The running counters ("last in T+00:03:12") move once a second.
  Timer {
    interval: 1000
    repeat: true
    running: (view.teleOn || view.activeCall !== null) && view.active
    onTriggered: view.now = Date.now()
  }

  // One status request: the bridge's uptime and version, and how long it took to answer.
  function probeLink() {
    if (!view.bridge || !view.connected) { view.rttMs = -1; return }
    var asked = Date.now()
    view.bridge.request("status", {}, function(ok, status) {
      if (!ok) { view.rttMs = -1; return }
      var took = Date.now() - asked
      view.rttMs = took
      view.rttSamples = Telemetry.pushSample(view.rttSamples, took, 24)
      if (status && typeof status.uptime === "number") view.bridgeUpSince = Date.now() - Math.max(0, status.uptime) * 1000
      if (status && typeof status.version === "string" && !view.bridgeVersion) view.bridgeVersion = Model.singleLine(status.version, 20)
    }, 10000)
  }
  Timer {
    interval: 15000
    repeat: true
    triggeredOnStart: true
    running: view.teleOn && view.active && view.connected
    onTriggered: view.probeLink()
  }

  // What the channel is: the contact's key and how far it is trusted, or the
  // size of the group. Asked once per conversation, never per message.
  function fetchChannel() {
    var key = view.conversationKey
    view.trust = Telemetry.trustSummary([], 0)
    view.members = 0
    if (!view.teleOn || !view.bridge || !view.connected || !view.linked || view.noteToSelf) return
    if (view.isGroup) {
      view.bridge.request("groupInfo", { conversation: key }, function(ok, info) {
        if (ok && key === view.conversationKey && info && Array.isArray(info.members)) view.members = info.members.length
      })
    } else {
      view.bridge.request("identities", { conversation: key }, function(ok, rows) {
        if (ok && key === view.conversationKey) view.trust = Telemetry.trustSummary(rows, Date.now())
      }, 20000)
    }
  }
  // Switched on while a conversation is open: fill it in, with the longer history the figures use.
  property bool switching: false         // load() is running: it fetches all of this itself
  onTeleOnChanged: if (view.teleOn && !view.switching) { view.now = Date.now(); view.fetchChannel(); view.reload() }

  property var siblings: []              // every tab of the chat window: [{key, name, unread}]

  // Esc peels one layer at a time: recording → video → help → pickers → menus and confirmations →
  // text selection → message actions → quote → the window.
  function handleEscape() {
    if (view.videoRecorderOpen) { videoRecorderBar.cancelAll(); composer.forceActiveFocus(); return true }
    if (view.voiceRecording) { view.cancelVoiceRecord(); composer.forceActiveFocus(); return true }
    if (view.voiceRecorderOpen || view.draftVoicePath.length > 0) { view.closeVoiceRecorder(); composer.forceActiveFocus(); return true }
    if (view.activeVideoKey.length > 0) { view.activeVideoKey = ""; composer.forceActiveFocus(); return true }
    if (view.helpOpen) { view.helpOpen = false; composer.forceActiveFocus(); return true }
    if (view.emojiPickerOpen) { view.closeEmojiPicker(); return true }
    if (view.pickerOpen) { view.pickerOpen = false; composer.forceActiveFocus(); return true }
    if (view.chatMenuOpen) { view.chatMenuOpen = false; view.confirmDeleteChat = false; composer.forceActiveFocus(); return true }
    if (view.confirmDeleteTs) { view.confirmDeleteTs = 0; composer.forceActiveFocus(); return true }
    if (view.selectionTs) { view.selectionTs = 0; composer.forceActiveFocus(); return true }
    if (view.emojiRowOpen || view.selectedTs) { view.emojiRowOpen = false; view.selectedTs = 0; return true }
    if (view.quote) { view.quote = null; return true }
    view.requestClose()
    return true
  }

  function cycleWindow(delta) {
    var tabs = Array.isArray(view.siblings) ? view.siblings : []
    if (tabs.length < 2) return
    var idx = -1
    for (var i = 0; i < tabs.length; i++) if (tabs[i].key === view.conversationKey) idx = i
    var next = tabs[(idx + delta + tabs.length) % tabs.length]
    if (next) view.requestRaise(next.key)
  }

  property bool helpOpen: false
  readonly property var legendKeys: [
    { key: "Enter", does: "send" }, { key: "Shift+Enter", does: "new line" }, { key: "Ctrl+V", does: "paste" },
    { key: "Ctrl+O", does: "attach" }, { key: "Esc", does: "close" }
  ]
  readonly property var helpSections: [
    { title: "Messages", rows: [
      { key: "click", does: "Reply · React · Copy · Delete" }, { key: "right-click", does: "react" }, { key: "middle-click", does: "reply to it" },
      { key: "drag", does: "select text; Ctrl+C or right-click copies" }, { key: "click picture", does: "open it larger" } ] },
    { title: "Writing", rows: [
      { key: "Enter", does: "send" }, { key: "Shift+Enter", does: "new line" }, { key: ":smile:  :D", does: "become emoji after a space" },
      { key: "Ctrl+V", does: "paste text, a picture, or copied files" }, { key: "Ctrl+O", does: "attachment picker" },
      { key: "Ctrl+Shift+V", does: "record or stop a voice message" },
      { key: "Ctrl+Shift+R", does: "record a video message" } ] },
    { title: "Window", rows: [
      { key: "Ctrl+Tab", does: "next chat (Shift: previous)" }, { key: "Esc", does: "close one layer, then the chat" },
      { key: "Ctrl+,", does: "settings" },
      { key: "Ctrl+T", does: "telemetry on or off" },
      { key: "Ctrl+Shift+C", does: "call this person" }, { key: "Ctrl+Shift+A", does: "answer a ringing call" },
      { key: "Ctrl+Shift+H", does: "hang up or decline" }, { key: "Ctrl+Shift+M", does: "mute your microphone" },
      { key: "Super+Alt+S", does: "park the chat window in the scratchpad" }, { key: "Super+Ctrl+G", does: "new conversation" },
      { key: "Super+Shift+G", does: "the terminal client" } ] }
  ]

  property int rowCount: 0
  property real freshTs: 0               // the message that just arrived: its row lights up once
  Timer { id: freshTimer; interval: 1200; onTriggered: view.freshTs = 0 }
  property bool threadReady: false       // the first history of this conversation has been laid out
  property bool animateAdds: false       // new rows fade in; a whole thread loading does not
  ListModel { id: threadModel }

  // Sync the list in place: untouched rows keep their delegates, so a send
  // or an incoming message does not rebuild (and flicker) the whole thread.
  function applyThread(rows) {
    var wanted = {}
    for (var i = 0; i < rows.length; i++) wanted[rows[i].ts + ":" + (rows[i].outgoing ? 1 : 0)] = true
    for (var j = threadModel.count - 1; j >= 0; j--) {
      var cur = threadModel.get(j)
      if (!wanted[cur.ts + ":" + (cur.outgoing ? 1 : 0)]) threadModel.remove(j)
    }
    // Only a message or two arriving in a thread already on screen is animated.
    view.animateAdds = view.threadReady && threadModel.count > 0 && rows.length - threadModel.count <= 3
    for (var k = 0; k < rows.length; k++) {
      var row = rows[k]
      if (k < threadModel.count) {
        var have = threadModel.get(k)
        if (Number(have.ts) === Number(row.ts) && !!have.outgoing === !!row.outgoing) {
          if (have.body !== row.body || have.status !== row.status || have.reactions !== row.reactions || have.reactionsJson !== row.reactionsJson || have.edited !== row.edited
              || have.deleted !== row.deleted || have.image !== row.image || have.filesText !== row.filesText || have.quote !== row.quote
              || have.audio !== row.audio || have.audioName !== row.audioName || have.audioVoiceNote !== row.audioVoiceNote || have.audioSize !== row.audioSize
              || have.video !== row.video || have.videoName !== row.videoName || have.videoW !== row.videoW || have.videoH !== row.videoH || have.videoSize !== row.videoSize
              || have.newDay !== row.newDay || have.firstOfRun !== row.firstOfRun || have.who !== row.who
              || have.tick !== row.tick || have.expiresIn !== row.expiresIn
              || have.previewUrl !== row.previewUrl || have.previewTitle !== row.previewTitle
              || have.previewText !== row.previewText || have.previewHost !== row.previewHost
              || have.previewImage !== row.previewImage) threadModel.set(k, row)
          continue
        }
      }
      threadModel.insert(k, row)
      if (view.animateAdds) { view.freshTs = row.ts; freshTimer.restart() }
    }
    while (threadModel.count > rows.length) threadModel.remove(threadModel.count - 1)
    view.rowCount = rows.length
    view.animateAdds = false
  }
  property var quote: null               // {ts, author, text, who}
  property var attachments: []           // absolute paths
  property bool sending: false
  property string error: ""
  property real selectedTs: 0            // message with the action row open (Signal timestamps overflow a QML int)
  property bool emojiRowOpen: false
  property bool emojiPickerOpen: false
  property var emojiTarget: null         // message row the full emoji picker will react to
  property string emojiCategory: "all"
  property string emojiFilter: ""
  property int emojiIndex: 0
  property string emojiHoverLabel: ""
  readonly property var quickEmojis: ["👍", "❤️", "😂", "😮", "😢", "🙏", "🔥", "🎉"]
  readonly property var emojiTabs: [{ id: "all", label: "All emoji", icon: "All" }].concat(Emoji.CATEGORIES)
  readonly property var emojiVisible: Emoji.filterEmoji(view.emojiFilter, view.emojiCategory)

  function openEmojiPicker(row) {
    if (!row || row.deleted) return
    view.helpOpen = false
    view.pickerOpen = false
    view.emojiTarget = row
    view.emojiCategory = "all"
    view.emojiFilter = ""
    view.emojiIndex = 0
    view.emojiHoverLabel = ""
    emojiFilterField.text = ""
    view.emojiPickerOpen = true
    Qt.callLater(function() { emojiFilterField.forceActiveFocus() })
  }

  function closeEmojiPicker() {
    view.emojiPickerOpen = false
    view.emojiTarget = null
    view.emojiHoverLabel = ""
    composer.forceActiveFocus()
  }

  function emojiMove(delta) {
    var n = view.emojiVisible.length
    if (n === 0) return
    view.emojiIndex = Math.max(0, Math.min(n - 1, view.emojiIndex + delta))
    emojiGrid.positionViewAtIndex(view.emojiIndex, GridView.Contain)
  }

  function emojiChoose() {
    var items = view.emojiVisible
    if (items.length && view.emojiTarget) {
      var pick = items[Math.max(0, Math.min(items.length - 1, view.emojiIndex))]
      view.react(view.emojiTarget, pick.glyph)
    }
  }

  implicitWidth: Style.space(640)
  implicitHeight: Style.space(560)

  // What was being written in each conversation, so switching tabs neither
  // loses a half-typed reply nor carries it into another chat.
  property var drafts: ({})
  property alias draft: composer.text

  function load(key, name) {
    view.stopAllMedia()
    if (view.voiceRecording && view.conversationKey !== key) view.cancelVoiceRecord()
    if (view.draftVoicePath.length > 0 && view.conversationKey !== key) view.discardVoiceDraft()
    if (view.videoRecorderOpen && view.conversationKey !== key) videoRecorderBar.cancelAll()
    if (view.conversationKey && view.conversationKey !== key) {
      if (composer.text.length > 0) view.drafts[view.conversationKey] = composer.text
      else delete view.drafts[view.conversationKey]
      composer.text = view.drafts[key] || ""
      composer.cursorPosition = composer.text.length
    }
    view.stickToBottom = true
    view.switching = true
    view.conversationKey = key
    view.switching = false
    view.conversationName = Model.singleLine(name || key.split(":").slice(1).join(":"), 80)
    view.threadReady = false
    threadModel.clear()
    view.rowCount = 0
    view.quote = null
    view.attachments = []
    view.error = ""
    view.notice = ""
    view.typingName = ""
    view.selectedTs = 0
    view.selectionTs = 0
    view.confirmDeleteTs = 0
    view.confirmDeleteChat = false
    view.chatMenuOpen = false
    view.emojiRowOpen = false
    view.emojiPickerOpen = false
    view.emojiTarget = null
    view.emojiFilter = ""
    view.emojiHoverLabel = ""
    view.pickerOpen = false
    view.reloadPending = false
    view.expiration = 0
    view.stats = Telemetry.emptyStats()
    view.freshTs = 0
    view.now = Date.now()
    view.fetch()
    view.fetchTimer()
    view.fetchChannel()
    view.markRead()
    Qt.callLater(function() { composer.forceActiveFocus() })
  }

  // Disappearing messages: the conversation's timer in seconds, 0 = off. It is
  // shown in the header and set from the header's menu.
  property int expiration: 0
  property bool settingTimer: false
  function fetchTimer() {
    var key = view.conversationKey
    if (!key || !view.bridge) return
    view.bridge.request("conversations", { includeArchived: true }, function(ok, rows) {
      if (ok && key === view.conversationKey) view.expiration = Model.timerOf(rows, key)
    })
  }
  function setTimer(seconds) {
    var key = view.conversationKey
    if (!key || view.settingTimer || seconds === view.expiration) return
    view.settingTimer = true
    view.bridge.request("setExpiration", { conversation: key, seconds: seconds }, function(ok, result, err) {
      view.settingTimer = false
      if (key !== view.conversationKey) return
      if (ok) {
        view.expiration = result && typeof result.expiration === "number" ? result.expiration : seconds
        view.notice = view.expiration > 0 ? "messages now disappear after " + Model.timerLabel(view.expiration) : "disappearing messages are off"
        noticeTimer.restart()
      } else {
        view.error = Model.singleLine(err || "could not change the timer", 160)
      }
    })
  }

  // Whether anyone can be looking at this view. The chat window sets it to
  // "this window has the focus": a window parked in the scratchpad or sitting
  // on another workspace must not mark what arrives as read, or the bar never
  // counts it and no popup announces it.
  property bool seen: true
  onSeenChanged: if (view.seen) view.markRead()

  // `certain`: the person just did something here (sent a message), so they
  // have seen the thread whatever the window manager says about focus.
  function markRead(certain) {
    if (view.conversationKey && view.bridge && (view.seen || certain === true))
      view.bridge.request("markRead", { conversation: view.conversationKey }, null)
  }

  property real savedY: 0
  property bool pinning: false
  property bool userScrolling: false

  function markUserScrolling() {
    view.userScrolling = true
    userScrollTimer.restart()
  }
  Timer { id: userScrollTimer; interval: 250; onTriggered: view.userScrolling = false }

  // Scroll to the end by setting contentY. Asking the ListView to position
  // itself at the end makes it re-lay out from the end and drop its visible
  // delegates for a few frames, which showed as a blank flash on every send.
  function scrollToEnd() {
    view.pinning = true
    list.contentY = view.clampY(list, list.originY + list.contentHeight - list.height)
    view.pinning = false
  }

  function pinToBottom() {
    view.scrollToEnd()
    view.stickToBottom = true
    settle.restart()          // rows may still be measuring: pin once more when they are done
  }
  Timer { id: settle; interval: 120; onTriggered: if (view.stickToBottom && !view.userScrolling) view.scrollToEnd() }

  property bool fetching: false
  property bool reloadPending: false

  // One history request at a time. A second one asked for while the first is
  // out waits for it, and a burst of events (a read receipt for every message
  // in a thread) becomes one request, not one each.
  function fetch() {
    if (!view.conversationKey) return
    if (view.fetching) { view.reloadPending = true; return }
    var key = view.conversationKey
    view.savedY = list.contentY
    // The thread draws the newest 60; with telemetry on, the figures look further back.
    var wantStats = view.teleOn
    view.fetching = view.bridge.request("history", { conversation: key, limit: wantStats ? 240 : 60 }, function(ok, rows, err) {
      view.fetching = false
      if (key === view.conversationKey) {
        if (ok && Array.isArray(rows)) {
          if (wantStats) { view.now = Date.now(); view.stats = Telemetry.threadStats(rows, view.now) }
          view.applyThread(Model.threadRows(rows, 60, view.account))
          var y = view.savedY
          Qt.callLater(function() {
            if (view.stickToBottom) view.pinToBottom(); else list.contentY = view.clampY(list, y)
            view.threadReady = true
          })
        } else if (!ok && view.connected) {
          view.error = Model.singleLine(err, 160)
        }
      }
      if (view.reloadPending) { view.reloadPending = false; view.fetch() }
    })
  }

  function reload() { coalesce.restart() }
  Timer { id: coalesce; interval: 40; onTriggered: view.fetch() }

  // The bridge came (back) up while this conversation is on screen.
  onConnectedChanged: {
    if (view.connected && view.conversationKey) { view.reload(); view.fetchChannel() }
    if (!view.connected) view.rttMs = -1
  }

  // Service.qml feeds bridge events here; anything about this conversation refreshes the thread.
  function onEvent(name, data) {
    if (name === "micMeterLevel") {
      if (!view.videoRecorderOpen || !data) return
      var ml = Number(data.level) || 0
      view.videoMicLevels = Calls.pushLevel(view.videoMicLevels, ml, 48)
      view.videoMicCurrentLevel = ml
      if (ml > view.videoMicPeakLevel) view.videoMicPeakLevel = ml
      return
    }
    if (name === "voiceRecordLevel") {
      if (!view.voiceRecording || !data || (view.voiceRecId && data.id !== view.voiceRecId)) return
      var lvl = Number(data.level) || 0
      view.voiceRecLevels = Calls.pushLevel(view.voiceRecLevels, lvl, 48)
      view.voiceRecCurrentLevel = lvl
      if (lvl > view.voiceRecPeakLevel) view.voiceRecPeakLevel = lvl
      view.applyVoiceTelemetry(data)
      return
    }
    if (name === "voiceRecord") {
      if (data && data.recording === false && view.voiceRecording) {
        view.voiceRecording = false
        view.voiceRecPaused = false
        view.voiceRecId = ""
        view.voiceRecLevels = []
      } else if (data && data.recording === true && view.voiceRecording) {
        view.applyVoiceTelemetry(data)
      }
      return
    }
    if (!data || data.conversation !== view.conversationKey) return
    if (name === "typing") {
      view.typingName = data.typing ? Model.singleLine(data.senderName || "", 40) : ""
      if (view.typingName) typingTimeout.restart()
      return
    }
    if (name === "conversationRemoved") { view.requestClose(); return }
    // The timer was changed here, in the terminal client, on the phone or by the other person.
    if (name === "conversation") {
      if (typeof data.expiration === "number") view.expiration = Math.max(0, Math.floor(data.expiration))
      return
    }
    // The message someone was typing has arrived: Signal sends no separate "stopped".
    if (name === "message" && data.outgoing !== true) view.typingName = ""
    if (name === "message" || name === "sent" || name === "edited" || name === "deleted" || name === "removed"
        || name === "reaction" || name === "receipt") {
      view.reload()
      if (name === "message") view.markRead()
    }
  }

  // Signal clients stop showing "typing" after 15 s without a refresh.
  Timer { id: typingTimeout; interval: 15000; onTriggered: view.typingName = "" }

  function send() {
    if (view.draftVoicePath.length > 0 && view.attachments.length === 0) {
      view.sendVoiceDraft(voiceRecorderBar.trimStartMs, voiceRecorderBar.effectiveTrimEndMs, voiceRecorderBar.isTrimmed)
      return
    }
    var params = Model.sendParams(view.conversationKey, composer.text, view.attachments, view.quote)
    if (!params || view.sending) return
    view.error = ""
    view.sending = view.bridge.request("send", params, function(ok, result, err) {
      view.sending = false
      if (ok && result && result.status !== "failed") {
        composer.text = ""
        delete view.drafts[view.conversationKey]
        view.quote = null
        view.attachments = []
        view.stickToBottom = true
        view.markRead(true)
        view.reload()
      } else {
        view.error = ok ? "Signal could not deliver that message" : Model.singleLine(err || "send failed", 160)
        view.reload()
      }
    }, 120000)
    if (!view.sending) view.error = "the Signal bridge is offline"
  }

  // Run one action against the bridge; say `done` when it worked, the bridge's reason when not.
  function act(op, params, done) {
    view.error = ""
    view.bridge.request(op, params, function(ok, result, err) {
      if (ok) { if (done) { view.notice = done; noticeTimer.restart() } }
      else view.error = Model.singleLine(err || "that did not work", 160)
      view.reload()
    }, 70000)
  }

  function react(row, emojiText, remove) {
    if (!row) return
    var author = row.outgoing ? ("number:" + view.account) : row.sender
    var params = Model.reactParams(view.conversationKey, row.ts, author, emojiText, remove === true)
    if (!params) { view.error = "cannot react to that message"; return }
    view.act("react", params, "")
    view.emojiRowOpen = false
    view.emojiPickerOpen = false
    view.emojiTarget = null
    view.emojiHoverLabel = ""
    view.selectedTs = 0
  }

  property real confirmDeleteTs: 0       // the message whose Delete was clicked: the row asks before it does anything
  property bool confirmDeleteChat: false // the same for the whole conversation
  property bool chatMenuOpen: false      // the header's menu

  // Deleting. "For me" is local and sends nothing: the message stays on your
  // phone and for whoever sent it. "For everyone" is Signal's remote delete and
  // only works on your own messages.
  function deleteMessage(row, everyone) {
    var req = Model.deleteRequest(view.conversationKey, row.ts, everyone === true, row.outgoing ? "" : row.sender)
    if (!req) { view.error = "cannot delete that message"; return }
    view.act(req.op, req.params, everyone ? "deleted for everyone" : "deleted here")
    view.confirmDeleteTs = 0
    view.selectedTs = 0
  }

  // Why this message cannot be deleted for everyone, or "" when it can; the
  // bridge refuses the same cases (see deleteForEveryoneRefusal in Model.js).
  function everyoneRefusal(row) {
    return Model.deleteForEveryoneRefusal(row, Date.now(), view.noteToSelf)
  }

  function deleteChat() {
    if (!Model.isConversationKey(view.conversationKey)) return
    view.confirmDeleteChat = false
    view.chatMenuOpen = false
    // The bridge announces the removal as an event, which closes this view.
    view.bridge.request("deleteConversation", { conversation: view.conversationKey }, function(ok, result, err) {
      if (!ok) view.error = Model.singleLine(err || "could not delete the conversation", 160)
    })
  }

  // ---- clipboard
  property real selectionTs: 0           // the message whose text is selected; starting a selection elsewhere clears it
  property string notice: ""

  function copyText(t) {
    if (!t) return
    // A selection in a message shown as rich text (one with a link) has its
    // line breaks as Unicode separators; copy them as newlines.
    t = String(t).replace(/[\u2028\u2029]/g, "\n")
    view.execArgv(["wl-copy", "--", t])
    view.notice = t.indexOf("\n") >= 0 ? "copied " + t.split("\n").length + " lines" : "copied"
    noticeTimer.restart()
  }
  Timer { id: noticeTimer; interval: 2500; onTriggered: view.notice = "" }

  function addAttachments(paths) {
    var added = []
    var list = view.attachments.slice()
    for (var i = 0; i < paths.length; i++) {
      var p = String(paths[i])
      if (p.charAt(0) !== "/" || list.indexOf(p) >= 0 || list.length >= 8) continue
      list.push(p)
      added.push(p)
    }
    if (added.length === 0) return 0
    view.attachments = list
    view.notice = added.length === 1 ? "attached " + added[0].split("/").pop() : "attached " + added.length + " files"
    noticeTimer.restart()
    return added.length
  }

  function quoteRow(row) {
    view.quote = { ts: row.ts, author: row.outgoing ? ("number:" + view.account) : row.sender, text: row.body, who: row.who }
    view.selectedTs = 0
    composer.forceActiveFocus()
  }

  // ---- attachment picker (thumbnails)
  property bool pickerOpen: false
  property string pickerDir: ""
  property string pickerParent: ""
  property var pickerRows: []
  property string pickerFilter: ""
  property int pickerIndex: 0
  readonly property string home: Quickshell.env("HOME") || ""

  function pickerMove(delta) {
    var n = view.pickerVisible.length
    if (n === 0) return
    view.pickerIndex = Math.max(0, Math.min(n - 1, view.pickerIndex + delta))
    if (view.thumbnails) grid.positionViewAtIndex(view.pickerIndex, GridView.Contain)
    else plainList.positionViewAtIndex(view.pickerIndex, ListView.Contain)
  }

  function pickerChoose() {
    var rows = view.pickerVisible
    if (rows.length) view.chooseRow(rows[Math.max(0, Math.min(rows.length - 1, view.pickerIndex))])
  }
  readonly property var quickDirs: ["Pictures", "Screenshots", "Downloads", "Documents", "Desktop"]

  function pickAttachment() {
    view.helpOpen = false
    view.emojiPickerOpen = false
    view.emojiTarget = null
    view.pickerOpen = true
    view.pickerFilter = ""
    view.pickerIndex = 0
    view.listDir(view.pickerDir || (view.home + "/Pictures"))
    Qt.callLater(function() { pickerFilterField.forceActiveFocus() })
  }

  function listDir(dir) {
    view.pickerIndex = 0
    lsProc.run([view.cliPath, "ls-files", "--", dir])
  }

  function chooseRow(row) {
    if (row.isDir) { view.listDir(row.path); return }
    view.addAttachments([row.path])
    view.pickerOpen = false
    composer.forceActiveFocus()
  }

  readonly property var pickerVisible: {
    var q = Model.singleLine(view.pickerFilter, 80).toLowerCase()
    var rows = Array.isArray(view.pickerRows) ? view.pickerRows : []
    return q ? rows.filter(function(r) { return r.name.toLowerCase().indexOf(q) >= 0 }) : rows
  }

  // At most 500 rows of JSON; a ceiling and a deadline all the same (BoundedProcess.qml).
  BoundedProcess {
    id: lsProc
    maxChars: 2 * 1024 * 1024
    timeoutMs: 10000
    onFinished: function(ok, text) {
      if (!ok) { view.pickerRows = []; return }
      var obj = null
      try { obj = JSON.parse(text) } catch (e) { obj = null }
      if (!obj || !Array.isArray(obj.rows)) { view.pickerRows = []; return }
      view.pickerDir = String(obj.dir || "")
      view.pickerParent = String(obj.parent || "")
      view.pickerRows = obj.rows.filter(function(r) { return r && typeof r.path === "string" && r.path.charAt(0) === "/" })
    }
  }

  function fileGlyph(kind, isDir) {
    if (isDir) return "󰉋"
    return kind === "image" ? "󰋩" : kind === "video" ? "󰕧" : kind === "audio" ? "󰎈" : kind === "doc" ? "󰈙" : "󰈔"
  }

  ColumnLayout {
    anchors.fill: parent
    spacing: Style.space(10)

    // Header: who this is, how the channel is doing, and the window's own actions.
    RowLayout {
      Layout.fillWidth: true
      spacing: Style.space(12)

      // The contact's mark, held in a reticle that turns red when the link is down.
      Item {
        implicitWidth: Style.space(40)
        implicitHeight: Style.space(40)
        Avatar {
          anchors.centerIn: parent
          name: view.conversationName
          size: Style.space(30)
          foreground: view.fg
          ticks: false
        }
        HudFrame {
          anchors.fill: parent
          arm: Style.space(9)
          color: view.alarm ? Commons.Color.urgent : Commons.Color.accent
        }
      }
      ColumnLayout {
        Layout.fillWidth: true
        spacing: Style.space(3)
        Text {
          Layout.fillWidth: true
          text: view.noteToSelf ? "Note to Self" : view.conversationName
          textFormat: Text.PlainText
          elide: Text.ElideRight
          color: view.fg
          font.family: Style.font.family
          font.pixelSize: Style.font.title
          font.bold: true
          font.capitalization: Font.AllUppercase
          font.letterSpacing: Math.max(0.5, Style.font.title * 0.08)
        }
        RowLayout {
          Layout.fillWidth: true
          spacing: Style.space(7)
          Rectangle {
            implicitWidth: Math.max(5, Style.space(7)); implicitHeight: implicitWidth
            radius: Math.min(Style.cornerRadius, implicitWidth / 2)
            color: view.alarm ? Commons.Color.urgent : Commons.Color.accent
            Behavior on color { ColorAnimation { duration: view.ms(120) } }
          }
          HudLabel {
            objectName: "channelState"
            Layout.fillWidth: true
            text: !view.connected ? "Bridge offline" : !view.linked ? "No account linked"
                  : view.typingName.length > 0 ? (view.isGroup ? view.typingName + " is typing…" : "typing…")
                  : view.expiration > 0 ? "Secure channel · End-to-end encrypted · messages disappear after " + Model.timerLabel(view.expiration)
                  : "Secure channel · End-to-end encrypted"
            elide: Text.ElideRight
            foreground: view.alarm ? Commons.Color.urgent : view.typingName.length > 0 ? Commons.Color.accent : view.fg
            strength: view.alarm || view.typingName.length > 0 ? 1 : 0.55
          }
        }
      }
      Button {
        objectName: "callButton"
        iconText: "\u{F03F2}"
        visible: view.canCall
        selected: view.callLive
        opacity: view.callsAvailable ? 1 : 0.5
        tooltipText: view.callLive ? "You are in a call"
                   : view.callsAvailable ? "Voice call (Ctrl+Shift+C)"
                   : "Calls are not available: " + (view.callsReason || "the bridge is not connected")
        onClicked: view.startCall()
      }
      Button {
        objectName: "telemetryToggle"
        iconText: "\u{F0430}"
        tooltipText: !view.telemetry ? "Show telemetry (Ctrl+T)"
                     : view.teleHiddenBySize ? "Telemetry hidden while window is compact (Ctrl+T)"
                     : "Hide telemetry (Ctrl+T)"
        visible: view.conversationKey.length > 0
        selected: view.telemetry && !view.teleHiddenBySize
        onClicked: view.toggleTelemetry()
      }
      Button {
        iconText: "󰇘"
        tooltipText: "Conversation: disappearing messages, delete chat"
        visible: view.conversationKey.length > 0
        selected: view.chatMenuOpen
        onClicked: { view.chatMenuOpen = !view.chatMenuOpen; view.confirmDeleteChat = false }
      }
      Button {
        objectName: "settingsButton"
        iconText: "󰒓"
        tooltipText: "Settings (Ctrl+,)"
        onClicked: view.requestSettings()
      }
      Button { iconText: "󰆍"; tooltipText: "Open in the terminal client"; onClicked: view.requestTerminal() }
      Button { visible: !view.detached; iconText: "󰏌"; tooltipText: "Move to the chat window"; onClicked: view.requestDetach() }
      Button { iconText: "󰅖"; tooltipText: view.detached ? "Close this chat" : "Close"; onClicked: view.requestClose() }
    }

    // A lit rule under the header. A spark runs along it when a message
    // arrives or a conversation finishes loading; otherwise it is still.
    HudRule {
      id: headRule
      Layout.fillWidth: true
      foreground: view.fg
      pulseMs: view.ms(620)
    }

    // A narrow window has no room for the rail: the same readings as a row of chips.
    Loader {
      Layout.fillWidth: true
      active: view.stripShown
      visible: active
      sourceComponent: TelemetryStrip { hud: view }
    }

    // The conversation's own actions, behind the menu button so none of them is one stray click away.
    Item {
      id: chatMenu
      readonly property real shown: view.chatMenuOpen ? 1 : 0
      property real reveal: shown
      Behavior on reveal { NumberAnimation { duration: view.ms(140); easing.type: Easing.OutCubic } }
      Layout.fillWidth: true
      Layout.preferredHeight: chatMenuBody.implicitHeight * reveal
      visible: reveal > 0.01
      opacity: reveal
      clip: true
      ColumnLayout {
        id: chatMenuBody
        width: parent.width
        spacing: Style.space(8)
        // Disappearing messages: one click on a duration sets it for everyone in the chat.
        RowLayout {
          Layout.fillWidth: true
          spacing: Style.space(4)
          Text {
            text: "Disappearing messages"
            textFormat: Text.PlainText
            color: view.fg
            font.family: Style.font.family
            font.pixelSize: Style.font.body
            rightPadding: Style.space(8)
          }
          Repeater {
            model: Model.TIMERS
            delegate: Button {
              required property var modelData
              objectName: "timer-" + modelData.seconds
              text: modelData.label
              bordered: true
              selected: view.expiration === modelData.seconds
              enabled: !view.settingTimer && view.linked
              tooltipText: modelData.seconds === 0 ? "Keep messages" : "New messages disappear " + modelData.label + " after they are seen"
              onClicked: view.setTimer(modelData.seconds)
            }
          }
          // A timer set elsewhere to a duration that is not one of the buttons.
          Text {
            visible: view.expiration > 0 && !Model.TIMERS.some(function(t) { return t.seconds === view.expiration })
            text: "now " + Model.timerLabel(view.expiration)
            textFormat: Text.PlainText
            color: view.dim
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            leftPadding: Style.space(6)
          }
          Item { Layout.fillWidth: true }
        }
        RowLayout {
          id: chatMenuRow
          Layout.fillWidth: true
          spacing: Style.space(8)
          Button {
            bordered: true
            text: "Delete chat on this computer"
            visible: !view.confirmDeleteChat
            onClicked: view.confirmDeleteChat = true
          }
          Text {
            visible: view.confirmDeleteChat
            text: "Delete this chat here? It stays on your phone."
            textFormat: Text.PlainText
            color: view.fg
            font.family: Style.font.family
            font.pixelSize: Style.font.body
          }
          Button { bordered: true; text: "Delete"; foreground: Commons.Color.urgent; visible: view.confirmDeleteChat; onClicked: view.deleteChat() }
          Button { bordered: true; text: "Cancel"; visible: view.confirmDeleteChat; onClicked: { view.confirmDeleteChat = false; view.chatMenuOpen = false } }
          Item { Layout.fillWidth: true }
        }
      }
    }

    // A call, while there is one (and for a few seconds after, to say how it ended).
    Loader {
      id: callLoader
      Layout.fillWidth: true
      active: view.activeCall !== null
      visible: active
      sourceComponent: CallPanel {
        call: view.activeCall
        tx: view.callTx
        rx: view.callRx
        now: view.now
        fg: view.fg
        telemetry: view.telemetry
        devices: view.callDevices
        onAccept: view.callOp("callAccept")
        onDecline: view.callOp("callReject")
        onHangup: view.callOp("callHangup")
        onMute: function(muted) { view.callOp("callMute", { muted: muted }) }
        onWantDevices: view.fetchCallDevices()
        onPickDevice: function(kind, name) { view.pickCallDevice(kind, name) }
      }
    }

    // The conversation on the left; on the right, the full height of the
    // window, the telemetry (when it is on and there is room for it).
    RowLayout {
      Layout.fillWidth: true
      Layout.fillHeight: true
      spacing: Style.space(12)

      ColumnLayout {
        Layout.fillWidth: true
        Layout.fillHeight: true
        spacing: Style.space(10)

        // Tab strip: every conversation open in this window. Click switches the
        // content in place; the close mark closes a tab; Ctrl+Tab cycles.
        Flow {
          visible: view.detached && Array.isArray(view.siblings) && view.siblings.length > 1
          Layout.fillWidth: true
          spacing: Style.space(4)
          Repeater {
            model: view.detached ? view.siblings : []
            delegate: Rectangle {
              id: tab
              required property var modelData
              required property int index
              readonly property bool current: modelData.key === view.conversationKey
              width: tabRow.implicitWidth + Style.space(20)
              height: tabRow.implicitHeight + Style.space(10)
              radius: Style.cornerRadius
              color: current ? Style.selectedFillFor(view.fg, Commons.Color.accent) : (tabHover.containsMouse ? Style.hoverFillFor(view.fg, Commons.Color.accent) : "transparent")
              Behavior on color { ColorAnimation { duration: view.ms(120) } }
              MouseArea { id: tabHover; anchors.fill: parent; hoverEnabled: true; onClicked: if (!tab.current) view.requestRaise(tab.modelData.key) }
              Rectangle {
                anchors.left: parent.left; anchors.right: parent.right; anchors.bottom: parent.bottom
                height: Math.max(1, Style.space(2))
                color: Commons.Color.accent
                opacity: tab.current ? 1 : 0
                Behavior on opacity { NumberAnimation { duration: view.ms(120) } }
              }
              Row {
                id: tabRow
                anchors.centerIn: parent
                spacing: Style.space(8)
                HudLabel {
                  anchors.verticalCenter: parent.verticalCenter
                  text: (tab.index < 9 ? "0" : "") + (tab.index + 1)
                  foreground: tab.current ? Commons.Color.accent : view.fg
                  strength: tab.current ? 1 : 0.38
                }
                Rectangle {
                  visible: tab.modelData.unread === true
                  anchors.verticalCenter: parent.verticalCenter
                  width: Style.space(6); height: width; radius: width / 2
                  color: Commons.Color.accent
                }
                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  text: Model.singleLine(tab.modelData.name || tab.modelData.key, 28)
                  textFormat: Text.PlainText
                  color: tab.current ? view.fg : (tab.modelData.unread ? view.fg : view.dim)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.bodySmall
                  font.bold: tab.modelData.unread === true
                }
                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  text: "✕"
                  textFormat: Text.PlainText
                  color: tabClose.containsMouse ? view.fg : view.faint
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  MouseArea {
                    id: tabClose
                    anchors.fill: parent; anchors.margins: -Style.space(5)
                    hoverEnabled: true
                    onClicked: view.requestCloseTab(tab.modelData.key)
                  }
                }
              }
            }
          }
        }

        // Thread
        ListView {
          id: list
          Layout.fillWidth: true
          Layout.fillHeight: true
          clip: true
          spacing: Style.space(3)
          model: threadModel
          boundsBehavior: Flickable.StopAtBounds
          cacheBuffer: Style.space(1600)     // keep delegates alive beyond the viewport, so measuring never moves the pin
          // A conversation fades in once its history is laid out, instead of
          // flashing the rows into place as they are measured.
          opacity: view.threadReady ? 1 : 0
          Behavior on opacity { NumberAnimation { duration: view.ms(140); easing.type: Easing.OutCubic } }

          // A scan line crosses the thread once as a conversation comes up.
          Rectangle {
            id: scan
            z: 12
            width: parent.width
            height: Style.space(28)
            opacity: 0
            gradient: Gradient {
              GradientStop { position: 0.0; color: Util.alpha(Commons.Color.accent, 0) }
              GradientStop { position: 0.92; color: Util.alpha(Commons.Color.accent, 0.16) }
              GradientStop { position: 1.0; color: Util.alpha(Commons.Color.accent, 0.7) }
            }
            ParallelAnimation {
              id: scanRun
              NumberAnimation { target: scan; property: "y"; from: -scan.height; to: list.height; duration: view.ms(420); easing.type: Easing.InOutQuad }
              SequentialAnimation {
                NumberAnimation { target: scan; property: "opacity"; from: 0; to: 1; duration: view.ms(80) }
                PauseAnimation { duration: view.ms(240) }
                NumberAnimation { target: scan; property: "opacity"; to: 0; duration: view.ms(100) }
              }
            }
          }
          Connections {
            target: view
            function onThreadReadyChanged() { if (view.threadReady && view.rowCount > 0 && view.ms(1) > 0) { scanRun.restart(); headRule.pulse() } }
            function onFreshTsChanged() { if (view.freshTs > 0) headRule.pulse() }
          }
          // Follow the conversation only while the user is at the bottom. The
          // pin is derived from the actual scroll position on every change, so
          // any way of scrolling up (wheel, trackpad, drag, scrollbar) releases
          // it, and nothing re-pins except a new message arriving while pinned.
          // Only movement the user caused (wheel, trackpad, drag, glide) may
          // release the pin; movement caused by rows being measured may not, and
          // while pinned the view follows every height change.
          onContentYChanged: if (view.userScrolling && !view.pinning) view.stickToBottom = (contentY >= originY + contentHeight - height - 4)
          onContentHeightChanged: if (view.stickToBottom && !view.userScrolling) view.pinToBottom()
          onCountChanged: if (view.stickToBottom) view.pinToBottom()
          // The picker and the shortcut list take room from the thread: keep the newest message in view.
          onHeightChanged: if (view.stickToBottom && !view.userScrolling) view.pinToBottom()
          onDragStarted: view.markUserScrolling()
          onMovementStarted: view.markUserScrolling()

          add: Transition {
            enabled: view.animateAdds
            NumberAnimation { property: "opacity"; from: 0; to: 1; duration: view.ms(180); easing.type: Easing.OutCubic }
          }

          // A transparent layer above the delegates owns wheel events, so the
          // Flickable's own wheel animation never fights the position we set.
          MouseArea {
            anchors.fill: parent
            z: 10
            acceptedButtons: Qt.NoButton      // wheel only; clicks fall through to the messages
            // A MouseArea sets an arrow cursor by default, and this one sits above
            // every message, so it hid the hand over links and the text cursor.
            // Resetting it lets the cursors of the messages under it show.
            cursorShape: undefined
            onWheel: function(ev) { view.scrollBy(list, ev) }
          }

          delegate: Item {
            id: row
            required property real ts
            required property string who
            required property string sender
            required property bool outgoing
            required property string body
            required property string filesText
            required property string image
            required property real imageW
            required property real imageH
            required property string audio
            required property string audioName
            required property bool audioVoiceNote
            required property real audioSize
            required property string video
            required property string videoName
            required property real videoW
            required property real videoH
            required property real videoSize
            required property string status
            required property string tick
            required property string expiresIn
            required property bool edited
            required property bool deleted
            required property string quote
            required property string reactions
            required property string reactionsJson
            required property string day
            required property bool newDay
            required property bool firstOfRun
            required property string time
            required property string previewUrl
            required property string previewTitle
            required property string previewText
            required property string previewHost
            required property string previewImage
            // What the view's functions take: a plain copy of this row.
            readonly property var message: ({ ts: row.ts, who: row.who, sender: row.sender, outgoing: row.outgoing,
                                              body: row.body, deleted: row.deleted })
            readonly property var reactionList: Model.parseReactionGroups(row.reactionsJson)
            readonly property bool selected: view.selectedTs === row.ts

            width: list.width
            implicitHeight: column.implicitHeight

            Column {
              id: column
              width: parent.width
              spacing: 0

              // Day separator, drawn above the first message of each day.
              Item {
                visible: row.newDay
                width: parent.width
                height: visible ? dayText.implicitHeight + Style.space(18) : 0
                Rectangle { anchors.left: parent.left; anchors.right: dayNotchL.left; anchors.verticalCenter: parent.verticalCenter; height: 1; color: view.hairline }
                Rectangle {
                  id: dayNotchL
                  anchors.right: dayText.left; anchors.rightMargin: Style.space(10); anchors.verticalCenter: parent.verticalCenter
                  width: Style.space(10); height: Math.max(1, Style.space(2)); color: Commons.Color.accent
                }
                Rectangle {
                  id: dayNotchR
                  anchors.left: dayText.right; anchors.leftMargin: Style.space(10); anchors.verticalCenter: parent.verticalCenter
                  width: Style.space(10); height: Math.max(1, Style.space(2)); color: Commons.Color.accent
                }
                Rectangle { anchors.right: parent.right; anchors.left: dayNotchR.right; anchors.verticalCenter: parent.verticalCenter; height: 1; color: view.hairline }
                HudLabel {
                  id: dayText
                  anchors.centerIn: parent
                  text: Model.dayLabel(row.day)
                  foreground: view.fg
                  strength: 0.7
                  font.bold: true
                }
              }

              // A blank line between messages, as in the terminal client.
              Item { width: 1; height: row.newDay ? 0 : Style.space(10) }

              // Drawn like the terminal client: the name, time and delivery mark on
              // one line, the message under it, everything on the left. Only the
              // selected message gets a tint.
              Rectangle {
                id: entry
                width: parent.width
                height: content.implicitHeight + Style.space(8)
                radius: Style.cornerRadius
                color: row.selected ? Util.alpha(Commons.Color.accent, 0.12) : "transparent"
                border.width: row.selected ? 1 : 0
                border.color: Util.alpha(Commons.Color.accent, 0.5)
                Behavior on color { ColorAnimation { duration: view.ms(120) } }

                // The message that just arrived is lit for a moment.
                Rectangle {
                  id: flash
                  anchors.fill: parent
                  radius: parent.radius
                  color: Commons.Color.accent
                  opacity: 0
                  readonly property bool fresh: view.freshTs === row.ts
                  onFreshChanged: if (fresh && view.ms(1) > 0) flashRun.restart()
                  Component.onCompleted: if (fresh && view.ms(1) > 0) flashRun.restart()
                  NumberAnimation { id: flashRun; target: flash; property: "opacity"; from: 0.3; to: 0; duration: view.ms(900); easing.type: Easing.OutCubic }
                }
                // Yours carry the accent, theirs the text colour.
                Rectangle {
                  anchors.left: parent.left
                  anchors.top: parent.top; anchors.bottom: parent.bottom
                  anchors.topMargin: Style.space(4); anchors.bottomMargin: Style.space(2)
                  width: Math.max(2, Style.space(2))
                  color: row.outgoing || row.selected ? Commons.Color.accent : Util.alpha(view.fg, 0.28)
                }

                MouseArea {
                  anchors.fill: parent
                  acceptedButtons: Qt.LeftButton | Qt.RightButton | Qt.MiddleButton
                  onClicked: function(mouse) {
                    if (mouse.button === Qt.MiddleButton) { view.quoteRow(row.message); return }
                    if (mouse.button === Qt.RightButton) {
                      // Right-click on selected text copies it; anywhere else it opens the reaction row.
                      if (bodyText.selectedText.length > 0) { view.copyText(bodyText.selectedText); return }
                      view.confirmDeleteTs = 0
                      view.selectedTs = row.ts
                      view.emojiRowOpen = true
                      return
                    }
                    view.emojiRowOpen = false
                    view.confirmDeleteTs = 0
                    view.selectedTs = row.selected ? 0 : row.ts
                  }
                }

                ColumnLayout {
                  id: content
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: parent.top
                  anchors.topMargin: Style.space(4)
                  anchors.leftMargin: Style.space(12)
                  anchors.rightMargin: Style.space(6)
                  spacing: Style.space(3)

                  // TX  YOU · 20:01  (edited)  ✓✓
                  RowLayout {
                    Layout.fillWidth: true
                    spacing: 0
                    HudLabel {
                      text: row.outgoing ? "Tx" : "Rx"
                      rightPadding: Style.space(8)
                      foreground: row.outgoing ? Commons.Color.accent : view.fg
                      strength: row.outgoing ? 0.8 : 0.4
                    }
                    Text {
                      text: row.who
                      textFormat: Text.PlainText
                      elide: Text.ElideRight
                      Layout.maximumWidth: content.width * 0.6
                      color: row.outgoing ? Commons.Color.accent : view.fg
                      font.family: Style.font.family
                      font.pixelSize: Style.font.body
                      font.bold: true
                      font.capitalization: Font.AllUppercase
                      font.letterSpacing: Math.max(0.5, Style.font.body * 0.07)
                    }
                    Text {
                      text: " · " + row.time
                      textFormat: Text.PlainText
                      color: view.dim
                      font.family: Style.font.family
                      font.pixelSize: Style.font.body
                    }
                    Text {
                      visible: row.edited
                      text: "  (edited)"
                      textFormat: Text.PlainText
                      color: view.dim
                      font.family: Style.font.family
                      font.pixelSize: Style.font.body
                    }
                    Text {
                      visible: row.tick.length > 0 && !row.deleted
                      text: "  " + row.tick
                      textFormat: Text.PlainText
                      color: row.status === "failed" ? Commons.Color.urgent
                           : row.status === "read" || row.status === "viewed" ? Commons.Color.accent : view.dim
                      font.family: Style.font.family
                      font.pixelSize: Style.font.body
                    }
                    Item { Layout.fillWidth: true }
                  }

                  // The message, indented under its name line.
                  ColumnLayout {
                    Layout.fillWidth: true
                    Layout.leftMargin: Style.space(18)
                    spacing: Style.space(3)

                    // The message this one answers.
                    Text {
                      visible: row.quote.length > 0
                      Layout.fillWidth: true
                      text: "↩ " + row.quote
                      textFormat: Text.PlainText
                      elide: Text.ElideRight
                      maximumLineCount: 2
                      wrapMode: Text.Wrap
                      color: view.dim
                      font.family: Style.font.family
                      font.pixelSize: Style.font.body
                      font.italic: true
                    }
                    // Selectable: drag to select, Ctrl+C (or Super+C, or a right-click) copies.
                    // A body with a link in it is shown as rich text in which only the
                    // links are markup (Model.linkHtml escapes everything else); one
                    // without stays PlainText. Clicking a link opens it in the browser.
                    TextEdit {
                      id: bodyText
                      readonly property string linked: row.deleted ? "" : Model.linkHtml(row.body, String(Commons.Color.accent))
                      visible: row.body.length > 0
                      Layout.fillWidth: true
                      text: linked.length > 0 ? linked : row.body
                      textFormat: linked.length > 0 ? TextEdit.RichText : TextEdit.PlainText
                      wrapMode: TextEdit.Wrap
                      readOnly: true
                      selectByMouse: true
                      selectByKeyboard: true
                      persistentSelection: true      // survives clicking Copy or moving to the composer
                      color: row.deleted ? view.dim : view.fg
                      selectionColor: Style.selectionFillFor(Commons.Color.popups.text, Commons.Color.accent)
                      selectedTextColor: view.fg
                      font.family: Style.font.family
                      font.pixelSize: Style.font.body
                      font.italic: row.deleted
                      readonly property bool ownsSelection: view.selectionTs === row.ts
                      onOwnsSelectionChanged: if (!ownsSelection) deselect()
                      onSelectedTextChanged: {
                        if (selectedText.length > 0) view.selectionTs = row.ts
                        else if (ownsSelection) view.selectionTs = 0
                      }
                      // hoveredLink does not update on a read-only TextEdit with a
                      // HoverHandler on it, so the cursor asks linkAt, like the click does.
                      HoverHandler {
                        id: bodyHover
                        cursorShape: bodyText.linked.length > 0 && bodyHover.hovered
                                     && bodyText.linkAt(bodyHover.point.position.x, bodyHover.point.position.y).length > 0
                                     ? Qt.PointingHandCursor : Qt.IBeamCursor
                      }
                      // A plain click still opens the message actions; a drag does not.
                      // A click on a link opens the link instead.
                      TapHandler {
                        acceptedButtons: Qt.LeftButton
                        onTapped: function(eventPoint) {
                          var url = Model.openableUrl(bodyText.linkAt(eventPoint.position.x, eventPoint.position.y))
                          if (url.length > 0) {
                            view.execArgv(["xdg-open", url])
                            return
                          }
                          view.emojiRowOpen = false
                          view.confirmDeleteTs = 0
                          view.selectedTs = row.selected ? 0 : row.ts
                        }
                      }
                      Keys.onPressed: function(event) {
                        var ctrl = (event.modifiers & Qt.ControlModifier) !== 0
                        if (event.matches(StandardKey.Copy) || (ctrl && event.key === Qt.Key_Insert)) {
                          view.copyText(selectedText.length > 0 ? selectedText : row.body)
                          event.accepted = true
                        } else if (event.key === Qt.Key_Escape) {
                          view.handleEscape()
                          event.accepted = true
                        } else if (event.matches(StandardKey.SelectAll) || event.key === Qt.Key_Shift || event.key === Qt.Key_Control
                                   || event.key === Qt.Key_Alt || event.key === Qt.Key_Meta || event.key === Qt.Key_Super_L) {
                          // selection keys and lone modifiers stay here
                        } else {
                          // Anything else is meant for the composer: go back to it and deliver the key.
                          composer.forceActiveFocus()
                          if (composerPaste.isPasteKey(event)) {
                            composerPaste.paste(false)
                          } else if (!ctrl && !(event.modifiers & Qt.AltModifier) && event.text.length > 0 && event.text.charCodeAt(0) >= 32) {
                            composer.insert(composer.cursorPosition, event.text)
                          }
                          event.accepted = true
                        }
                      }
                    }
                    // Photos are decoded once at thumbnail size and cached, and their
                    // box is sized from Signal's metadata before the decode finishes,
                    // so scrolling never re-decodes or re-lays out the thread.
                    Item {
                      visible: row.image.length > 0
                      readonly property real boxW: Math.min(Style.space(360), list.width * 0.66)
                      readonly property real ratio: (row.imageW > 0 && row.imageH > 0) ? row.imageH / row.imageW : 0.66
                      Layout.preferredWidth: boxW
                      Layout.preferredHeight: visible ? Math.min(Style.space(300), boxW * ratio) : 0
                      Loader {
                        anchors.fill: parent
                        active: row.image.length > 0
                        sourceComponent: Image {
                          source: "file://" + row.image
                          asynchronous: true
                          cache: true
                          smooth: true
                          fillMode: Image.PreserveAspectFit
                          horizontalAlignment: Image.AlignLeft
                          sourceSize.width: 480
                          opacity: status === Image.Ready ? 1 : 0
                          Behavior on opacity { NumberAnimation { duration: view.ms(160) } }
                          MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: view.execArgv(["xdg-open", row.image]) }
                          // Brackets on the picture as drawn, not on the box it was given.
                          HudFrame {
                            x: -Style.space(3)
                            y: (parent.height - parent.paintedHeight) / 2 - Style.space(3)
                            width: parent.paintedWidth + Style.space(6)
                            height: parent.paintedHeight + Style.space(6)
                            visible: parent.status === Image.Ready
                            arm: Style.space(10)
                            weight: 1
                          }
                        }
                      }
                    }
                    // Audio messages and voice notes: play button right next to the
                    // audio message, expanding into the same live HudWaveform used by
                    // voice calls while playing back.
                    Loader {
                      active: row.audio.length > 0
                      visible: active
                      Layout.preferredWidth: Math.min(Style.space(420), list.width * 0.78)
                      readonly property string audioKey: row.ts + ":" + row.audio
                      sourceComponent: AudioMessageCard {
                        mediaKey: parent.audioKey
                        filePath: row.audio
                        title: row.audioName
                        voiceNote: row.audioVoiceNote
                        sizeBytes: row.audioSize
                        outgoing: row.outgoing
                        fg: view.fg
                        animMs: view.ms(160)
                        isCurrent: view.activeAudioKey === parent.audioKey
                        isPlaying: view.activeAudioKey === parent.audioKey && view.audioPlaying
                        positionMs: view.activeAudioKey === parent.audioKey ? view.audioPositionMs : 0
                        durationMs: view.audioDurationFor(row.audio, parent.audioKey)
                        liveLevels: view.activeAudioKey === parent.audioKey ? view.audioLiveLevels : []
                        currentLevel: view.activeAudioKey === parent.audioKey ? view.audioCurrentLevel : 0
                        peakLevel: view.activeAudioKey === parent.audioKey ? view.audioPeakLevel : 0
                        loadingLevels: view.audioWaveLoading[row.audio] === true
                        onTogglePlay: view.toggleAudio(parent.audioKey, row.audio)
                        onSeekRatio: function(ratio) { view.seekAudio(parent.audioKey, ratio) }
                        onOpenExternal: view.execArgv(["xdg-open", row.audio])
                      }
                    }
                    // Video attachments: poster frame at rest, inline QtMultimedia
                    // playback on click (matching Signal Desktop).
                    Loader {
                      active: row.video.length > 0
                      visible: active
                      Layout.preferredWidth: Math.min(Style.space(380), list.width * 0.72)
                      readonly property string videoKey: row.ts + ":" + row.video
                      readonly property var posterInfo: view.videoPosterCache[row.video] || null
                      readonly property var waveInfo: view.audioWaveCache[row.video] || null
                      onActiveChanged: if (active) view.ensureVideoPoster(row.video)
                      Component.onCompleted: if (active) view.ensureVideoPoster(row.video)
                      sourceComponent: VideoMessageCard {
                        mediaKey: parent.videoKey
                        filePath: row.video
                        title: row.videoName
                        videoW: row.videoW > 0 ? row.videoW : (parent.posterInfo ? parent.posterInfo.width : 0)
                        videoH: row.videoH > 0 ? row.videoH : (parent.posterInfo ? parent.posterInfo.height : 0)
                        sizeBytes: row.videoSize
                        posterPath: parent.posterInfo ? parent.posterInfo.poster : ""
                        posterDurationMs: parent.posterInfo ? parent.posterInfo.durationMs : 0
                        active: view.activeVideoKey === parent.videoKey
                        outgoing: row.outgoing
                        audioLevels: parent.waveInfo ? parent.waveInfo.levels : []
                        audioFrameMs: parent.waveInfo ? parent.waveInfo.frameMs : 50
                        fg: view.fg
                        animMs: view.ms(160)
                        onActivate: view.activateVideo(parent.videoKey, row.video)
                        onDeactivate: if (view.activeVideoKey === parent.videoKey) view.activeVideoKey = ""
                        onOpenExternal: view.execArgv(["xdg-open", row.video])
                      }
                    }
                    // A link preview card (the Link previews setting): picture, title,
                    // description and site, all PlainText. Clicking it opens the link.
                    Rectangle {
                      id: previewCard
                      visible: view.linkPreviews && row.previewUrl.length > 0
                      Layout.preferredWidth: Math.min(Style.space(420), list.width * 0.72)
                      Layout.preferredHeight: visible ? previewRow.implicitHeight + Style.space(16) : 0
                      radius: Style.cornerRadius
                      color: previewHover.hovered ? Style.hoverFillFor(view.fg, Commons.Color.accent) : Util.alpha(view.fg, 0.04)
                      border.width: 1
                      border.color: view.hairline
                      Rectangle {
                        width: Style.space(3)
                        anchors { left: parent.left; top: parent.top; bottom: parent.bottom; margins: Style.space(4) }
                        radius: width / 2
                        color: Commons.Color.accent
                      }
                      RowLayout {
                        id: previewRow
                        anchors { left: parent.left; right: parent.right; verticalCenter: parent.verticalCenter
                                  leftMargin: Style.space(14); rightMargin: Style.space(10) }
                        spacing: Style.space(10)
                        Loader {
                          active: previewCard.visible && row.previewImage.length > 0
                          visible: active
                          Layout.preferredWidth: Style.space(64)
                          Layout.preferredHeight: Style.space(64)
                          Layout.alignment: Qt.AlignTop
                          sourceComponent: Image {
                            source: "file://" + row.previewImage
                            asynchronous: true
                            cache: true
                            smooth: true
                            fillMode: Image.PreserveAspectCrop
                            sourceSize.width: 128
                            clip: true
                          }
                        }
                        ColumnLayout {
                          Layout.fillWidth: true
                          spacing: Style.space(2)
                          Text {
                            Layout.fillWidth: true
                            text: row.previewTitle
                            textFormat: Text.PlainText
                            wrapMode: Text.Wrap
                            maximumLineCount: 2
                            elide: Text.ElideRight
                            color: view.fg
                            font.family: Style.font.family
                            font.pixelSize: Style.font.body
                            font.bold: true
                          }
                          Text {
                            visible: row.previewText.length > 0
                            Layout.fillWidth: true
                            text: row.previewText
                            textFormat: Text.PlainText
                            wrapMode: Text.Wrap
                            maximumLineCount: 2
                            elide: Text.ElideRight
                            color: view.dim
                            font.family: Style.font.family
                            font.pixelSize: Style.font.caption
                          }
                          Text {
                            Layout.fillWidth: true
                            text: row.previewHost
                            textFormat: Text.PlainText
                            elide: Text.ElideRight
                            color: view.faint
                            font.family: Style.font.family
                            font.pixelSize: Style.font.caption
                          }
                        }
                      }
                      HoverHandler { id: previewHover; cursorShape: Qt.PointingHandCursor }
                      TapHandler {
                        onTapped: {
                          var url = Model.openableUrl(row.previewUrl)
                          if (url.length > 0) view.execArgv(["xdg-open", url])
                        }
                      }
                    }
                    Text {
                      visible: row.filesText.length > 0 && !((row.audio.length > 0 || row.video.length > 0) && row.filesText.indexOf(", ") < 0)
                      text: "󰁦 " + row.filesText
                      textFormat: Text.PlainText
                      elide: Text.ElideRight
                      Layout.fillWidth: true
                      color: view.dim
                      font.family: Style.font.family
                      font.pixelSize: Style.font.body
                    }
                    Flow {
                      visible: row.reactionList.length > 0
                      Layout.fillWidth: true
                      spacing: Style.space(4)
                      Repeater {
                        model: row.reactionList
                        delegate: Button {
                          required property var modelData
                          bordered: true
                          selected: modelData.mine === true
                          text: modelData.label
                          fontSize: Style.font.bodySmall
                          horizontalPadding: Style.space(6)
                          verticalPadding: Style.space(2)
                          foreground: view.fg
                          tooltipText: modelData.tooltip
                          onClicked: if (!row.deleted) view.react(row.message, modelData.emoji, modelData.mine === true)
                        }
                      }
                    }
                    Text {
                      visible: row.expiresIn.length > 0
                      text: "⏱ " + row.expiresIn
                      textFormat: Text.PlainText
                      color: view.dim
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                    }
                  }
                }
              }

              // Action row under the selected message: reply, react, copy, delete.
              // Built only for the selected message, so a thread of sixty rows is
              // not also sixty rows of buttons.
              Loader {
                active: row.selected
                visible: active
                x: Style.space(24)
                sourceComponent: Item {
                  id: actionsRoot
                  readonly property real maxW: Math.max(Style.space(200), list.width - Style.space(32))
                  implicitWidth: Math.min(maxW, actions.implicitWidth)
                  implicitHeight: actions.implicitHeight + Style.space(8)
                  opacity: 0
                  Component.onCompleted: opacity = 1
                  Behavior on opacity { NumberAnimation { duration: view.ms(120) } }
                  readonly property bool confirming: view.confirmDeleteTs === row.ts
                  Column {
                    id: actions
                    y: Style.space(4)
                    width: actionsRoot.maxW
                    spacing: Style.space(4)
                    readonly property real btnH: Math.max(Style.spacing.controlHeight, replyBtn.implicitHeight)
                    Flow {
                      width: parent.width
                      spacing: Style.space(4)
                      Button { id: replyBtn; bordered: true; height: actions.btnH; visible: !actionsRoot.confirming; iconText: "󰑚"; text: "Reply"; onClicked: view.quoteRow(row.message) }
                      Button { bordered: true; height: actions.btnH; visible: !actionsRoot.confirming && !row.deleted; iconText: "󰇵"; text: "React"; selected: view.emojiRowOpen; onClicked: view.emojiRowOpen = !view.emojiRowOpen }
                      Button {
                        bordered: true
                        height: actions.btnH
                        visible: !actionsRoot.confirming && !row.deleted
                        iconText: "󰆏"; text: "Copy"
                        onClicked: view.copyText(bodyText.selectedText.length > 0 ? bodyText.selectedText : row.body)
                      }
                      Button {
                        bordered: true
                        height: actions.btnH
                        visible: !actionsRoot.confirming
                        iconText: "󰆴"; text: "Delete"
                        onClicked: { view.confirmDeleteTs = row.ts; view.emojiRowOpen = false }
                      }
                      // Asked before anything is deleted, and says which of the two it is.
                      Text {
                        visible: actionsRoot.confirming
                        height: actions.btnH
                        verticalAlignment: Text.AlignVCenter
                        text: "Delete"
                        textFormat: Text.PlainText
                        color: view.dim
                        font.family: Style.font.family
                        font.pixelSize: Style.font.body
                      }
                      Button { bordered: true; height: actions.btnH; visible: actionsRoot.confirming; text: "for me"; onClicked: view.deleteMessage(row.message, false) }
                      Button {
                        // Your own messages only; past Signal's one-day window it says so
                        // rather than disappearing, so "for me" is not the only thing left.
                        readonly property string refusal: actionsRoot.confirming ? view.everyoneRefusal(row.message) : ""
                        bordered: true
                        height: actions.btnH
                        text: refusal === "" ? "for everyone" : "for everyone: only within 24 h"
                        enabled: refusal === ""
                        opacity: enabled ? 1 : 0.5
                        visible: actionsRoot.confirming && row.outgoing && !row.deleted
                        onClicked: view.deleteMessage(row.message, true)
                      }
                      Button { bordered: true; height: actions.btnH; visible: actionsRoot.confirming; text: "cancel"; onClicked: view.confirmDeleteTs = 0 }
                    }
                    Flow {
                      visible: view.emojiRowOpen && !actionsRoot.confirming && !row.deleted
                      width: parent.width
                      spacing: Style.space(4)
                      Repeater {
                        model: view.emojiRowOpen && !actionsRoot.confirming && !row.deleted ? view.quickEmojis : []
                        delegate: Button { required property string modelData; height: actions.btnH; text: modelData; onClicked: view.react(row.message, modelData) }
                      }
                      Button {
                        objectName: "moreEmojiButton"
                        bordered: true
                        height: actions.btnH
                        iconText: "󰐕"
                        text: "More…"
                        tooltipText: "Open full emoji picker"
                        selected: view.emojiPickerOpen && view.emojiTarget !== null && view.emojiTarget.ts === row.ts
                        onClicked: view.openEmojiPicker(row.message)
                      }
                    }
                  }
                }
              }
            }
          }

          // Nothing here yet.
          Item {
            anchors.centerIn: parent
            visible: view.threadReady && view.rowCount === 0 && view.conversationKey.length > 0
            width: emptyText.implicitWidth + Style.space(44)
            height: emptyText.implicitHeight + Style.space(28)
            HudFrame { anchors.fill: parent; color: Util.alpha(Commons.Color.accent, 0.7) }
            HudLabel {
              id: emptyText
              anchors.centerIn: parent
              text: view.linked ? "No messages here yet" : "Link this computer to see your messages"
              foreground: view.fg
            }
          }

          // Back to the newest message, offered only while scrolled away from it.
          Button {
            z: 11
            anchors.horizontalCenter: parent.horizontalCenter
            anchors.bottom: parent.bottom
            anchors.bottomMargin: Style.space(8)
            bordered: true
            background: Util.alpha(Commons.Color.popups.background, 0.96)
            text: "↓ Latest"
            opacity: view.stickToBottom || view.rowCount === 0 ? 0 : 1
            visible: opacity > 0.01
            Behavior on opacity { NumberAnimation { duration: view.ms(140) } }
            onClicked: view.pinToBottom()
          }
        }

        // Someone is writing: a line that says so, and stops moving when they stop.
        Item {
          id: typingRow
          readonly property bool on: view.typingName.length > 0
          property real reveal: on ? 1 : 0
          Behavior on reveal { NumberAnimation { duration: view.ms(140); easing.type: Easing.OutCubic } }
          visible: reveal > 0.01
          opacity: reveal
          Layout.fillWidth: true
          Layout.preferredHeight: typingLine.implicitHeight * reveal
          clip: true
          Row {
            id: typingLine
            spacing: Style.space(8)
            Row {
              anchors.verticalCenter: parent.verticalCenter
              spacing: Math.max(1, Style.space(2))
              Repeater {
                model: 4
                delegate: Rectangle {
                  id: typingBar
                  required property int index
                  width: Math.max(2, Style.space(3)); height: Style.space(9)
                  color: Commons.Color.accent
                  opacity: 0.25
                  SequentialAnimation {
                    running: typingRow.on && view.ms(1) > 0
                    loops: Animation.Infinite
                    onRunningChanged: if (!running) typingBar.opacity = 0.25
                    PauseAnimation { duration: typingBar.index * 130 }
                    NumberAnimation { target: typingBar; property: "opacity"; to: 1; duration: 180 }
                    NumberAnimation { target: typingBar; property: "opacity"; to: 0.25; duration: 320 }
                    PauseAnimation { duration: (3 - typingBar.index) * 130 + 240 }
                  }
                }
              }
            }
            HudLabel {
              id: typingLabel
              anchors.verticalCenter: parent.verticalCenter
              text: "Incoming · " + (view.isGroup ? view.typingName : view.conversationName) + " is typing"
              foreground: Commons.Color.accent
              strength: 1
            }
          }
        }

        // Thumbnail picker, taking room from the thread while open.
        Rectangle {
          id: picker
          readonly property real wanted: Math.min(Style.space(420), Math.max(Style.space(220), (view.thumbnails ? grid.contentHeight : plainList.contentHeight) + pickerHead.implicitHeight + Style.space(40)))
          property real reveal: view.pickerOpen ? 1 : 0
          Behavior on reveal { NumberAnimation { duration: view.ms(160); easing.type: Easing.OutCubic } }
          visible: reveal > 0.01
          opacity: reveal
          Layout.fillWidth: true
          Layout.preferredHeight: wanted * reveal
          clip: true
          color: Style.normalFillFor(Commons.Color.popups.text, Commons.Color.accent)
          border.color: Style.normalBorderFor(Commons.Color.popups.text, Commons.Color.accent)
          border.width: 1
          radius: Style.cornerRadius

          ColumnLayout {
            anchors.fill: parent
            anchors.margins: Style.space(10)
            spacing: Style.space(8)

            RowLayout {
              id: pickerHead
              Layout.fillWidth: true
              spacing: Style.space(4)
              Button { bordered: true; iconText: "󰁝"; tooltipText: "Up one folder"; onClicked: if (view.pickerParent) view.listDir(view.pickerParent) }
              Repeater {
                model: view.quickDirs
                delegate: Button {
                  required property string modelData
                  text: modelData
                  selected: view.pickerDir === view.home + "/" + modelData
                  onClicked: view.listDir(view.home + "/" + modelData)
                }
              }
              TextField {
                id: pickerFilterField
                Layout.fillWidth: true
                foreground: view.fg
                verticalPadding: Style.space(4)
                placeholderText: "Filter " + view.pickerDir.replace(view.home, "~")
                onTextChanged: { view.pickerFilter = text; view.pickerIndex = 0 }
                QQC.ContextMenu.menu: null
                PasteGuard { id: filterPaste; target: pickerFilterField; cliPath: view.cliPath; singleLine: true }
                Keys.onEscapePressed: function(e) { view.handleEscape(); e.accepted = true }
                Keys.onReturnPressed: view.pickerChoose()
                Keys.onPressed: function(e) {
                  if (filterPaste.handleKey(e)) return
                  var perRow = view.thumbnails ? Math.max(1, Math.floor(grid.width / grid.cellWidth)) : 1
                  if (e.key === Qt.Key_Down) { view.pickerMove(perRow); e.accepted = true }
                  else if (e.key === Qt.Key_Up) { view.pickerMove(-perRow); e.accepted = true }
                  else if (e.key === Qt.Key_Right && view.thumbnails && cursorPosition === text.length) { view.pickerMove(1); e.accepted = true }
                  else if (e.key === Qt.Key_Left && view.thumbnails && cursorPosition === 0) { view.pickerMove(-1); e.accepted = true }
                  else if (e.key === Qt.Key_PageDown) { view.pickerMove(perRow * 3); e.accepted = true }
                  else if (e.key === Qt.Key_PageUp) { view.pickerMove(-perRow * 3); e.accepted = true }
                  else if (e.key === Qt.Key_Backspace && text.length === 0 && view.pickerParent) { view.listDir(view.pickerParent); e.accepted = true }
                }
              }
              Button { iconText: "󰅖"; tooltipText: "Close"; onClicked: { view.pickerOpen = false; composer.forceActiveFocus() } }
            }

            // Plain list (setting "Thumbnails when attaching" off)
            ListView {
              id: plainList
              visible: !view.thumbnails
              Layout.fillWidth: true
              Layout.fillHeight: true
              clip: true
              spacing: Style.space(2)
              model: view.thumbnails ? [] : view.pickerVisible
              boundsBehavior: Flickable.StopAtBounds
              MouseArea { anchors.fill: parent; z: 10; acceptedButtons: Qt.NoButton; cursorShape: undefined; onWheel: function(ev) { view.scrollBy(plainList, ev) } }
              delegate: Rectangle {
                required property var modelData
                required property int index
                width: plainList.width
                implicitHeight: rowText.implicitHeight + Style.space(10)
                radius: Style.cornerRadius
                color: index === view.pickerIndex ? Style.selectedFillFor(Commons.Color.popups.text, Commons.Color.accent)
                       : rowHover.containsMouse ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : "transparent"
                RowLayout {
                  anchors.fill: parent
                  anchors.margins: Style.space(6)
                  spacing: Style.space(8)
                  Text {
                    text: view.fileGlyph(modelData.kind, modelData.isDir)
                    textFormat: Text.PlainText
                    color: modelData.isDir ? Commons.Color.accent : view.dim
                    font.family: Style.font.family
                    font.pixelSize: Style.font.body
                  }
                  Text {
                    id: rowText
                    Layout.fillWidth: true
                    text: modelData.name + (modelData.isDir ? "/" : "")
                    textFormat: Text.PlainText
                    elide: Text.ElideMiddle
                    color: view.fg
                    font.family: Style.font.family
                    font.pixelSize: Style.font.body
                  }
                  Text {
                    text: modelData.isDir ? "" : (modelData.size >= 1048576 ? (modelData.size / 1048576).toFixed(1) + " MB" : modelData.size >= 1024 ? Math.round(modelData.size / 1024) + " KB" : modelData.size + " B")
                    textFormat: Text.PlainText
                    color: view.dim
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }
                  Text {
                    text: modelData.mtime ? new Date(modelData.mtime * 1000).toISOString().substring(0, 10) : ""
                    textFormat: Text.PlainText
                    color: view.dim
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }
                }
                MouseArea { id: rowHover; anchors.fill: parent; hoverEnabled: true; onClicked: view.chooseRow(modelData) }
              }
            }

            GridView {
              id: grid
              visible: view.thumbnails
              Layout.fillWidth: true
              Layout.fillHeight: true
              clip: true
              cellWidth: Style.space(132)
              cellHeight: Style.space(132)
              model: view.thumbnails && view.pickerOpen ? view.pickerVisible : []
              boundsBehavior: Flickable.StopAtBounds
              MouseArea { anchors.fill: parent; z: 10; acceptedButtons: Qt.NoButton; cursorShape: undefined; onWheel: function(ev) { view.scrollBy(grid, ev) } }
              delegate: Item {
                required property var modelData
                required property int index
                readonly property bool keyed: index === view.pickerIndex
                width: grid.cellWidth
                height: grid.cellHeight
                Rectangle {
                  id: tile
                  anchors.fill: parent
                  anchors.margins: Style.space(4)
                  radius: Style.cornerRadius
                  color: keyed ? Style.selectedFillFor(Commons.Color.popups.text, Commons.Color.accent)
                         : tileHover.containsMouse ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : "transparent"
                  border.color: Util.alpha(Commons.Color.accent, 0.8)
                  border.width: keyed ? 1 : 0
                  ColumnLayout {
                    anchors.fill: parent
                    anchors.margins: Style.space(6)
                    spacing: Style.space(4)
                    Item {
                      Layout.fillWidth: true
                      Layout.fillHeight: true
                      Image {
                        anchors.fill: parent
                        visible: modelData.kind === "image"
                        source: modelData.kind === "image" ? "file://" + modelData.path : ""
                        asynchronous: true
                        cache: true
                        fillMode: Image.PreserveAspectCrop
                        sourceSize.width: 160
                        sourceSize.height: 160
                      }
                      Text {
                        anchors.centerIn: parent
                        visible: modelData.kind !== "image"
                        text: view.fileGlyph(modelData.kind, modelData.isDir)
                        textFormat: Text.PlainText
                        color: modelData.isDir ? Commons.Color.accent : view.dim
                        font.family: Style.font.family
                        font.pixelSize: Style.font.displayLarge
                      }
                    }
                    Text {
                      Layout.fillWidth: true
                      text: modelData.name + (modelData.isDir ? "/" : "")
                      textFormat: Text.PlainText
                      elide: Text.ElideMiddle
                      horizontalAlignment: Text.AlignHCenter
                      color: view.fg
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                    }
                  }
                  MouseArea { id: tileHover; anchors.fill: parent; hoverEnabled: true; onClicked: view.chooseRow(modelData) }
                }
              }
            }
          }
        }

        // Full reaction emoji picker, taking room from the thread while open.
        Rectangle {
          id: emojiPicker
          objectName: "emojiPicker"
          readonly property real wanted: Style.space(300)
          property real reveal: view.emojiPickerOpen ? 1 : 0
          Behavior on reveal { NumberAnimation { duration: view.ms(160); easing.type: Easing.OutCubic } }
          visible: reveal > 0.01
          opacity: reveal
          Layout.fillWidth: true
          Layout.preferredHeight: wanted * reveal
          clip: true
          color: Style.normalFillFor(Commons.Color.popups.text, Commons.Color.accent)
          border.color: Style.normalBorderFor(Commons.Color.popups.text, Commons.Color.accent)
          border.width: 1
          radius: Style.cornerRadius

          ColumnLayout {
            anchors.fill: parent
            anchors.margins: Style.space(10)
            spacing: Style.space(8)

            RowLayout {
              id: emojiHead
              Layout.fillWidth: true
              spacing: Style.space(4)
              Repeater {
                model: view.emojiTabs
                delegate: Button {
                  required property var modelData
                  text: modelData.icon
                  tooltipText: modelData.label
                  selected: view.emojiFilter.length === 0 && view.emojiCategory === modelData.id
                  horizontalPadding: Style.space(6)
                  onClicked: {
                    view.emojiCategory = modelData.id
                    view.emojiFilter = ""
                    emojiFilterField.text = ""
                    view.emojiIndex = 0
                    emojiGrid.contentY = 0
                    emojiFilterField.forceActiveFocus()
                  }
                }
              }
              TextField {
                id: emojiFilterField
                objectName: "emojiFilterField"
                Layout.fillWidth: true
                foreground: view.fg
                verticalPadding: Style.space(4)
                placeholderText: "Search emoji or paste any…"
                onTextChanged: { view.emojiFilter = text; view.emojiIndex = 0; emojiGrid.contentY = 0 }
                QQC.ContextMenu.menu: null
                PasteGuard { id: emojiFilterPaste; target: emojiFilterField; cliPath: view.cliPath; singleLine: true }
                Keys.onEscapePressed: function(e) { view.handleEscape(); e.accepted = true }
                Keys.onReturnPressed: view.emojiChoose()
                Keys.onPressed: function(e) {
                  if (emojiFilterPaste.handleKey(e)) return
                  var perRow = Math.max(1, Math.floor(emojiGrid.width / emojiGrid.cellWidth))
                  if (e.key === Qt.Key_Down) { view.emojiMove(perRow); e.accepted = true }
                  else if (e.key === Qt.Key_Up) { view.emojiMove(-perRow); e.accepted = true }
                  else if (e.key === Qt.Key_Right && cursorPosition === text.length) { view.emojiMove(1); e.accepted = true }
                  else if (e.key === Qt.Key_Left && cursorPosition === 0) { view.emojiMove(-1); e.accepted = true }
                  else if (e.key === Qt.Key_PageDown) { view.emojiMove(perRow * 4); e.accepted = true }
                  else if (e.key === Qt.Key_PageUp) { view.emojiMove(-perRow * 4); e.accepted = true }
                }
              }
              Button { iconText: "󰅖"; tooltipText: "Close"; onClicked: view.closeEmojiPicker() }
            }

            Item {
              Layout.fillWidth: true
              Layout.fillHeight: true

              GridView {
                id: emojiGrid
                objectName: "emojiGrid"
                anchors.fill: parent
                clip: true
                cellWidth: Style.space(42)
                cellHeight: Style.space(42)
                model: view.emojiPickerOpen ? view.emojiVisible : []
                boundsBehavior: Flickable.StopAtBounds
                MouseArea { anchors.fill: parent; z: 10; acceptedButtons: Qt.NoButton; onWheel: function(ev) { view.scrollBy(emojiGrid, ev) } }
                delegate: Item {
                  required property var modelData
                  required property int index
                  readonly property bool keyed: index === view.emojiIndex
                  width: emojiGrid.cellWidth
                  height: emojiGrid.cellHeight
                  Rectangle {
                    anchors.fill: parent
                    anchors.margins: Style.space(2)
                    radius: Style.cornerRadius
                    color: keyed ? Style.selectedFillFor(Commons.Color.popups.text, Commons.Color.accent)
                           : emojiCellHover.containsMouse ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : "transparent"
                    border.color: Util.alpha(Commons.Color.accent, 0.8)
                    border.width: keyed ? 1 : 0
                    Text {
                      anchors.centerIn: parent
                      text: modelData.glyph
                      textFormat: Text.PlainText
                      color: view.fg
                      font.family: Style.font.family
                      font.pixelSize: Style.font.iconLarge
                    }
                    MouseArea {
                      id: emojiCellHover
                      anchors.fill: parent
                      hoverEnabled: true
                      cursorShape: Qt.PointingHandCursor
                      onEntered: view.emojiHoverLabel = modelData.code === "custom" ? ("Custom " + modelData.glyph) : (":" + modelData.code + ":")
                      onExited: view.emojiHoverLabel = ""
                      onClicked: view.react(view.emojiTarget, modelData.glyph)
                    }
                  }
                }
              }

              Text {
                anchors.centerIn: parent
                visible: view.emojiPickerOpen && view.emojiVisible.length === 0
                text: "No matching emoji — paste any emoji above and press Enter"
                textFormat: Text.PlainText
                color: view.dim
                font.family: Style.font.family
                font.pixelSize: Style.font.bodySmall
              }
            }

            RowLayout {
              Layout.fillWidth: true
              spacing: Style.space(8)
              Text {
                readonly property var currentItem: view.emojiVisible.length > 0
                  ? view.emojiVisible[Math.max(0, Math.min(view.emojiVisible.length - 1, view.emojiIndex))]
                  : null
                text: view.emojiHoverLabel.length > 0 ? view.emojiHoverLabel
                      : (currentItem ? (currentItem.code === "custom" ? ("Custom " + currentItem.glyph) : (":" + currentItem.code + ":")) : "")
                textFormat: Text.PlainText
                color: Commons.Color.accent
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
              Item { Layout.fillWidth: true }
              Text {
                visible: view.emojiTarget !== null
                text: view.emojiTarget ? ("Reacting to " + view.emojiTarget.who + (view.emojiTarget.body ? (": \"" + Model.singleLine(view.emojiTarget.body, 48) + "\"") : "")) : ""
                textFormat: Text.PlainText
                elide: Text.ElideRight
                Layout.maximumWidth: emojiPicker.width * 0.65
                color: view.dim
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
            }
          }
        }

        // Every shortcut, in three short columns. "?" or Esc closes it.
        Rectangle {
          property real reveal: view.helpOpen ? 1 : 0
          Behavior on reveal { NumberAnimation { duration: view.ms(160); easing.type: Easing.OutCubic } }
          visible: reveal > 0.01
          opacity: reveal
          Layout.fillWidth: true
          Layout.preferredHeight: (helpGrid.implicitHeight + Style.space(28)) * reveal
          clip: true
          color: Style.normalFillFor(Commons.Color.popups.text, Commons.Color.accent)
          border.color: Style.normalBorderFor(Commons.Color.popups.text, Commons.Color.accent)
          border.width: 1
          radius: Style.cornerRadius
          GridLayout {
            id: helpGrid
            anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top
            anchors.margins: Style.space(14)
            columns: width > Style.space(560) ? 3 : 1
            columnSpacing: Style.space(24)
            rowSpacing: Style.space(14)
            Repeater {
              model: view.helpSections
              delegate: ColumnLayout {
                required property var modelData
                Layout.alignment: Qt.AlignTop
                Layout.fillWidth: true
                spacing: Style.space(6)
                Text {
                  text: modelData.title
                  textFormat: Text.PlainText
                  color: view.dim
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                }
                Repeater {
                  model: modelData.rows
                  delegate: RowLayout {
                    required property var modelData
                    Layout.fillWidth: true
                    spacing: Style.space(8)
                    KeyCap { label: modelData.key; foreground: view.fg }
                    Text {
                      Layout.fillWidth: true
                      text: modelData.does
                      textFormat: Text.PlainText
                      wrapMode: Text.WordWrap
                      color: Util.alpha(Commons.Color.popups.text, 0.75)
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                    }
                  }
                }
              }
            }
          }
        }

        // Quote preview
        RowLayout {
          visible: view.quote !== null
          Layout.fillWidth: true
          // The bar beside the quote stretches to the row's height; without this
          // the row itself asks for all the height the thread has.
          Layout.fillHeight: false
          Layout.maximumHeight: implicitHeight
          spacing: Style.space(8)
          Rectangle { Layout.fillHeight: true; implicitWidth: Math.max(2, Style.space(2)); radius: 1; color: Commons.Color.accent }
          ColumnLayout {
            Layout.fillWidth: true
            spacing: Style.space(1)
            Text {
              text: view.quote ? "Replying to " + view.quote.who : ""
              textFormat: Text.PlainText
              color: Commons.Color.accent
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.bold: true
            }
            Text {
              Layout.fillWidth: true
              text: view.quote ? Model.singleLine(view.quote.text, 160) : ""
              textFormat: Text.PlainText
              elide: Text.ElideRight
              color: view.dim
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }
          }
          Button { iconText: "󰅖"; tooltipText: "Do not quote"; onClicked: view.quote = null }
        }

        // Attachment chips
        Flow {
          visible: view.attachments.length > 0
          Layout.fillWidth: true
          spacing: Style.space(6)
          Repeater {
            model: view.attachments
            delegate: Rectangle {
              required property string modelData
              required property int index
              width: chip.implicitWidth + Style.space(18)
              height: chip.implicitHeight + Style.space(8)
              radius: Style.cornerRadius
              color: chipHover.containsMouse ? Style.hoverFillFor(Commons.Color.popups.text, Commons.Color.accent) : Style.normalFillFor(Commons.Color.popups.text, Commons.Color.accent)
              border.width: 1
              border.color: Style.normalBorderFor(Commons.Color.popups.text, Commons.Color.accent)
              Text {
                id: chip
                anchors.centerIn: parent
                text: "󰁦 " + Model.singleLine(modelData.split("/").pop(), 40) + "  ✕"
                textFormat: Text.PlainText
                color: view.fg
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
              MouseArea { id: chipHover; anchors.fill: parent; hoverEnabled: true; onClicked: { var a = view.attachments.slice(); a.splice(index, 1); view.attachments = a } }
            }
          }
        }

        // Video message recorder / trim bar above the composer.
        VideoRecorderBar {
          id: videoRecorderBar
          Layout.fillWidth: true
          open: view.videoRecorderOpen
          busy: view.videoRecorderBusy || view.sending
          telemetry: view.telemetry
          statusMessage: view.videoRecorderStatus
          capturePath: view.videoCapturePath
          previewPosterPath: view.videoPreviewPoster
          previewProxyPath: view.videoPreviewProxy
          previewAudioLevels: view.videoPreviewAudioLevels
          previewAudioFrameMs: view.videoPreviewAudioFrameMs
          micLevels: view.videoMicLevels
          micCurrentLevel: view.videoMicCurrentLevel
          micPeakLevel: view.videoMicPeakLevel
          presets: view.videoRecordPresets.length > 0 ? view.videoRecordPresets : presets
          saveEnabled: view.saveRecordings
          perContactFolder: view.recordingsPerContactFolder
          contactName: view.conversationName
          muteScrubAudio: view.muteScrubAudio
          defaultSaveFolder: view.videoRecordingsDir
          saveFolder: view.videoSaveFolder || view.defaultSaveFolderFor("video")
          saveFileName: view.videoSaveFileName
          savingClip: view.videoSaving
          savedFilename: view.videoSavedFilename
          savedDir: view.videoSavedDir
          savedFileCount: view.videoSavedPaths.length
          saveError: view.videoSaveError
          saveDirty: view.videoSaveDirty
          trimmedSaved: view.videoTrimmedSaved
          cliPath: view.cliPath
          fg: view.fg
          animMs: view.ms(160)
          onRequestClose: { view.setMicMeter(false); posterRetryTimer.stop(); view.resetVideoSaveState(false); view.videoRecorderOpen = false; view.videoCapturePath = ""; view.videoPreviewPoster = ""; view.videoPreviewProxy = ""; view.videoPreviewAudioLevels = []; view.videoRecorderStatus = "" }
          onRequestPrepare: { view.resetVideoSaveState(false); view.videoPreviewPoster = ""; view.videoPreviewProxy = ""; view.videoPreviewAudioLevels = []; view.prepareVideoCapture() }
          onRequestDiscard: function(p, delSaved) { view.discardVideoCapture(p, delSaved); view.resetVideoSaveState(false); view.videoPreviewPoster = ""; view.videoPreviewProxy = ""; view.videoPreviewAudioLevels = [] }
          onRequestPreviewAssets: function(p) { view.fetchVideoPreviewAssets(p, true) }
          onRequestFrameAt: function(p, atMs) { view.fetchVideoFrameAt(p, atMs) }
          onRequestMicMeter: function(on) { view.setMicMeter(on) }
          onRequestFinalizeAndSend: function(p, q, s, e) { view.finalizeAndSendVideo(p, q, s, e) }
          onToggleSaveEnabled: function(on) { view.requestSaveRecordings(on) }
          onTogglePerContactFolder: function(on) {
            view.requestRecordingsPerContactFolder(on)
            var base = Model.stripContactFolder(view.videoSaveFolder || view.videoRecordingsDir, view.conversationName)
            view.videoSaveFolder = Model.recordingSaveFolder(base, view.conversationName, on)
            view.videoSaveDirty = true
            view.videoTrimmedSaved = false
          }
          onToggleMuteScrub: function(muted) { view.requestMuteScrubAudio(muted) }
          onSaveFileNameEdited: function(name) {
            view.videoSaveFileName = name
            view.videoSaveNameEdited = true
            view.videoSaveDirty = true
            view.videoTrimmedSaved = false
          }
          onSaveFolderChosen: function(dir, setDefault) {
            if (setDefault) {
              var base = Model.stripContactFolder(dir, view.conversationName)
              view.requestVideoRecordingsDir(base)
              view.videoSaveFolder = Model.recordingSaveFolder(base, view.conversationName, view.recordingsPerContactFolder)
            } else {
              view.videoSaveFolder = dir
            }
            view.videoSaveDirty = true
            view.videoTrimmedSaved = false
          }
          onTrimRangeChanged: function(s, e, trimmed) {
            view.videoTrimmedSaved = false
            if (!view.videoSaveNameEdited && view.videoSaveBaseName.length > 0) {
              view.videoSaveFileName = trimmed ? (view.videoSaveBaseName + "-trimmed") : view.videoSaveBaseName
            }
          }
          onRequestSaveClip: function(p, q, s, e, trimmed, dir, name, setDefault) {
            view.saveVideoClip(p, q, s, e, trimmed, dir, name, setDefault)
          }
        }

        // Voice note recording / preview bar above the composer.
        VoiceRecorderBar {
          id: voiceRecorderBar
          Layout.fillWidth: true
          open: view.voiceRecorderOpen
          recording: view.voiceRecording
          paused: view.voiceRecPaused
          busy: view.voiceBusy || view.sending
          durationMs: view.voiceRecDurationMs
          estimatedBytes: view.voiceRecEstBytes
          maxBytes: view.voiceRecMaxBytes
          maxDurationMs: view.voiceRecMaxDurationMs
          remainingMs: view.voiceRecRemainingMs
          codec: view.voiceRecCodec
          limitReached: view.voiceRecLimitReached
          telemetry: view.telemetry
          micName: view.voiceRecMic
          liveLevels: view.voiceRecLevels
          currentLevel: view.voiceRecCurrentLevel
          peakLevel: view.voiceRecPeakLevel
          draftPath: view.draftVoicePath
          draftDurationMs: view.draftVoiceDurationMs
          draftSizeBytes: view.draftVoiceSizeBytes
          previewPlaying: view.draftVoicePath.length > 0 && view.activeAudioKey === ("draft:" + view.draftVoicePath) && view.audioPlaying
          previewPositionMs: view.draftVoicePath.length > 0 && view.activeAudioKey === ("draft:" + view.draftVoicePath) ? view.audioPositionMs : 0
          previewLevels: view.draftVoicePath.length > 0 && view.activeAudioKey === ("draft:" + view.draftVoicePath) ? view.audioLiveLevels : []
          previewCurrentLevel: view.draftVoicePath.length > 0 && view.activeAudioKey === ("draft:" + view.draftVoicePath) ? view.audioCurrentLevel : 0
          previewPeakLevel: view.draftVoicePath.length > 0 && view.activeAudioKey === ("draft:" + view.draftVoicePath) ? view.audioPeakLevel : 0
          saveEnabled: view.saveRecordings
          perContactFolder: view.recordingsPerContactFolder
          contactName: view.conversationName
          muteScrubAudio: view.muteScrubAudio
          defaultSaveFolder: view.audioRecordingsDir
          saveFolder: view.voiceSaveFolder || view.defaultSaveFolderFor("audio")
          saveFileName: view.voiceSaveFileName
          savingClip: view.voiceSaving
          savedFilename: view.voiceSavedFilename
          savedDir: view.voiceSavedDir
          savedFileCount: view.voiceSavedPaths.length
          saveError: view.voiceSaveError
          saveDirty: view.voiceSaveDirty
          trimmedSaved: view.voiceTrimmedSaved
          cliPath: view.cliPath
          fg: view.fg
          animMs: view.ms(160)
          onStartRecord: view.startVoiceRecord()
          onCloseRecorder: view.closeVoiceRecorder()
          onPauseRecord: view.pauseVoiceRecord()
          onResumeRecord: view.resumeVoiceRecord()
          onStopRecord: function(sendNow) { view.stopVoiceRecord(sendNow) }
          onCancelRecord: view.cancelVoiceRecord()
          onTogglePreviewPlay: view.toggleAudio("draft:" + view.draftVoicePath, view.draftVoicePath)
          onSeekPreview: function(ratio) { view.seekAudio("draft:" + view.draftVoicePath, ratio) }
          onScrubPreview: function(ratio, active) { view.scrubVoiceDraft(ratio, active) }
          onSendDraft: function(s, e, trimmed) { view.sendVoiceDraft(s, e, trimmed) }
          onRetakeDraft: view.retakeVoiceDraft()
          onDiscardDraft: function(delSaved) { view.discardVoiceDraft(delSaved) }
          onToggleSaveEnabled: function(on) { view.requestSaveRecordings(on) }
          onTogglePerContactFolder: function(on) {
            view.requestRecordingsPerContactFolder(on)
            var base = Model.stripContactFolder(view.voiceSaveFolder || view.audioRecordingsDir, view.conversationName)
            view.voiceSaveFolder = Model.recordingSaveFolder(base, view.conversationName, on)
            view.voiceSaveDirty = true
            view.voiceTrimmedSaved = false
          }
          onToggleMuteScrub: function(muted) { view.requestMuteScrubAudio(muted) }
          onSaveFileNameEdited: function(name) {
            view.voiceSaveFileName = name
            view.voiceSaveNameEdited = true
            view.voiceSaveDirty = true
            view.voiceTrimmedSaved = false
          }
          onSaveFolderChosen: function(dir, setDefault) {
            if (setDefault) {
              var base = Model.stripContactFolder(dir, view.conversationName)
              view.requestAudioRecordingsDir(base)
              view.voiceSaveFolder = Model.recordingSaveFolder(base, view.conversationName, view.recordingsPerContactFolder)
            } else {
              view.voiceSaveFolder = dir
            }
            view.voiceSaveDirty = true
            view.voiceTrimmedSaved = false
          }
          onTrimRangeChanged: function(s, e, trimmed) {
            view.voiceTrimmedSaved = false
            if (!view.voiceSaveNameEdited && view.voiceSaveBaseName.length > 0) {
              view.voiceSaveFileName = trimmed ? (view.voiceSaveBaseName + "-trimmed") : view.voiceSaveBaseName
            }
          }
          onRequestSaveClip: function(p, s, e, trimmed, dir, name, setDefault) {
            view.saveVoiceClip(p, s, e, trimmed, dir, name, setDefault)
          }
        }

        // The line above the composer. While a message is being encrypted and
        // sent a light runs along it; it is a plain hairline the rest of the time,
        // and the same height either way, so nothing shifts when a send starts.
        Item {
          Layout.fillWidth: true
          implicitHeight: Math.max(2, Style.space(2))
          clip: true
          Rectangle { anchors.left: parent.left; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; height: 1; color: view.hairline }
          Rectangle {
            id: txSweep
            visible: view.sending
            width: parent.width * 0.28
            height: parent.height
            gradient: Gradient {
              orientation: Gradient.Horizontal
              GradientStop { position: 0.0; color: Util.alpha(Commons.Color.accent, 0) }
              GradientStop { position: 0.6; color: Commons.Color.accent }
              GradientStop { position: 1.0; color: Util.alpha(Commons.Color.accent, 0) }
            }
            NumberAnimation on x {
              running: view.sending && view.ms(1) > 0
              loops: Animation.Infinite
              from: -txSweep.width
              to: txSweep.parent.width
              duration: 900
            }
          }
        }

        // Composer: a multi-line box that grows with the message (2 to 10 lines,
        // then scrolls), so a long reply can be read over before it is sent.
        // Enter sends; Shift+Enter or Alt+Enter starts a new line.
        RowLayout {
          Layout.fillWidth: true
          spacing: Style.space(6)
          Button { Layout.alignment: Qt.AlignBottom; bordered: true; iconText: "󰁦"; tooltipText: "Attach a file (Ctrl+O)"; onClicked: view.pickerOpen ? (view.pickerOpen = false) : view.pickAttachment() }
          Button {
            objectName: "voiceRecordButton"
            Layout.alignment: Qt.AlignBottom
            bordered: true
            iconText: view.voiceRecording ? "\u{F04DB}" : "\u{F036C}"
            selected: view.voiceRecorderOpen || view.voiceRecording
            enabled: view.linked && !view.sending && !view.voiceBusy && !view.callLive && view.voiceRecordAvailable
            opacity: enabled ? 1 : 0.45
            foreground: view.voiceRecording ? Commons.Color.urgent : (view.voiceRecorderOpen ? Commons.Color.accent : Commons.Color.foreground)
            tooltipText: view.voiceRecording ? "Stop recording voice message (Ctrl+Shift+V)"
                         : view.voiceRecorderOpen ? "Close voice recorder (Esc)"
                         : view.callLive ? "Voice recording unavailable during a call"
                         : !view.voiceRecordAvailable ? ("Voice recording unavailable: " + (view.voiceRecordReason || "no audio"))
                         : "Record a voice message (Ctrl+Shift+V)"
            onClicked: view.openVoiceRecorder()
          }
          Button {
            objectName: "videoRecordButton"
            Layout.alignment: Qt.AlignBottom
            bordered: true
            iconText: "󰕧"
            selected: view.videoRecorderOpen
            enabled: view.linked && !view.sending && !view.videoRecorderBusy && !view.callLive && view.videoRecordAvailable
            opacity: enabled ? 1 : 0.45
            foreground: view.videoRecorderOpen ? Commons.Color.accent : Commons.Color.foreground
            tooltipText: view.videoRecorderOpen ? "Close video recorder (Esc)"
                         : view.callLive ? "Video recording unavailable during a call"
                         : !view.videoRecordAvailable ? ("Video recording unavailable: " + (view.videoRecordReason || "ffmpeg required"))
                         : "Record a video message (Ctrl+Shift+R)"
            onClicked: view.openVideoRecorder()
          }
          QQC.ScrollView {
            id: composerScroll
            Layout.fillWidth: true
            readonly property real chrome: composer.topPadding + composer.bottomPadding
            Layout.preferredHeight: Math.min(composerMetrics.lineSpacing * 10, Math.max(composerMetrics.lineSpacing * 2, composer.contentHeight)) + chrome
            QQC.ScrollBar.horizontal.policy: QQC.ScrollBar.AlwaysOff
            readonly property var borderSpec: Border.controlSpec(composer.activeFocus ? "focus" : (composer.hovered ? "hover-cursor" : "normal"), Commons.Color.foreground, Commons.Color.accent)
            background: BorderSurface {
              color: Style.controlFill(composer.activeFocus, composer.hovered, Commons.Color.foreground, Commons.Color.accent)
              borderSpec: composerScroll.borderSpec
              radius: Style.cornerRadius
              // The reticle closes on the composer while it has the keyboard.
              HudFrame {
                anchors.fill: parent
                anchors.margins: -Style.space(3)
                arm: Style.space(10)
                lock: composer.activeFocus ? 1 : 0
                Behavior on lock { NumberAnimation { duration: view.ms(160); easing.type: Easing.OutCubic } }
              }
            }
            FontMetrics { id: composerMetrics; font: composer.font }

            QQC.TextArea {
              id: composer
              objectName: "composer"
              property bool converting: false
              wrapMode: TextEdit.Wrap
              textFormat: TextEdit.PlainText
              placeholderText: view.linked ? "Message" : "No account linked: omarchy-signal link"
              enabled: !view.sending && view.linked
              background: null
              font.family: Style.font.family
              font.pixelSize: Style.font.body
              color: Commons.Color.foreground
              selectionColor: Style.selectionFillFor(Commons.Color.foreground, Commons.Color.accent)
              selectedTextColor: Commons.Color.foreground
              placeholderTextColor: Qt.darker(Commons.Color.foreground, 1.6)
              leftPadding: Style.spacing.controlPaddingX + Border.left(composerScroll.borderSpec)
              rightPadding: Style.spacing.controlPaddingX + Border.right(composerScroll.borderSpec)
              topPadding: Style.spacing.inputPaddingY + Border.top(composerScroll.borderSpec)
              bottomPadding: Style.spacing.inputPaddingY + Border.bottom(composerScroll.borderSpec)
              onTextChanged: {
                // The space after :smile: or :D turns it into the emoji, as you type.
                if (converting || !activeFocus || !view.emojiAutoconvert) return
                var r = Emoji.convertBeforeCursor(text, cursorPosition)
                if (!r) return
                converting = true
                text = r.text
                cursorPosition = r.cursor
                converting = false
              }
              QQC.ContextMenu.menu: null
              PasteGuard {
                id: composerPaste
                target: composer
                cliPath: view.cliPath
                files: true
                onAttached: function(paths) { view.addAttachments(paths) }
              }
              Keys.onEscapePressed: function(event) { view.handleEscape(); event.accepted = true }
              Keys.onPressed: function(event) {
                var ctrl = (event.modifiers & Qt.ControlModifier) !== 0
                if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                  if (event.modifiers & (Qt.ShiftModifier | Qt.AltModifier)) insert(cursorPosition, "\n")
                  else view.send()
                  event.accepted = true
                } else if ((event.key === Qt.Key_Tab || event.key === Qt.Key_Backtab) && ctrl) {
                  view.cycleWindow((event.modifiers & Qt.ShiftModifier) || event.key === Qt.Key_Backtab ? -1 : 1)
                  event.accepted = true
                } else if (composerPaste.handleKey(event)) {
                  // Ctrl+V and friends: files and pictures are attached, text is typed in (PasteGuard.qml).
                } else if (event.key === Qt.Key_A && ctrl && (event.modifiers & Qt.ShiftModifier) && Calls.isRingingIn(view.activeCall)) {
                  // While a call rings this answers it; otherwise it attaches, as before.
                  view.callOp("callAccept")
                  event.accepted = true
                } else if ((event.key === Qt.Key_O && ctrl)
                           || (event.key === Qt.Key_A && ctrl && (event.modifiers & Qt.ShiftModifier))) {
                  view.pickAttachment()
                  event.accepted = true
                } else if (event.key === Qt.Key_T && ctrl && !(event.modifiers & (Qt.ShiftModifier | Qt.AltModifier))) {
                  view.toggleTelemetry()
                  event.accepted = true
                } else if (event.key === Qt.Key_Comma && ctrl && !(event.modifiers & (Qt.ShiftModifier | Qt.AltModifier))) {
                  view.requestSettings()
                  event.accepted = true
                } else if (ctrl && (event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_C) {
                  view.startCall()
                  event.accepted = true
                } else if (ctrl && (event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_V) {
                  view.openVoiceRecorder()
                  event.accepted = true
                } else if (ctrl && (event.modifiers & Qt.ShiftModifier) && event.key === Qt.Key_R) {
                  view.openVideoRecorder()
                  event.accepted = true
                } else if (ctrl && (event.modifiers & Qt.ShiftModifier) && view.callLive
                           && (event.key === Qt.Key_H || event.key === Qt.Key_M)) {
                  var ringing = Calls.isRingingIn(view.activeCall)
                  if (event.key === Qt.Key_H) view.callOp(ringing ? "callReject" : "callHangup")
                  else if (!ringing) view.callOp("callMute", { muted: view.activeCall.muted !== true })
                  event.accepted = true
                }
              }
            }
          }
          Button {
            Layout.alignment: Qt.AlignBottom
            bordered: true
            iconText: "󰒊"
            text: "Send"
            readonly property bool ready: !view.sending && view.linked && (composer.text.trim().length > 0 || view.attachments.length > 0 || view.draftVoicePath.length > 0)
            enabled: ready
            opacity: ready ? 1 : 0.5
            foreground: ready ? Commons.Color.accent : Commons.Color.foreground
            Behavior on opacity { NumberAnimation { duration: view.ms(120) } }
            onClicked: view.send()
          }
        }

        // Footer. One quiet line: a status when there is something to say (an error,
        // "Encrypting…", "copied"), otherwise the handful of keys worth remembering,
        // drawn as keycaps. Everything else lives behind "?".
        RowLayout {
          Layout.fillWidth: true
          spacing: Style.space(8)
          readonly property bool hasStatus: view.error.length > 0 || view.sending || view.notice.length > 0
          Text {
            objectName: "statusText"
            visible: parent.hasStatus
            Layout.fillWidth: true
            Layout.preferredWidth: 0
            Layout.alignment: Qt.AlignVCenter
            text: view.error ? view.error : (view.sending ? "Encrypting…" : view.notice)
            textFormat: Text.PlainText
            wrapMode: Text.WordWrap
            color: view.error ? Commons.Color.urgent : Commons.Color.accent
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
          // The legend wraps instead of eliding, so its end can be read without
          // widening the window. preferredWidth 0 is what makes that work inside a
          // RowLayout: the row then never reserves the legend's full single-line
          // width, the button takes what it needs and the keycaps wrap into the rest.
          Flow {
            objectName: "legendFlow"
            visible: !parent.hasStatus
            Layout.fillWidth: true
            Layout.preferredWidth: 0
            Layout.alignment: Qt.AlignVCenter
            spacing: Style.space(10)
            Repeater {
              model: view.legendKeys
              delegate: Row {
                required property var modelData
                spacing: Style.space(5)
                KeyCap { label: modelData.key; foreground: view.fg }
                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  text: modelData.does
                  textFormat: Text.PlainText
                  color: view.dim
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }
              }
            }
          }
          Button {
            Layout.alignment: Qt.AlignBottom
            text: "?"
            tooltipText: "Every shortcut"
            selected: view.helpOpen
            onClicked: { view.helpOpen = !view.helpOpen; view.pickerOpen = false; view.emojiPickerOpen = false; view.emojiTarget = null }
          }
        }
      }

      Rectangle {
        visible: view.railShown
        Layout.fillHeight: true
        implicitWidth: 1
        color: view.hairline
      }
      // Built only while it is shown: with telemetry off there is nothing here to keep up to date.
      Loader {
        id: railLoader
        Layout.fillHeight: true
        Layout.preferredWidth: view.railWidth
        Behavior on Layout.preferredWidth { NumberAnimation { duration: view.ms(140); easing.type: Easing.OutCubic } }
        active: view.railShown
        visible: active
        sourceComponent: TelemetryRail {
          hud: view
          opacity: 0
          Component.onCompleted: opacity = 1
          Behavior on opacity { NumberAnimation { duration: view.ms(200); easing.type: Easing.OutCubic } }
        }
      }
    }

  }
}
