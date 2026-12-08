// SPDX-License-Identifier: GPL-3.0-or-later
// Run with: node --test tests/qml
const test = require("node:test")
const assert = require("node:assert/strict")
const path = require("path")
const M = require(path.join(__dirname, "..", "..", "Model.js"))

test("cleanText strips controls, bidi, private use and caps length", () => {
  assert.equal(M.cleanText("a\x1b[31mb‮c⁦d﻿ef\x9bg"), "a[31mbcdefg")
  assert.equal(M.cleanText("x\r\ny\rz"), "x\ny\nz")
  assert.equal(M.cleanText(null), "")
  assert.equal(M.cleanText(12), "12")
  assert.equal(M.cleanText("x".repeat(10), 3), "xxx")
  assert.equal(M.cleanText("a\u{F0C9A}b\u00adc"), "abc")     // supplementary private use (Nerd Font glyphs) and soft hyphen
  assert.equal(M.cleanText("Ünïcödé ✓ 日本語 🎉"), "Ünïcödé ✓ 日本語 🎉")
})

test("singleLine collapses newlines", () => {
  assert.equal(M.singleLine("  a \n  b\n\nc  "), "a b c")
})

test("parseEventLine accepts only {event, data}", () => {
  assert.deepEqual(M.parseEventLine('{"event":"unread","data":{"total":3}}'), { event: "unread", data: { total: 3 } })
  assert.deepEqual(M.parseEventLine('{"event":"x","data":[1]}'), { event: "x", data: {} })
  assert.equal(M.parseEventLine(""), null)
  assert.equal(M.parseEventLine("not json"), null)
  assert.equal(M.parseEventLine("[1,2]"), null)
  assert.equal(M.parseEventLine('{"data":{}}'), null)
  assert.equal(M.parseEventLine('{"event":5}'), null)
  assert.equal(M.parseEventLine("x".repeat(9 * 1024 * 1024)), null)
})

test("toastFromMessage honours notify flag and sanitises", () => {
  const data = { notify: true, conversation: "number:+15550002222", senderName: "Trin\x1b[0mity", conversationName: "Trinity",
                 preview: "hello\nworld", ts: 5, isGroup: false, attachments: [{}, {}] }
  const t = M.toastFromMessage(data, true)
  assert.equal(t.title, "Trin[0mity")
  assert.equal(t.body, "hello world")
  assert.equal(t.attachments, 2)
  assert.equal(M.toastFromMessage({ ...data, notify: false }), null)
  assert.equal(M.toastFromMessage({ ...data, conversation: 5 }), null)
  assert.equal(M.toastFromMessage(null), null)
  assert.equal(M.toastFromMessage(data, false).body, "New message")
  const g = M.toastFromMessage({ ...data, isGroup: true, conversationName: "Crew" }, true)
  assert.equal(g.title, "Trin[0mity · Crew")
})

test("toastFromReaction honours notify, removed, previewEnabled and sanitises", () => {
  const data = {
    notify: true, removed: false, conversation: "number:+15550002222",
    senderName: "Trin\x1b[0mity", conversationName: "Trinity",
    emoji: "🔥", preview: 'Reacted 🔥 to "hello\nworld"', ts: 5, isGroup: false
  }
  const t = M.toastFromReaction(data, true)
  assert.equal(t.title, "Trin[0mity")
  assert.equal(t.body, 'Reacted 🔥 to "hello world"')
  assert.equal(t.attachments, 0)
  assert.equal(M.toastFromReaction({ ...data, notify: false }, true), null)
  assert.equal(M.toastFromReaction({ ...data, removed: true }, true), null)
  assert.equal(M.toastFromReaction({ ...data, conversation: 5 }, true), null)
  assert.equal(M.toastFromReaction(null, true), null)
  assert.equal(M.toastFromReaction(data, false).body, "New reaction")
  assert.equal(M.toastFromReaction({ ...data, preview: "" }, true).body, "Reacted 🔥 to a message")
  const g = M.toastFromReaction({ ...data, isGroup: true, conversationName: "Crew" }, true)
  assert.equal(g.title, "Trin[0mity · Crew")
})

