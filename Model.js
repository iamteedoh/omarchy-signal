// SPDX-License-Identifier: GPL-3.0-or-later
// Pure helpers shared by Service.qml and BarWidget.qml. No Qt imports and no
// .pragma library (node would choke on it), so the
// same file runs under node for the unit tests (see tests/qml).


// Characters that must never reach a Text element even in PlainText mode:
// C0/C1 controls, bidi overrides/isolates, BOM and the private-use plane a
// remote sender could use to draw fake UI glyphs. Mirrors
// lib/omarchy_signal/sanitize.py.
var CONTROL_RE = /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\u00ad\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069\ufeff\ue000-\uf8ff\u{F0000}-\u{FFFFD}\u{100000}-\u{10FFFD}]/gu

function cleanText(value, maxLength) {
  if (value === null || value === undefined) return ""
  var s = String(value).replace(/\r\n?/g, "\n").replace(CONTROL_RE, "")
  var limit = maxLength || 4000
  if (s.length > limit) s = s.substring(0, limit)
  return s
}

function singleLine(value, maxLength) {
  return cleanText(value, maxLength).replace(/\s*\n\s*/g, " ").trim()
}

// Parse one line of `omarchy-signal events` output. Returns null for anything
// that is not an {event, data} object.
function parseEventLine(line) {
  var s = String(line || "").trim()
  if (!s) return null
  if (s.length > 8 * 1024 * 1024) return null
  var obj
  try { obj = JSON.parse(s) } catch (e) { return null }
  if (!obj || typeof obj !== "object" || typeof obj.event !== "string") return null
  return { event: obj.event, data: (obj.data && typeof obj.data === "object" && !Array.isArray(obj.data)) ? obj.data : {} }
}

// Build the popup model for an incoming message event. Returns null when the
// bridge says not to notify (outgoing, muted, notifications off).
function toastFromMessage(data, previewEnabled) {
  if (!data || data.notify !== true) return null
  var key = typeof data.conversation === "string" ? data.conversation : ""
  if (!key) return null
  var sender = singleLine(data.senderName || data.sender || "Signal", 80)
  var convName = singleLine(data.conversationName || sender, 80)
  var title = data.isGroup ? (sender + " · " + convName) : sender
  var body = previewEnabled === false ? "New message" : singleLine(data.preview || data.text || "New message", 400)
  var attachments = Array.isArray(data.attachments) ? data.attachments.length : 0
  return {
    key: key,
    ts: typeof data.ts === "number" ? data.ts : 0,
    title: title,
    body: body,
    convName: convName,
    isGroup: data.isGroup === true,
    attachments: attachments
  }
}

// Build the popup model for an incoming reaction event. Returns null when the
// bridge says not to notify (outgoing, removed, muted, reaction notifications off).
function toastFromReaction(data, previewEnabled) {
  if (!data || data.notify !== true || data.removed === true) return null
  var key = typeof data.conversation === "string" ? data.conversation : ""
  if (!key) return null
  var sender = singleLine(data.senderName || data.sender || "Signal", 80)
  var convName = singleLine(data.conversationName || sender, 80)
  var title = data.isGroup ? (sender + " · " + convName) : sender
  var emoji = singleLine(data.emoji || "", 16)
  var fallback = emoji ? ("Reacted " + emoji + " to a message") : "New reaction"
  var body = previewEnabled === false ? "New reaction" : singleLine(data.preview || fallback, 400)
  return {
    key: key,
    ts: typeof data.ts === "number" ? data.ts : 0,
    title: title,
    body: body,
    convName: convName,
    isGroup: data.isGroup === true,
    attachments: 0
  }
}

// Sort conversations newest-first, unread first when the timestamps tie.
function sortConversations(list) {
  var arr = Array.isArray(list) ? list.slice() : []
  arr.sort(function(a, b) {
    var ta = a.lastTs || 0, tb = b.lastTs || 0
    if (tb !== ta) return tb - ta
    return (b.unread || 0) - (a.unread || 0)
  })
  return arr
}

function filterRows(rows, query) {
  var q = singleLine(query, 100).toLowerCase()
  if (!q) return rows
  return rows.filter(function(r) {
    return (r.name || "").toLowerCase().indexOf(q) >= 0 || (r.sub || "").toLowerCase().indexOf(q) >= 0
  })
}