test("sortConversations newest first, unread breaks ties", () => {
  const out = M.sortConversations([{ key: "a", lastTs: 1 }, { key: "b", lastTs: 5 }, { key: "c", lastTs: 5, unread: 2 }])
  assert.deepEqual(out.map(c => c.key), ["c", "b", "a"])
  assert.deepEqual(M.sortConversations(null), [])
})

test("filterRows and unreadLabel", () => {
  const rows = [{ name: "Trinity", sub: "+1555" }, { name: "Neo", sub: "" }]
  assert.equal(M.filterRows(rows, "TRIN").length, 1)
  assert.equal(M.filterRows(rows, "1555").length, 1)
  assert.equal(M.filterRows(rows, "").length, 2)
  assert.equal(M.unreadLabel(0), "")
  assert.equal(M.unreadLabel(7), "7")
  assert.equal(M.unreadLabel(150), "99+")
  assert.equal(M.unreadLabel("x"), "")
})

test("relativeTime", () => {
  const now = 1_700_000_000_000
  assert.equal(M.relativeTime(now - 10_000, now), "now")
  assert.equal(M.relativeTime(now - 5 * 60_000, now), "5m")
  assert.equal(M.relativeTime(now - 3 * 3_600_000, now), "3h")
  assert.equal(M.relativeTime(now - 2 * 86_400_000, now), "2d")
  assert.equal(M.relativeTime(0, now), "")
})

test("tuiArgv never produces a shell string and validates keys", () => {
  assert.deepEqual(M.tuiArgv("number:+15550002222"), ["omarchy-signal", "open", "number:+15550002222"])
  assert.deepEqual(M.tuiArgv("number:+1; rm -rf ~"), ["omarchy-signal", "open"])
  assert.deepEqual(M.tuiArgv("$(evil)"), M.tuiArgv(""))
})

test("requestLine writes one JSON line and cannot be steered by its parameters", () => {
  assert.equal(M.requestLine(7, "history", { conversation: "number:+1", limit: 60 }),
    '{"conversation":"number:+1","limit":60,"id":7,"op":"history"}\n')
  // A parameter may not replace the id or the op, whatever a caller passes in.
  assert.deepEqual(JSON.parse(M.requestLine(7, "markRead", { id: 99, op: "shutdown", conversation: "number:+1" })),
    { conversation: "number:+1", id: 7, op: "markRead" })
  // Text with newlines stays one line: the bridge reads a request per line.
  const line = M.requestLine(1, "send", { text: "a\nb\r\n{\"op\":\"shutdown\"}" })
  assert.equal(line.split("\n").length, 2)
  assert.equal(line.endsWith("\n"), true)
  for (const op of ["", "shut down", "a;b", "x".repeat(40), null, 5]) assert.equal(M.requestLine(1, op, {}), null)
  for (const id of [0, -1, NaN, "1", null]) assert.equal(M.requestLine(id, "status", {}), null)
  assert.equal(M.requestLine(1, "status"), '{"id":1,"op":"status"}\n')
})

test("parseBridgeLine tells events from replies and rejects the rest", () => {
  assert.deepEqual(M.parseBridgeLine('{"event":"unread","data":{"total":3}}'), { kind: "event", name: "unread", data: { total: 3 } })
  assert.deepEqual(M.parseBridgeLine('{"event":"x","data":[1]}'), { kind: "event", name: "x", data: {} })
  assert.deepEqual(M.parseBridgeLine('{"event":"x"}'), { kind: "event", name: "x", data: {} })
  assert.deepEqual(M.parseBridgeLine('{"id":4,"ok":true,"result":[1,2]}'),
    { kind: "reply", id: 4, ok: true, result: [1, 2], error: "", code: "" })
  assert.deepEqual(M.parseBridgeLine('{"id":4,"ok":false,"error":"no\\u001b[31m such\\nmessage","code":"invalid"}'),
    { kind: "reply", id: 4, ok: false, result: undefined, error: "no[31m such message", code: "invalid" })
  for (const junk of ["", "not json", "[1]", "42", '"str"', "null", '{"id":"4","ok":true}', '{"id":4}', '{"ok":true}', '{"event":5}'])
    assert.equal(M.parseBridgeLine(junk), null, junk)
})

test("sendParams carries attachments and quotes safely", () => {
  assert.deepEqual(M.sendParams("number:+1", "hi", ["/home/u/a.png", "relative.png", 5], { ts: 12, author: "number:+2", text: "q\nx" }),
    { conversation: "number:+1", text: "hi", attachments: ["/home/u/a.png"], quoteTs: 12, quoteAuthor: "number:+2", quoteText: "q x" })
  assert.equal(M.sendParams("number:+1", "  ", []), null)
  assert.deepEqual(M.sendParams("number:+1", "", ["/x/y.jpg"]), { conversation: "number:+1", text: "", attachments: ["/x/y.jpg"] })
  assert.equal(M.sendParams("bad key", "hi", []), null)
  assert.equal(M.sendParams("number:+1", "hi\x00there", []).text, "hithere")
  assert.equal("quoteTs" in M.sendParams("number:+1", "hi", [], { ts: 0, author: "number:+2" }), false)
  assert.equal("quoteTs" in M.sendParams("number:+1", "hi", [], { ts: 5, author: "not a key" }), false)
  assert.equal(M.sendParams("number:+1", "", Array.from({ length: 20 }, (_, i) => "/f/" + i)).attachments.length, 8)
})

test("reactParams and deleteRequest validate what they are given", () => {
  assert.deepEqual(M.reactParams("number:+1", 5, "number:+2", "🔥"),
    { conversation: "number:+1", ts: 5, author: "number:+2", emoji: "🔥", remove: false })
  assert.equal(M.reactParams("number:+1", 5, "number:+2", "🔥", true).remove, true)
  assert.equal(M.reactParams("number:+1", 0, "number:+2", "🔥"), null)
  assert.equal(M.reactParams("number:+1", 5, "x", "🔥"), null)
  assert.equal(M.reactParams("number:+1", 5, "number:+2", "\x1b"), null)

  assert.deepEqual(M.deleteRequest("number:+1", 5, false, "number:+2"),
    { op: "deleteLocal", params: { conversation: "number:+1", ts: 5, sender: "number:+2" } })
  assert.deepEqual(M.deleteRequest("number:+1", 5, false, ""), { op: "deleteLocal", params: { conversation: "number:+1", ts: 5 } })
  assert.deepEqual(M.deleteRequest("number:+1", 5, false, "$(id)"), { op: "deleteLocal", params: { conversation: "number:+1", ts: 5 } })
  assert.deepEqual(M.deleteRequest("number:+1", 5, true, "number:+2"), { op: "delete", params: { conversation: "number:+1", ts: 5 } })
  assert.equal(M.deleteRequest("bad key", 5, false), null)
  assert.equal(M.deleteRequest("number:+1", 0, true), null)
  assert.equal(M.deleteRequest("number:+1", "5", true), null)
})