function unreadLabel(total) {
  var n = Number(total) || 0
  if (n <= 0) return ""
  if (n > 99) return "99+"
  return String(n)
}

function relativeTime(tsMs, nowMs) {
  var ts = Number(tsMs) || 0
  if (!ts) return ""
  var now = Number(nowMs) || Date.now()
  var diff = Math.max(0, now - ts)
  var m = Math.floor(diff / 60000)
  if (m < 1) return "now"
  if (m < 60) return m + "m"
  var h = Math.floor(m / 60)
  if (h < 24) return h + "h"
  var d = Math.floor(h / 24)
  if (d < 7) return d + "d"
  return new Date(ts).toISOString().substring(0, 10)
}

// Omarchy's Do Not Disturb state file (~/.local/state/omarchy/notifications.json).
function parseDnd(text) {
  var obj
  try { obj = JSON.parse(String(text || "")) } catch (e) { return false }
  return !!(obj && typeof obj === "object" && obj.dnd === true)
}

var KEY_RE = /^(number|uuid|group|username):[A-Za-z0-9+/=_.\-]{1,120}$/

function isConversationKey(key) {
  return typeof key === "string" && KEY_RE.test(key)
}

// The argv used to launch the terminal client for a conversation. Always an
// array: it goes through execArgv, never through a shell string.
function tuiArgv(conversationKey) {
  var argv = ["omarchy-signal", "open"]
  if (isConversationKey(conversationKey)) argv.push(conversationKey)
  return argv
}

// ---------------------------------------------------------------- bridge wire
//
// The shell talks to the bridge the way the terminal client does: newline-
// delimited JSON on its private Unix socket (lib/omarchy_signal/protocol.py).
// Nothing here builds a command line; a request is an object the bridge
// validates against its own schema before any code runs on it.

var OP_RE = /^[A-Za-z]{1,32}$/

// One request line, or null when it could not be a valid one.
function requestLine(id, op, params) {
  if (typeof id !== "number" || !isFinite(id) || id <= 0) return null
  if (typeof op !== "string" || !OP_RE.test(op)) return null
  var msg = {}
  if (params && typeof params === "object") for (var k in params) if (k !== "id" && k !== "op") msg[k] = params[k]
  msg.id = id
  msg.op = op
  return JSON.stringify(msg) + "\n"
}

// One line from the bridge: {kind: "event", name, data}, {kind: "reply", id,
// ok, result, error, code}, or null for anything else.
function parseBridgeLine(line) {
  var s = String(line || "").trim()
  if (!s || s.charAt(0) !== "{") return null
  if (s.length > 8 * 1024 * 1024) return null
  var obj
  try { obj = JSON.parse(s) } catch (e) { return null }
  if (!obj || typeof obj !== "object" || Array.isArray(obj)) return null
  if (typeof obj.event === "string") {
    return { kind: "event", name: singleLine(obj.event, 40),
             data: (obj.data && typeof obj.data === "object" && !Array.isArray(obj.data)) ? obj.data : {} }
  }
  if (typeof obj.id === "number" && typeof obj.ok === "boolean") {
    return { kind: "reply", id: obj.id, ok: obj.ok, result: obj.result,
             error: singleLine(obj.error || "", 200), code: singleLine(obj.code || "", 40) }
  }
  return null
}

// Parameters for "send": a reply with an optional quote, attachments, and voiceNote flag.
// Attachments must be absolute paths; the bridge checks them again.
function sendParams(conversationKey, text, attachments, quote, voiceNote) {
  if (!isConversationKey(conversationKey)) return null
  var body = cleanText(text, 60000)
  var files = Array.isArray(attachments) ? attachments.filter(function(a) { return typeof a === "string" && a.charAt(0) === "/" && a.length < 4096 }).slice(0, 8) : []
  if (!body.trim() && files.length === 0) return null
  var p = { conversation: conversationKey, text: body, attachments: files }
  if (voiceNote === true && files.length === 1) p.voiceNote = true
  if (quote && typeof quote.ts === "number" && quote.ts > 0 && isConversationKey(quote.author)) {
    p.quoteTs = quote.ts
    p.quoteAuthor = quote.author
    p.quoteText = singleLine(quote.text || "", 200)
  }
  return p
}

function reactParams(conversationKey, ts, author, emojiText, remove) {
  if (!isConversationKey(conversationKey) || !isConversationKey(author)) return null
  if (typeof ts !== "number" || ts <= 0) return null
  var e = singleLine(emojiText, 16)
  if (!e) return null
  return { conversation: conversationKey, ts: ts, author: author, emoji: e, remove: remove === true }
}

// {op, params} for deleting one message. "For me" (deleteLocal) is local and
// sends nothing; "for everyone" (delete) is Signal's remote delete.
function deleteRequest(conversationKey, ts, everyone, sender) {
  if (!isConversationKey(conversationKey)) return null
  if (typeof ts !== "number" || ts <= 0) return null
  if (everyone) return { op: "delete", params: { conversation: conversationKey, ts: ts } }
  var p = { conversation: conversationKey, ts: ts }
  if (sender && isConversationKey(sender)) p.sender = sender
  return { op: "deleteLocal", params: p }
}

// Why a message cannot be deleted for everyone, or "" when it can: your own,
// not already deleted, and within Signal's one-day window unless it is in Note
// to Self. The bridge enforces the same rule (protocol.delete_for_everyone_refusal
// in lib/omarchy_signal/protocol.py); both are held to tests/vectors/model.json.
var DELETE_FOR_EVERYONE_MS = 24 * 60 * 60 * 1000

function deleteForEveryoneRefusal(row, nowMs, noteToSelf) {
  if (!row || row.outgoing !== true) return "you can only delete your own messages for everyone"
  if (row.deleted === true) return "that message is already deleted"
  if (noteToSelf !== true && nowMs - row.ts >= DELETE_FOR_EVERYONE_MS)
    return "Signal only allows delete for everyone within 24 hours of sending; delete it for me instead"
  return ""
}

// ---------------------------------------------------------------- presentation