test("what the views draw: initials, days, clock time, reactions, versions", () => {
  assert.equal(M.initial("trinity"), "T")
  assert.equal(M.initial("  +15550002222"), "1")
  assert.equal(M.initial("🐇 Rabbit"), "🐇")
  assert.equal(M.initial(""), "#")
  assert.equal(M.initial("\x1b\u202e"), "#")

  const noon = new Date(2026, 10, 12, 12, 0, 0).getTime()
  assert.equal(M.dayKey(noon), "2026-11-12")
  assert.equal(M.dayKey(0), "")
  assert.equal(M.dayLabel("2026-11-12", noon), "Today")
  assert.equal(M.dayLabel("2026-11-11", noon), "Yesterday")
  assert.equal(M.dayLabel("2026-11-09", noon), "Monday")
  assert.equal(M.dayLabel("2026-11-05", noon), "2026-11-05")       // a week or more: the date
  assert.equal(M.dayLabel("2026-11-20", noon), "2026-11-20")       // a clock set wrong: never "in the future" words
  assert.equal(M.dayLabel("", noon), "")
  assert.equal(M.clockTime(new Date(2026, 10, 12, 9, 5).getTime()), "09:05")
  assert.equal(M.clockTime(0), "")

  assert.equal(M.reactionSummary({ a: "👍", b: "👍", c: "❤️" }), "👍 2  ❤️")
  assert.equal(M.reactionSummary({ a: "🏳️‍🌈" }), "🏳️‍🌈")
  assert.equal(M.reactionSummary({ a: "\x1b" }), "")
  assert.equal(M.reactionSummary(null), "")

  const groups = M.reactionGroups(
    { "number:+15550002222": "👍", "number:+15550001111": "👍", "number:+15550003333": "🏳️‍🌈" },
    { "number:+15550002222": "Trin\x1bity", "number:+15550001111": "You", "number:+15550003333": "Morpheus" },
    "+15550001111"
  )
  assert.equal(groups.length, 2)
  assert.deepEqual(groups[0], { emoji: "👍", count: 2, label: "👍 2", senders: ["You", "Trinity"], mine: true, tooltip: "👍  You, Trinity" })
  assert.deepEqual(groups[1], { emoji: "🏳️‍🌈", count: 1, label: "🏳️‍🌈", senders: ["Morpheus"], mine: false, tooltip: "🏳️‍🌈  Morpheus" })
  assert.deepEqual(M.parseReactionGroups(JSON.stringify(groups)), groups)
  assert.deepEqual(M.parseReactionGroups(""), [])
  assert.deepEqual(M.parseReactionGroups("not-json"), [])
  // Fallback names when reactionNames is absent.
  const fallback = M.reactionGroups({ "number:+15550001111": "❤️", "number:+15550002222": "❤️" }, null, "+15550001111")
  assert.equal(fallback[0].tooltip, "❤️  You, +15550002222")
  assert.equal(fallback[0].mine, true)

  // Disappearing-message timers
  assert.deepEqual(M.TIMERS.map(function(t) { return t.seconds }), [0, 30, 300, 3600, 28800, 86400, 604800, 2419200])
  assert.deepEqual([30, 300, 3600, 28800, 86400, 604800, 2419200, 90, 7200].map(M.timerLabel), ["30s", "5m", "1h", "8h", "1d", "1w", "4w", "90s", "2h"])
  assert.deepEqual([0, -5, "x", null, 1e12].map(M.timerLabel), ["", "", "", "", ""])
  assert.equal(M.timerOf([{ key: "a", expiration: 30 }, { key: "b" }], "a"), 30)
  assert.equal(M.timerOf([{ key: "a", expiration: 30 }, { key: "b" }], "b"), 0)
  assert.equal(M.timerOf([{ key: "a", expiration: "evil" }], "a"), 0)
  assert.equal(M.timerOf(null, "a"), 0)
  assert.equal(M.versionNewer("0.10.0", "0.9.9"), true)
  assert.equal(M.versionNewer("0.5.0", "0.5.0"), false)
  assert.equal(M.versionNewer("0.4.9", "0.5.0"), false)
  for (const junk of ["", "1.2", "v1.2.3", "1.2.3; rm", null]) assert.equal(M.versionNewer(junk, "0.0.1"), false)
})

test("parseDnd reads Omarchy's state file", () => {
  assert.equal(M.parseDnd('{"version":3,"dnd":true}'), true)
  assert.equal(M.parseDnd('{"version":3,"dnd":false}'), false)
  assert.equal(M.parseDnd(""), false)
  assert.equal(M.parseDnd("garbage"), false)
  assert.equal(M.parseDnd('{"dnd":"true"}'), false)
})

test("tickText matches the terminal client", () => {
  assert.equal(M.tickText("sending"), "◌ sending"); assert.equal(M.tickText("sent"), "✓")
  assert.equal(M.tickText("delivered"), "✓✓"); assert.equal(M.tickText("read"), "✓✓")
  assert.equal(M.tickText("failed"), "✗ failed"); assert.equal(M.tickText(""), ""); assert.equal(M.tickText("toString"), "")
})

test("threadRows normalises history rows", () => {
  const day1 = new Date(2026, 10, 11, 23, 50).getTime(), day2 = new Date(2026, 10, 12, 0, 10).getTime()
  const rows = M.threadRows([
    { ts: day1, senderName: "Trin\x1bity", sender: "number:+2", body: "hi", attachments: [{ filename: "a.png", contentType: "image/png", path: "/p/a.png", width: 640, height: 400 }], reactions: { "number:+1": "👍" } },
    { ts: day1 + 1000, senderName: "Trinity", sender: "number:+2", body: "again" },
    { ts: day2, senderName: "Trinity", sender: "number:+2", body: "next day", attachments: [{ filename: "x.png", contentType: "image/png", path: "relative.png" }] },
    { ts: day2 + 1000, outgoing: true, body: "x", deleted: true, status: "read", edited: true, quoteText: "hi", attachments: [{ filename: "gone.png", contentType: "image/png", path: "/p/gone.png" }] },
    "junk"
  ].filter(x => typeof x === "object"), 10)
  assert.equal(rows[0].who, "Trinity"); assert.equal(rows[0].image, "/p/a.png"); assert.equal(rows[0].reactions, "👍"); assert.equal(rows[0].filesText, "a.png")
  assert.deepEqual([rows[0].imageW, rows[0].imageH], [640, 400])       // the bubble is sized before the picture decodes
  assert.equal(rows[2].image, "")                                      // only an absolute path is ever loaded
  assert.equal(rows[3].body, "This message was deleted"); assert.equal(rows[3].who, "You"); assert.equal(rows[3].edited, true)
  assert.equal(rows[3].deleted, true); assert.equal(rows[0].deleted, false)
  assert.equal(rows[3].image, ""); assert.equal(rows[3].filesText, "") // a deleted message shows nothing it carried
  // Day separators and sender runs.
  assert.deepEqual(rows.map(r => r.newDay), [true, false, true, false])
  assert.deepEqual(rows.map(r => r.firstOfRun), [true, false, true, true])
  assert.equal(rows[0].day, "2026-11-11"); assert.equal(rows[2].day, "2026-11-12"); assert.equal(rows[0].time, "23:50")
  assert.equal(rows[3].tick, "✓✓"); assert.equal(rows[0].tick, "")
  assert.equal(M.threadRows([{ ts: day1, body: "x", expiresIn: 300 }])[0].expiresIn, "5m")
  assert.equal(M.threadRows([{ ts: day1, body: "x" }])[0].expiresIn, "")
  // Every field must be a flat value: the rows are stored in a ListModel.
  for (const r of rows) for (const k in r) assert.ok(["string", "number", "boolean"].includes(typeof r[k]), k)
  assert.deepEqual(M.threadRows(null), [])
})