// The letter drawn in a conversation's tile, the way Omarchy's notifications
// mark a source that has no icon.
function initial(name) {
  var s = singleLine(name, 80).replace(/^[\s+@#~\-_.()\[\]]+/, "")
  if (!s) return "#"
  var first = Array.from(s)[0]
  return first.toUpperCase()
}

function pad2(n) { return (n < 10 ? "0" : "") + n }

// Local calendar day, as a sortable key: the thread draws a separator where it changes.
function dayKey(tsMs) {
  var ts = Number(tsMs) || 0
  if (!ts) return ""
  var d = new Date(ts)
  return d.getFullYear() + "-" + pad2(d.getMonth() + 1) + "-" + pad2(d.getDate())
}

var WEEKDAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

function dayLabel(key, nowMs) {
  if (!key) return ""
  var now = new Date(Number(nowMs) || Date.now())
  if (key === dayKey(now.getTime())) return "Today"
  var y = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1)
  if (key === dayKey(y.getTime())) return "Yesterday"
  var parts = key.split("-")
  var then = new Date(Number(parts[0]), Number(parts[1]) - 1, Number(parts[2]))
  var days = Math.round((new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime() - then.getTime()) / 86400000)
  if (days > 0 && days < 7) return WEEKDAYS[then.getDay()]
  return key
}

function clockTime(tsMs) {
  var ts = Number(tsMs) || 0
  if (!ts) return ""
  var d = new Date(ts)
  return pad2(d.getHours()) + ":" + pad2(d.getMinutes())
}

// The delivery mark after a message's time, the same as the terminal client's.
function tickText(status) {
  var ticks = { sending: "◌ sending", sent: "✓", delivered: "✓✓", read: "✓✓", viewed: "✓✓", failed: "✗ failed" }
  return Object.prototype.hasOwnProperty.call(ticks, status) ? ticks[status] : ""
}

// "👍 2  ❤️" from the bridge's {sender: emoji} map.
function reactionSummary(reactions) {
  if (!reactions || typeof reactions !== "object") return ""
  var order = [], count = {}
  for (var k in reactions) {
    var e = singleLine(reactions[k], 16)
    if (!e) continue
    if (!(e in count)) { count[e] = 0; order.push(e) }
    count[e] += 1
  }
  return order.map(function(e) { return count[e] > 1 ? e + " " + count[e] : e }).join("  ")
}

// Grouped reaction pills [{emoji, count, label, senders, mine, tooltip}] so each
// reaction emoji can show who reacted on hover and toggle your own reaction.
function reactionGroups(reactions, reactionNames, account) {
  if (!reactions || typeof reactions !== "object") return []
  var names = (reactionNames && typeof reactionNames === "object") ? reactionNames : {}
  var mineKey = typeof account === "string" && account ? ("number:" + account) : ""
  var order = [], byEmoji = {}
  for (var k in reactions) {
    if (!Object.prototype.hasOwnProperty.call(reactions, k)) continue
    var e = singleLine(reactions[k], 16)
    if (!e) continue
    var rawName = Object.prototype.hasOwnProperty.call(names, k) ? names[k] : ""
    var isMine = (mineKey !== "" && k === mineKey) || rawName === "You"
    var who = rawName ? singleLine(rawName, 80)
      : (isMine ? "You" : singleLine(String(k).replace(/^(number|uuid|username):/, ""), 80))
    if (!who) who = "?"
    if (!(e in byEmoji)) {
      byEmoji[e] = { emoji: e, count: 0, senders: [], mine: false }
      order.push(e)
    }
    var g = byEmoji[e]
    g.count += 1
    if (isMine) {
      g.mine = true
      g.senders.unshift(who)
    } else {
      g.senders.push(who)
    }
  }
  return order.map(function(e) {
    var g = byEmoji[e]
    return {
      emoji: g.emoji,
      count: g.count,
      label: g.count > 1 ? g.emoji + " " + g.count : g.emoji,
      senders: g.senders,
      mine: g.mine,
      tooltip: g.emoji + "  " + g.senders.join(", ")
    }
  })
}

function parseReactionGroups(jsonStr) {
  if (typeof jsonStr !== "string" || !jsonStr || jsonStr === "[]") return []
  try {
    var arr = JSON.parse(jsonStr)
    return Array.isArray(arr) ? arr : []
  } catch (e) {
    return []
  }
}

// True when version a is a release newer than b ("0.10.0" > "0.9.3").
function versionNewer(a, b) {
  var pa = /^(\d{1,4})\.(\d{1,4})\.(\d{1,5})$/.exec(String(a || "")), pb = /^(\d{1,4})\.(\d{1,4})\.(\d{1,5})$/.exec(String(b || ""))
  if (!pa || !pb) return false
  for (var i = 1; i <= 3; i++) {
    if (Number(pa[i]) !== Number(pb[i])) return Number(pa[i]) > Number(pb[i])
  }
  return false
}

// Disappearing-message timers, the ones Signal's own clients offer (seconds).
var TIMERS = [
  { seconds: 0, label: "Off" }, { seconds: 30, label: "30s" }, { seconds: 300, label: "5m" },
  { seconds: 3600, label: "1h" }, { seconds: 8 * 3600, label: "8h" }, { seconds: 86400, label: "1d" },
  { seconds: 7 * 86400, label: "1w" }, { seconds: 28 * 86400, label: "4w" }
]

// "30s", "5m", "2h", "1d", "4w" for a timer in seconds; "" when it is off or not a sane number.
function timerLabel(seconds) {
  var n = Number(seconds)
  if (!isFinite(n) || n <= 0 || n > 366 * 86400) return ""
  n = Math.floor(n)
  var units = [["w", 604800], ["d", 86400], ["h", 3600], ["m", 60]]
  for (var i = 0; i < units.length; i++) {
    if (n >= units[i][1] && n % units[i][1] === 0) return (n / units[i][1]) + units[i][0]
  }
  return n + "s"
}

// The timer of one conversation, out of the bridge's "conversations" answer.
function timerOf(conversations, key) {
  var list = Array.isArray(conversations) ? conversations : []
  for (var i = 0; i < list.length; i++) {
    if (list[i] && list[i].key === key) {
      var n = Number(list[i].expiration)
      return isFinite(n) && n > 0 ? Math.floor(n) : 0
    }
  }
  return 0
}

// The link preview card of a message (the first one Signal sent), flattened
// for a ListModel row. Empty fields when there is none or it is not a web link.
function previewOf(m) {
  var none = { previewUrl: "", previewTitle: "", previewText: "", previewHost: "", previewImage: "" }
  var list = m && Array.isArray(m.previews) ? m.previews : []
  var p = list.length > 0 && list[0] && typeof list[0] === "object" ? list[0] : null
  if (!p) return none
  var url = openableUrl(p.url)
  if (!/^https?:\/\//i.test(url)) return none
  var auth = (/^https?:\/\/([^\/?#]+)/i.exec(url) || [])[1] || ""
  if (!auth || auth.indexOf("@") >= 0) return none
  var host = ""
  if (auth.charAt(0) === "[") {
    var end = auth.indexOf("]")
    if (end <= 1) return none
    host = auth.substring(1, end)
  } else {
    host = auth.split(":")[0]
  }
  if (!host) return none
  var img = p.image && typeof p.image.path === "string" && p.image.path.charAt(0) === "/"
    && /^image\//.test(p.image.contentType || "") ? p.image.path : ""
  var title = singleLine(p.title || "", 200)
  if (!title && !img) return none
  return { previewUrl: url, previewTitle: title || host, previewText: singleLine(p.description || "", 300),
           previewHost: singleLine(host.toLowerCase(), 120), previewImage: img }
}

function isAudioAttachment(a) {
  if (!a || typeof a.path !== "string" || a.path.charAt(0) !== "/") return false
  if (a.voiceNote === true) return true
  var ct = String(a.contentType || "").toLowerCase()
  if (/^audio\//.test(ct)) return true
  return ct === "application/octet-stream" && /\.(aac|m4a|mp3|ogg|oga|opus|wav|flac|amr)$/i.test(String(a.filename || a.path))
}

function isVideoAttachment(a) {
  if (!a || typeof a.path !== "string" || a.path.charAt(0) !== "/") return false
  var ct = String(a.contentType || "").toLowerCase()
  if (/^video\//.test(ct)) return true
  return ct === "application/octet-stream" && /\.(mp4|m4v|mov|webm|mkv|ogv)$/i.test(String(a.filename || a.path))
}

function sizeLabel(bytes) {
  var n = Number(bytes) || 0
  if (n <= 0) return ""
  if (n >= 1048576) return (n / 1048576).toFixed(1) + " MB"
  if (n >= 1024) return Math.round(n / 1024) + " KB"
  return n + " B"
}

// Rows for the message list of a conversation window, oldest first. Every
// field is a string, number or boolean: the rows go into a ListModel.
function threadRows(rows, limit, account) {
  var list = Array.isArray(rows) ? rows.slice(-(limit || 60)) : []
  var prevSender = null, prevDay = ""
  return list.map(function(m) {
    var body = cleanText(m.body || "", 4000)
    var atts = Array.isArray(m.attachments) ? m.attachments : []
    if (m.deleted) { body = "This message was deleted"; atts = [] }
    var image = "", imageW = 0, imageH = 0
    var audio = "", audioName = "", audioVoiceNote = false, audioSize = 0
    var video = "", videoName = "", videoW = 0, videoH = 0, videoSize = 0
    for (var i = 0; i < atts.length; i++) {
      var a = atts[i]
      if (!a || typeof a.path !== "string" || a.path.charAt(0) !== "/") continue
      if (!image && /^image\//.test(a.contentType || "")) {
        image = a.path
        imageW = Number(a.width) || 0
        imageH = Number(a.height) || 0
      } else if (!audio && isAudioAttachment(a)) {
        audio = a.path
        audioVoiceNote = a.voiceNote === true
        audioName = audioVoiceNote ? "Voice message" : singleLine(a.filename || "Audio message", 80)
        audioSize = Number(a.size) || 0
      } else if (!video && isVideoAttachment(a)) {
        video = a.path
        videoName = singleLine(a.filename || "Video", 80)
        videoW = Number(a.width) || 0
        videoH = Number(a.height) || 0
        videoSize = Number(a.size) || 0
      }
    }
    var filesText = atts.map(function(a) { return singleLine((a && a.filename) || "attachment", 80) }).join(", ")
    var ts = typeof m.ts === "number" ? m.ts : 0
    var outgoing = m.outgoing === true
    var sender = typeof m.sender === "string" ? m.sender : ""
    var day = dayKey(ts)
    // A run of messages from one person on one day shows the name once.
    var runKey = (outgoing ? "me" : sender) + "|" + day
    var firstOfRun = runKey !== prevSender
    prevSender = runKey
    var newDay = day !== prevDay
    prevDay = day
    var pv = m.deleted ? previewOf(null) : previewOf(m)
    return {
      ts: ts,
      who: outgoing ? "You" : singleLine(m.senderName || "?", 80),
      sender: sender,
      outgoing: outgoing,
      body: body,
      filesText: filesText,
      image: image,
      imageW: imageW,
      imageH: imageH,
      audio: audio,
      audioName: audioName,
      audioVoiceNote: audioVoiceNote,
      audioSize: audioSize,
      video: video,
      videoName: videoName,
      videoW: videoW,
      videoH: videoH,
      videoSize: videoSize,
      status: singleLine(m.status || "", 20),
      tick: tickText(m.status),
      expiresIn: timerLabel(m.expiresIn),
      edited: m.edited === true,
      deleted: m.deleted === true,
      quote: singleLine(m.quoteText || "", 200),
      reactions: reactionSummary(m.reactions),
      reactionsJson: JSON.stringify(reactionGroups(m.reactions, m.reactionNames, account)),
      day: day,
      newDay: newDay,
      firstOfRun: firstOfRun,
      time: clockTime(ts),
      previewUrl: pv.previewUrl,
      previewTitle: pv.previewTitle,
      previewText: pv.previewText,
      previewHost: pv.previewHost,
      previewImage: pv.previewImage
    }
  })
}

// Links in message text, the same rule as lib/omarchy_signal/links.py (held to
// the shared vectors in tests/vectors/model.json): http, https and mailto only,
// trailing prose punctuation dropped, a ")" kept only when it closes a "(" in
// the URL. Everything else in the message stays plain text.
var URL_START_RE = /(?:https?:\/\/|mailto:)/ig
var URL_BODY_RE = /^[^\s<>"'`\x00-\x1f\x7f]{1,2048}/
var URL_TRAIL = ".,;:!?)]}'\"»”’"

function wordChar(ch) {
  if (!ch) return false
  if (/[A-Za-z0-9_@]/.test(ch)) return true
  return ch.charCodeAt(0) > 127 && ch.toLowerCase() !== ch.toUpperCase()
}

function count(s, ch) { return s.split(ch).length - 1 }

// [{start, end, url}] in UTF-16 offsets into `text`.
function findUrls(text) {
  var s = String(text || "")
  var out = []
  URL_START_RE.lastIndex = 0
  var m
  while ((m = URL_START_RE.exec(s)) !== null) {
    var start = m.index
    if (start > 0 && wordChar(s.charAt(start - 1))) continue
    var body = URL_BODY_RE.exec(s.substring(start + m[0].length))
    if (!body) continue
    var url = m[0] + body[0]
    URL_START_RE.lastIndex = start + url.length
    while (url.length > 0 && URL_TRAIL.indexOf(url.charAt(url.length - 1)) >= 0) {
      if (url.charAt(url.length - 1) === ")" && count(url, "(") >= count(url, ")")) break
      url = url.substring(0, url.length - 1)
    }
    if (url.length < 8) continue
    out.push({ start: start, end: start + url.length, url: url })
  }
  return out
}

function escapeHtml(s) {
  return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;").replace(/'/g, "&#39;")
}

// Rich text for a message body whose URLs are links, or "" when it has none
// (the caller then keeps PlainText). Only the URLs become markup: every other
// character is escaped, and newlines and runs of spaces are kept as written.
function linkHtml(text, linkColor) {
  var s = String(text || "")
  var spans = findUrls(s)
  if (spans.length === 0) return ""
  var color = /^#[0-9A-Fa-f]{3,8}$/.test(String(linkColor || "")) ? String(linkColor) : ""
  var html = ""
  var at = 0
  for (var i = 0; i < spans.length; i++) {
    html += escapeHtml(s.substring(at, spans[i].start))
    var label = escapeHtml(spans[i].url)
    html += '<a href="' + escapeHtml(spans[i].url) + '">'
      + (color ? '<span style="color:' + color + '">' + label + "</span>" : label) + "</a>"
    at = spans[i].end
  }
  html += escapeHtml(s.substring(at))
  return '<span style="white-space:pre-wrap">' + html.replace(/\n/g, "<br>") + "</span>"
}

// The URL to open for a link the user clicked, or "" for anything that is not
// one of the links linkHtml made.
function openableUrl(href) {
  var u = String(href || "")
  if (!/^(https?:\/\/|mailto:)/i.test(u) || u.length > 2048) return ""
  if (/[\s<>"'`\x00-\x1f\x7f]/.test(u)) return ""
  return u
}

// Turn a contact or group display name into a clean, space-free file/folder
// slug using underscores (e.g. "Note to Self" -> "Note_to_Self").
function contactFileSlug(name) {
  var s = singleLine(name, 80)
  if (!s) return ""
  s = s.replace(/[\\/:*?"<>|]+/g, "_")
       .replace(/\s+/g, "_")
       .replace(/_+/g, "_")
       .replace(/^[_.]+|[_.]+$/g, "")
  if (s.length > 60) s = s.slice(0, 60).replace(/_+$/, "")
  return s
}

// Build a default saved clip stem: "<Contact_Name>_voice-YYYY-MM-DD-HHMMSS" or
// "<Contact_Name>_video-YYYY-MM-DD-HHMMSS" (falls back without prefix if unnamed).
function recordingClipName(contactName, kind, now) {
  var d = now instanceof Date ? now : new Date()
  var stamp = d.getFullYear() + "-" + pad2(d.getMonth() + 1) + "-" + pad2(d.getDate())
            + "-" + pad2(d.getHours()) + pad2(d.getMinutes()) + pad2(d.getSeconds())
  var tag = kind === "video" ? "video" : "voice"
  var slug = contactFileSlug(contactName)
  return (slug ? (slug + "_") : "") + tag + "-" + stamp
}

// Compute the default save folder for a clip: "<baseDir>/<Contact_Name>" when
// perContactFolder is enabled (avoiding duplicate nesting), else "<baseDir>".
function recordingSaveFolder(baseDir, contactName, perContactFolder) {
  var base = String(baseDir || "~/Signal Recordings").trim().replace(/\/+$/, "") || "~/Signal Recordings"
  if (!perContactFolder) return base
  var slug = contactFileSlug(contactName)
  if (!slug) return base
  var suffix = "/" + slug
  if (base.length >= suffix.length && base.slice(base.length - suffix.length) === suffix) return base
  return base + suffix
}

// Strip a trailing "/<Contact_Name>" when saving a new base default directory.
function stripContactFolder(dir, contactName) {
  var clean = String(dir || "").trim().replace(/\/+$/, "")
  if (!clean) return clean
  var slug = contactFileSlug(contactName)
  if (!slug) return clean
  var suffix = "/" + slug
  if (clean.length > suffix.length && clean.slice(clean.length - suffix.length) === suffix) {
    return clean.slice(0, clean.length - suffix.length) || "~"
  }
  return clean
}

if (typeof module !== "undefined") {
  module.exports = {
    cleanText: cleanText,
    singleLine: singleLine,
    parseEventLine: parseEventLine,
    toastFromMessage: toastFromMessage,
    toastFromReaction: toastFromReaction,
    sortConversations: sortConversations,
    filterRows: filterRows,
    unreadLabel: unreadLabel,
    relativeTime: relativeTime,
    isConversationKey: isConversationKey,
    parseDnd: parseDnd,
    tuiArgv: tuiArgv,
    requestLine: requestLine,
    parseBridgeLine: parseBridgeLine,
    sendParams: sendParams,
    reactParams: reactParams,
    deleteRequest: deleteRequest,
    deleteForEveryoneRefusal: deleteForEveryoneRefusal,
    initial: initial,
    dayKey: dayKey,
    dayLabel: dayLabel,
    clockTime: clockTime,
    reactionSummary: reactionSummary,
    reactionGroups: reactionGroups,
    parseReactionGroups: parseReactionGroups,
    tickText: tickText,
    versionNewer: versionNewer,
    TIMERS: TIMERS,
    timerLabel: timerLabel,
    timerOf: timerOf,
    isAudioAttachment: isAudioAttachment,
    isVideoAttachment: isVideoAttachment,
    sizeLabel: sizeLabel,
    threadRows: threadRows,
    previewOf: previewOf,
    findUrls: findUrls,
    escapeHtml: escapeHtml,
    linkHtml: linkHtml,
    openableUrl: openableUrl,
    contactFileSlug: contactFileSlug,
    recordingClipName: recordingClipName,
    recordingSaveFolder: recordingSaveFolder,
    stripContactFolder: stripContactFolder
  }
}