test("Emoji.js converts after a space", () => {
  const E = require(path.join(__dirname, "..", "..", "Emoji.js"))
  // cursor positions are UTF-16 units, which is what a QML TextField uses
  assert.deepEqual(E.convertBeforeCursor("hey :D ", 7), { text: "hey 😃 ", cursor: 7 })
  assert.deepEqual(E.convertBeforeCursor("a :smile: ", 10), { text: "a 😄 ", cursor: 5 })
  assert.equal(E.convertBeforeCursor("see http://x/ ", 14), null)
  assert.equal(E.convertBeforeCursor("a :nope: ", 9), null)
  assert.equal(E.lookup("SMILE"), "😄")

  // Reaction emoji picker catalog and search.
  assert.ok(E.CATEGORIES.length >= 6)
  assert.ok(E.ALL.length >= 350)
  const uniqueGlyphs = new Set(E.ALL.map(x => x.glyph))
  assert.equal(uniqueGlyphs.size, E.ALL.length)
  assert.equal(E.filterEmoji("", "all").length, E.ALL.length)
  const food = E.filterEmoji("", "food")
  assert.ok(food.length > 20 && food.every(x => x.cat === "food"))
  assert.equal(E.filterEmoji("fire", "all")[0].glyph, "🔥")
  assert.equal(E.filterEmoji(":+1:", "all")[0].glyph, "👍")
  assert.equal(E.filterEmoji("heart eyes", "food")[0].glyph, "😍")
  // Any pasted custom emoji not in the table is offered first.
  const custom = E.filterEmoji("🏳️‍⚧️", "all")
  assert.equal(custom[0].glyph, "🏳️‍⚧️")
  assert.equal(custom[0].code, "custom")
  assert.equal(E.isCustomEmoji("🫶🏽"), true)
  assert.equal(E.isCustomEmoji("abc"), false)
  assert.equal(E.isCustomEmoji("🔥 👍"), false)
})

// The same cases the bridge's Python rule is tested against (tests/python/test_protocol_rpc.py),
// and the ones the sigdesk ports share.
test("shared vectors (tests/vectors/model.json) hold", () => {
  const V = require(path.join(__dirname, "..", "vectors", "model.json"))
  for (const c of V.cleanText) assert.equal(M.cleanText(c.in, c.max || undefined), c.out, JSON.stringify(c))
  for (const c of V.singleLine) assert.equal(M.singleLine(c.in, c.max || undefined), c.out, JSON.stringify(c))
  for (const c of V.isConversationKey) assert.equal(M.isConversationKey(c.in), c.out, JSON.stringify(c))
  for (const c of V.unreadLabel) assert.equal(M.unreadLabel(c.in), c.out, JSON.stringify(c))
  for (const c of V.relativeTime) assert.equal(M.relativeTime(c.ts, c.now), c.out, JSON.stringify(c))
  assert.deepEqual(M.sortConversations(V.sortConversations.in).map(c => c.key), V.sortConversations.out)
  assert.ok(V.deleteForEveryoneRefusal.length >= 5)
  for (const c of V.deleteForEveryoneRefusal)
    assert.equal(M.deleteForEveryoneRefusal({ ts: c.ts, outgoing: c.outgoing, deleted: c.deleted }, c.now, c.noteToSelf), c.out, c.name)
  for (const c of V.filterRows.cases) assert.deepEqual(M.filterRows(V.filterRows.rows, c.query).map(r => r.key), c.out, c.query)
  assert.ok(V.findUrls.length >= 10)
  for (const c of V.findUrls) assert.deepEqual(M.findUrls(c.in).map(u => u.url), c.out, JSON.stringify(c))
})

test("linkHtml links URLs and escapes everything else", () => {
  assert.equal(M.linkHtml("no links here", "#ff0000"), "")
  assert.equal(M.linkHtml("", "#ff0000"), "")
  const h = M.linkHtml("<b>hi</b> & see https://example.com/a?x=1&y=2.\nnext  line", "#ff0000")
  assert.equal(h, '<span style="white-space:pre-wrap">&lt;b&gt;hi&lt;/b&gt; &amp; see '
    + '<a href="https://example.com/a?x=1&amp;y=2"><span style="color:#ff0000">https://example.com/a?x=1&amp;y=2</span></a>'
    + ".<br>next  line</span>")
  // A colour that is not a plain hex value is dropped rather than written into the style.
  assert.ok(!M.linkHtml("https://a.example", "red;background:url(x)").includes("red"))
  // Markup in the text never becomes markup, even next to a link.
  const evil = M.linkHtml('https://a.example/"><img src=x> <a href="javascript:x">y</a>', "#000")
  assert.ok(!evil.includes("<img") && !evil.includes('<a href="javascript'))
  assert.equal((evil.match(/<a /g) || []).length, 1)
})

test("openableUrl accepts only the links linkHtml makes", () => {
  assert.equal(M.openableUrl("https://example.com/a"), "https://example.com/a")
  assert.equal(M.openableUrl("mailto:neo@example.org"), "mailto:neo@example.org")
  assert.equal(M.openableUrl("javascript:alert(1)"), "")
  assert.equal(M.openableUrl("file:///etc/passwd"), "")
  assert.equal(M.openableUrl("-https://x.example"), "")
  assert.equal(M.openableUrl("https://a.example/ b"), "")
  assert.equal(M.openableUrl(""), "")
})

test("previewOf flattens the first web link preview for a thread row", () => {
  const m = { previews: [{ url: "https://Example.com/post", title: "Post\ntitle", description: "About‮ it",
                           image: { path: "/home/u/.local/share/signal-cli/attachments/abc", contentType: "image/jpeg" } }] }
  assert.deepEqual(M.previewOf(m), { previewUrl: "https://Example.com/post", previewTitle: "Post title",
    previewText: "About it", previewHost: "example.com", previewImage: "/home/u/.local/share/signal-cli/attachments/abc" })
  const empty = { previewUrl: "", previewTitle: "", previewText: "", previewHost: "", previewImage: "" }
  assert.deepEqual(M.previewOf({}), empty)
  assert.deepEqual(M.previewOf(null), empty)
  assert.deepEqual(M.previewOf({ previews: [{ url: "javascript:alert(1)", title: "x" }] }), empty)
  assert.deepEqual(M.previewOf({ previews: [{ url: "mailto:a@b.example", title: "x" }] }), empty)
  assert.deepEqual(M.previewOf({ previews: [{ url: "https://trusted.example:pw@attacker.example/", title: "x" }] }), empty)
  assert.deepEqual(M.previewOf({ previews: [{ url: "https://[broken.example/", title: "x" }] }), empty)
  assert.equal(M.previewOf({ previews: [{ url: "https://mastodon.social/@user", title: "u" }] }).previewHost, "mastodon.social")
  // A picture outside an absolute path, or not an image, is not shown; a missing title falls back to the site.
  const p = M.previewOf({ previews: [{ url: "https://a.example/x", image: { path: "/p", contentType: "text/html" } }] })
  assert.deepEqual(p, empty)
  assert.equal(M.previewOf({ previews: [{ url: "https://a.example/x", image: { path: "/p", contentType: "image/png" } }] }).previewTitle, "a.example")
  // Rows carry the fields, and a deleted message carries none.
  const rows = M.threadRows([{ ts: 1, body: "x", ...m }, { ts: 2, deleted: true, ...m }])
  assert.equal(rows[0].previewTitle, "Post title")
  assert.equal(rows[1].previewUrl, "")
})

test("the thread delegate declares every field threadRows produces", () => {
  // A row field with no matching required property reads as undefined in the
  // delegate, and qmlcheck does not catch it.
  const fs = require("fs")
  const qml = fs.readFileSync(path.join(__dirname, "..", "..", "ConversationView.qml"), "utf8")
  const start = qml.indexOf("delegate: Item {\n            id: row")
  assert.ok(start > 0, "thread delegate not found")
  const head = qml.slice(start, qml.indexOf("readonly property var message", start))
  const declared = new Set([...head.matchAll(/required property \w+ (\w+)/g)].map(m => m[1]))
  const [row] = M.threadRows([{ ts: 1, body: "x" }])
  for (const key of Object.keys(row)) assert.ok(declared.has(key), `delegate is missing required property ${key}`)
})

test("threadRows extracts audio and video attachments and sendParams carries voiceNote", () => {
  const rows = M.threadRows([
    { ts: 10, outgoing: true, attachments: [{ filename: "voice.m4a", contentType: "audio/aac", path: "/p/voice.m4a", size: 4096, voiceNote: true }] },
    { ts: 20, attachments: [{ filename: "song.mp3", contentType: "audio/mpeg", path: "/p/song.mp3", size: 2097152 }] },
    { ts: 30, attachments: [{ filename: "clip.mp4", contentType: "video/mp4", path: "/p/clip.mp4", width: 1280, height: 720, size: 5242880 }] },
    { ts: 40, attachments: [{ filename: "bad.mp4", contentType: "video/mp4", path: "relative.mp4" }] }
  ], 10)
  assert.equal(rows[0].audio, "/p/voice.m4a")
  assert.equal(rows[0].audioName, "Voice message")
  assert.equal(rows[0].audioVoiceNote, true)
  assert.equal(rows[0].audioSize, 4096)
  assert.equal(rows[1].audio, "/p/song.mp3")
  assert.equal(rows[1].audioName, "song.mp3")
  assert.equal(rows[1].audioVoiceNote, false)
  assert.equal(rows[2].video, "/p/clip.mp4")
  assert.equal(rows[2].videoName, "clip.mp4")
  assert.deepEqual([rows[2].videoW, rows[2].videoH, rows[2].videoSize], [1280, 720, 5242880])
  assert.equal(rows[3].video, "")
  assert.equal(M.sizeLabel(500), "500 B")
  assert.equal(M.sizeLabel(4096), "4 KB")
  assert.equal(M.sizeLabel(2097152), "2.0 MB")
  const sp = M.sendParams("number:+15550002222", "", ["/p/voice.m4a"], null, true)
  assert.equal(sp.voiceNote, true)
  const sp2 = M.sendParams("number:+15550002222", "", ["/p/a.m4a", "/p/b.m4a"], null, true)
  assert.equal(sp2.voiceNote, undefined)
})

test("contactFileSlug, recordingClipName, and per-contact recording folders", () => {
  assert.equal(M.contactFileSlug("Note to Self"), "Note_to_Self")
  assert.equal(M.contactFileSlug("Madeline Villar"), "Madeline_Villar")
  assert.equal(M.contactFileSlug("  Family / Kids : Home  "), "Family_Kids_Home")
  assert.equal(M.contactFileSlug("..."), "")

  const fixed = new Date(2026, 11, 6, 16, 18, 9)
  assert.equal(M.recordingClipName("Madeline Villar", "voice", fixed), "Madeline_Villar_voice-2026-12-06-161809")
  assert.equal(M.recordingClipName("Note to Self", "video", fixed), "Note_to_Self_video-2026-12-06-161809")
  assert.equal(M.recordingClipName("", "video", fixed), "video-2026-12-06-161809")

  assert.equal(M.recordingSaveFolder("~/Signal Recordings/Videos", "Madeline Villar", true), "~/Signal Recordings/Videos/Madeline_Villar")
  assert.equal(M.recordingSaveFolder("~/Signal Recordings/Videos/Madeline_Villar", "Madeline Villar", true), "~/Signal Recordings/Videos/Madeline_Villar")
  assert.equal(M.recordingSaveFolder("~/Signal Recordings/Videos", "Madeline Villar", false), "~/Signal Recordings/Videos")
  assert.equal(M.stripContactFolder("~/Signal Recordings/Videos/Madeline_Villar", "Madeline Villar"), "~/Signal Recordings/Videos")
  assert.equal(M.stripContactFolder("~/Videos", "Madeline Villar"), "~/Videos")
})
