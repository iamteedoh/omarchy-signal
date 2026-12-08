# SPDX-License-Identifier: GPL-3.0-or-later
"""``omarchy-signal`` command line entry point."""

from __future__ import annotations

import argparse
import asyncio
import re
import contextlib
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

from . import __version__
from .client import BridgeClient, BridgeError, BridgeUnavailable
from .config import Config, Paths
from .sanitize import clean_text


def _paths() -> Paths:
    return Paths()


async def _with_client(fn, *, subscribe: bool = False):
    client = BridgeClient(_paths())
    try:
        hello = await client.connect()
        if subscribe:
            await client.request("subscribe")
        return await fn(client, hello)
    finally:
        await client.close()


def _print_json(obj) -> None:
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def _safe_print(text: str) -> None:
    """Everything printed to a terminal from remote data goes through here."""
    sys.stdout.write(clean_text(text) + "\n")


# ----------------------------------------------------------------------------- commands

def cmd_tui(args) -> int:
    from .tui import run_tui
    return run_tui(Config.load(_paths()), _paths(), initial=args.conversation or "", new=bool(args.new))


def cmd_send(args) -> int:
    text = args.message
    if text is None and not sys.stdin.isatty():
        text = sys.stdin.read()
    if text is None and not args.attachment:
        print("omarchy-signal send: give a message with -m, on stdin, or an attachment with -a", file=sys.stderr)
        return 2

    async def go(client, hello):
        res = await client.request("resolve", query=args.recipient)
        if "key" not in res:
            names = ", ".join(c["name"] for c in res.get("candidates", []))
            raise BridgeError(f"ambiguous recipient; candidates: {names}", "invalid")
        params = dict(conversation=res["key"], text=text or "",
                      attachments=[str(Path(a).expanduser()) for a in (args.attachment or [])])
        if args.quote_ts:
            params.update(quoteTs=args.quote_ts, quoteAuthor=args.quote_author or "", quoteText=args.quote_text or "")
        result = await client.request("send", **params)
        if args.json:
            _print_json({"conversation": res["key"], **result})
        else:
            print(f"sent to {clean_text(res['name'], single_line=True)} (ts {result['ts']}, {result['status']})")
        return 0 if result.get("status") == "sent" else 1
    return _run(go)


def cmd_react(args) -> int:
    async def go(client, hello):
        res = await client.request("resolve", query=args.conversation)
        if "key" not in res:
            raise BridgeError("ambiguous conversation", "invalid")
        await client.request("react", conversation=res["key"], ts=args.ts, author=args.author, emoji=args.emoji,
                             remove=bool(args.remove))
        if args.json:
            _print_json({"ok": True})
        return 0
    return _run(go)


def cmd_delete(args) -> int:
    """Delete one message. For me by default, which is local and sends nothing;
    --everyone is Signal's remote delete and works on your own messages only."""
    async def go(client, hello):
        res = await client.request("resolve", query=args.conversation)
        if "key" not in res:
            raise BridgeError("ambiguous conversation", "invalid")
        if args.everyone:
            await client.request("delete", conversation=res["key"], ts=args.ts)
        else:
            await client.request("deleteLocal", conversation=res["key"], ts=args.ts, sender=args.sender or "")
        if args.json:
            _print_json({"ok": True})
        return 0
    return _run(go)


def cmd_delete_chat(args) -> int:
    """Delete a conversation from this computer. Nothing is sent: it stays on
    your phone, and the chat comes back if another message arrives in it."""
    async def go(client, hello):
        res = await client.request("resolve", query=args.conversation)
        if "key" not in res:
            raise BridgeError("ambiguous conversation", "invalid")
        out = await client.request("deleteConversation", conversation=res["key"])
        if args.json:
            _print_json({"ok": True, "messages": out.get("messages", 0)})
        else:
            print(f"deleted {out.get('messages', 0)} message(s) from this computer")
        return 0
    return _run(go)


def cmd_ls_files(args) -> int:
    """JSON listing of one directory for the window's attachment picker:
    folders first, then files newest first; hidden entries skipped."""
    import json as _json
    from .pathcomplete import Candidate, complete
    directory = os.path.expanduser(args.dir or "~")
    if not os.path.isdir(directory):
        print("[]")
        return 1
    _, cands = complete(directory.rstrip("/") + "/", limit=2000)
    rows = []
    for c in cands:
        try:
            st = os.stat(c.path)
        except OSError:
            continue
        rows.append({"name": c.name.rstrip("/"), "path": c.path, "isDir": c.is_dir, "kind": c.kind,
                     "size": 0 if c.is_dir else st.st_size, "mtime": int(st.st_mtime)})
    rows.sort(key=lambda r: (0 if r["isDir"] else 1, r["name"].lower() if r["isDir"] else -r["mtime"]))
    _print_json({"dir": directory, "parent": os.path.dirname(directory.rstrip("/")) or "/", "rows": rows[:500]})
    return 0


def cmd_paste(args) -> int:
    """For a paste in the shell's text fields: what the clipboard (or, with
    --primary, the selection) holds, read through wl-paste with a size and time
    limit. The shell never reads a clipboard offer itself: Qt reads one whole,
    however big, on the GUI thread.

    Prints ``{"paths": [...]}`` for files copied in a file manager or a picture
    (saved where the bridge may read it), ``{"text": "..."}`` for text, and
    ``{}`` when there is nothing usable or it did not arrive in time."""
    from . import clipboard
    out: dict = {}
    try:
        offered = clipboard.types(primary=args.primary)
        paths: list[str] = []
        if args.files and not args.primary:
            paths = clipboard.copied_files(offered)
            if not paths:
                mime = clipboard.image_type(offered)
                if mime:
                    paths = [str(clipboard.paste_image(clipboard.pasted_dir(_paths().data_dir), mime))]
        if paths:
            out = {"paths": paths, "path": paths[0]}
        elif clipboard.has_text(offered):
            text = clipboard.paste_text(primary=args.primary, max_chars=args.max_chars)
            if text:
                out = {"text": text}
    except (clipboard.ClipboardError, OSError) as exc:
        print(f"omarchy-signal: {exc}", file=sys.stderr)
    _print_json(out)
    return 0


def cmd_float_window(args) -> int:
    """Float, size and centre the Hyprland window with the given title (used by
    the shell for detached conversation windows; window rules proved flaky)."""
    import json as _json
    import time as _time
    hyprctl = shutil.which("hyprctl")
    if not hyprctl:
        return 1
    wanted = args.title
    address = ""
    for _ in range(40):
        try:
            clients = _json.loads(subprocess.run([hyprctl, "clients", "-j"], capture_output=True, text=True, timeout=5, check=False).stdout or "[]")
        except ValueError:
            clients = []
        for c in clients:
            if c.get("class") == "org.quickshell" and (c.get("title") == wanted or c.get("initialTitle") == wanted):
                address = c.get("address", "")
                floating = c.get("floating", False)
                break
        if address:
            break
        _time.sleep(0.05)
    if not address:
        return 1
    w, h = max(320, args.width), max(240, args.height)
    # Clamp to the focused monitor's logical work area so a tall telemetry
    # default never runs off a smaller laptop screen.
    try:
        mons = _json.loads(subprocess.run([hyprctl, "monitors", "-j"], capture_output=True, text=True, timeout=5, check=False).stdout or "[]")
        mon = next((m for m in mons if m.get("focused")), mons[0] if mons else None)
    except (ValueError, IndexError):
        mon = None
    if mon:
        scale = float(mon.get("scale") or 1.0) or 1.0
        mw = int(round((mon.get("width") or 0) / scale))
        mh = int(round((mon.get("height") or 0) / scale))
        if mw > 400:
            w = min(w, max(420, min(mw - 48, int(round(mw * 0.90)))))
        if mh > 360:
            h = min(h, max(340, min(mh - 72, int(round(mh * 0.85)))))
    if not re.fullmatch(r"0x[0-9a-f]+", address):
        return 1
    win = f'address:{address}'

    def dispatch(lua: str) -> None:
        # Hyprland ≥ 0.55 takes Lua dispatchers; the classic "setfloating address:…" form is refused.
        subprocess.run([hyprctl, "dispatch", lua], capture_output=True, timeout=5, check=False)

    if not floating:
        dispatch(f'hl.dsp.window.float({{ window = "{win}", action = "toggle" }})')
    dispatch(f'hl.dsp.window.resize({{ window = "{win}", x = {w}, y = {h} }})')
    dispatch(f'hl.dsp.window.center({{ window = "{win}" }})')
    if args.offset:
        # Cascade: the n-th window sits a little down and right of the last, so
        # several chats parked together (scratchpad) stay individually clickable.
        step = 36 * max(0, min(args.offset, 12))
        if mon:
            mx, my = int(mon.get("x", 0)), int(mon.get("y", 0))
            mw, mh = int(mon.get("width", 0) / max(0.01, float(mon.get("scale", 1)))), int(mon.get("height", 0) / max(0.01, float(mon.get("scale", 1))))
            x = mx + max(0, (mw - w) // 2 + step)
            y = my + max(0, (mh - h) // 2 + step)
            dispatch(f'hl.dsp.window.move({{ window = "{win}", x = {x}, y = {y} }})')
    dispatch(f'hl.dsp.focus({{ window = "{win}" }})')
    return 0


def _find_window(title: str) -> dict | None:
    import json as _json
    hyprctl = shutil.which("hyprctl")
    if not hyprctl:
        return None
    try:
        clients = _json.loads(subprocess.run([hyprctl, "clients", "-j"], capture_output=True, text=True, timeout=5, check=False).stdout or "[]")
    except ValueError:
        return None
    for c in clients:
        if c.get("class") == "org.quickshell" and (c.get("title") == title or c.get("initialTitle") == title):
            return c
    return None


def cmd_raise_window(args) -> int:
    """Bring one detached conversation window to the front and focus it, also
    when it is parked in the scratchpad (focusing shows that workspace)."""
    c = _find_window(args.title)
    hyprctl = shutil.which("hyprctl")
    if not c or not hyprctl or not re.fullmatch(r"0x[0-9a-f]+", str(c.get("address", ""))):
        return 1
    win = f'address:{c["address"]}'
    for lua in (f'hl.dsp.focus({{ window = "{win}" }})',
                f'hl.dsp.window.alter_zorder({{ window = "{win}", mode = "top" }})'):
        subprocess.run([hyprctl, "dispatch", lua], capture_output=True, timeout=5, check=False)
    return 0


def cmd_window(args) -> int:
    """Open a conversation in its own window (Quickshell), detached from the client."""
    key = ""
    if args.conversation and re.fullmatch(r"(number|uuid|group|username):[A-Za-z0-9+/=_.\-]{1,120}", args.conversation):
        key = args.conversation
    elif args.conversation:
        async def go(client, hello):
            res = await client.request("resolve", query=args.conversation)
            if "key" not in res:
                raise BridgeError("ambiguous conversation", "invalid")
            return res["key"]
        try:
            key = asyncio.run(_with_client(go))
        except BridgeError as exc:
            print(f"omarchy-signal: {exc}", file=sys.stderr)
            return 1
    exe = shutil.which("omarchy-shell")
    if not exe:
        print("omarchy-shell not found", file=sys.stderr)
        return 1
    res = subprocess.run([exe, "iamteedoh.signal", "window", key], capture_output=True, text=True, timeout=5, check=False)
    if res.returncode != 0 or "ok" not in res.stdout:
        print("the shell did not open a window (is the Signal plugin enabled?)", file=sys.stderr)
        return 1
    return 0


def cmd_conversations(args) -> int:
    async def go(client, hello):
        convs = await client.request("conversations", includeArchived=bool(args.all))
        if args.json:
            _print_json(convs)
            return 0
        for c in convs:
            badge = f"[{c['unread']}]" if c.get("unread") else "   "
            _safe_print(f"{badge:>5} {c['name'][:32]:<32} {c['key']}")
        return 0
    return _run(go)


def cmd_contacts(args) -> int:
    async def go(client, hello):
        if args.refresh:
            await client.request("refresh")
        contacts = await client.request("contacts")
        groups = await client.request("groups")
        if args.json:
            _print_json({"contacts": contacts, "groups": groups})
            return 0
        for c in contacts:
            _safe_print(f"  {c['displayName'][:32]:<32} {c.get('number') or c.get('username') or c.get('uuid')}")
        for g in groups:
            _safe_print(f"  {g['name'][:32]:<32} group:{g['groupId']}")
        return 0
    return _run(go)


def cmd_history(args) -> int:
    async def go(client, hello):
        res = await client.request("resolve", query=args.conversation)
        if "key" not in res:
            raise BridgeError("ambiguous conversation", "invalid")
        msgs = await client.request("history", conversation=res["key"], limit=args.limit)
        if args.json:
            _print_json(msgs)
            return 0
        from datetime import datetime
        for m in msgs:
            when = datetime.fromtimestamp(m["ts"] / 1000).strftime("%Y-%m-%d %H:%M")
            who = "you" if m["outgoing"] else m["senderName"]
            body = m["body"] or ("[" + ", ".join(a.get("filename", "attachment") for a in m.get("attachments", [])) + "]" if m.get("attachments") else "")
            _safe_print(f"{when}  {who:>16}  {body}")
        return 0
    return _run(go)


def cmd_status(args) -> int:
    async def go(client, hello):
        status = await client.request("status")
        # Only what an earlier check found: `status` never goes to the network itself.
        from . import update
        found = update.cached(_paths().state_dir)
        status["update"] = found.to_json() if found else {"current": __version__, "latest": None, "available": False, "checkedAt": 0, "error": ""}
        if args.json:
            _print_json(status)
            return 0
        print(f"bridge      : running (v{status['version']}, up {status['uptime']}s)")
        print(f"signal-cli  : {'connected' if status['connected'] else 'not running'}")
        if status["linked"]:
            print("account     : linked")
        elif status.get("accountsKnown", True):
            print("account     : NOT LINKED, run `omarchy-signal link`")
        else:
            # signal-cli is up but has not said which accounts exist yet: not the same as "no account".
            print("account     : checking (signal-cli is still starting)")
        print(f"unread      : {status['unread']}")
        print(f"history     : {'on' if status['historyEnabled'] else 'off'}")
        print(f"notifications: {status['notifications']}")
        if status.get("error"):
            print(f"last error  : {clean_text(status['error'], single_line=True)}")
        if status["update"]["available"]:
            print(f"update      : {status['update']['latest']} is available, update with `omarchy plugin update iamteedoh.signal`")
        return 0 if status["connected"] else 1
    return _run(go)


def cmd_events(args) -> int:
    """Stream bridge events as JSON lines. The Quickshell plugin runs this."""
    async def go():
        stop = asyncio.Event()

        def on_event(name, data):
            _print_json({"event": name, "data": data})

        async def watch_parent():
            # The shell (or whoever started us) is our reason to exist. If it
            # dies, or crashes and restarts, we would linger holding a socket;
            # notice being reparented and leave.
            parent = os.getppid()
            while not stop.is_set():
                await asyncio.sleep(2)
                if os.getppid() != parent:
                    stop.set()
                    return

        watcher = asyncio.create_task(watch_parent())

        while not stop.is_set():
            client = BridgeClient(_paths(), on_event=on_event)
            try:
                hello = await client.connect()
                await client.request("subscribe")
                _print_json({"event": "unread", "data": {"total": hello.get("unread", 0)}})
                await asyncio.wait([asyncio.ensure_future(client.closed.wait()), asyncio.ensure_future(stop.wait())],
                                   return_when=asyncio.FIRST_COMPLETED)
            except BridgeUnavailable as exc:
                _print_json({"event": "status", "data": {"connected": False, "linked": False, "error": str(exc).split(";")[0]}})
                if args.once:
                    return 1
                await asyncio.sleep(3)
            finally:
                await client.close()
            if args.once or stop.is_set():
                break
            _print_json({"event": "status", "data": {"connected": False, "linked": False, "error": "bridge connection lost"}})
            await asyncio.sleep(1)
        watcher.cancel()
        return 0
    try:
        return asyncio.run(go())
    except (KeyboardInterrupt, BrokenPipeError):
        return 0


def cmd_mark_read(args) -> int:
    async def go(client, hello):
        res = await client.request("resolve", query=args.conversation)
        if "key" not in res:
            raise BridgeError("ambiguous conversation", "invalid")
        result = await client.request("markRead", conversation=res["key"])
        if args.json:
            _print_json(result)
        return 0
    return _run(go)


def cmd_link(args) -> int:
    from . import kitty, qr

    async def go(client, hello):
        # signal-cli reports itself ready before it has said which accounts
        # exist, and until then "not linked" only means "not known yet". Wait
        # for the real answer rather than offer a QR code to a linked computer.
        status = hello
        for _ in range(40):
            if status.get("linked") or status.get("accountsKnown", True):
                break
            await asyncio.sleep(0.5)
            status = await client.request("status")
        if status.get("linked") and not args.force:
            print("an account is already linked; pass --force to link another")
            return 1
        cfg = Config.load(_paths())
        res = await client.request("link", deviceName=args.name or cfg.device_name)
        uri = res["uri"]
        qr_rows = max(5, min(40, args.qr_size)) if args.qr_size else cfg.qr_rows
        print("Open Signal on your phone → Settings → Linked devices → Link new device, then scan:\n")
        style = args.qr_style or cfg.qr_style
        if args.text:
            style = "half"
        shown = ""
        if style in ("auto", "shell"):
            try:
                png_path = qr.qr_png_file(uri, _paths().run_dir)
                if qr.shell_show_qr(png_path):
                    shown = "shell"
                    print("  The QR code is on your screen (Omarchy shell). Esc hides it; the link keeps waiting.")
                    print("  Prefer it in the terminal? Ctrl-C and rerun with --qr-style image (or half).")
            except qr.QrUnavailable:
                shown = ""
        if not shown and style in ("auto", "image") and sys.stdout.isatty() and kitty.terminal_supports_graphics():
            try:
                import fcntl, struct, termios
                packed = fcntl.ioctl(sys.stdout.fileno(), termios.TIOCGWINSZ, b"\x00" * 8)
                rows_, cols_, xpix, ypix = struct.unpack("HHHH", packed)
                cell_w = max(1, xpix // max(1, cols_)) if xpix else 10
                cell_h = max(1, ypix // max(1, rows_)) if ypix else 20
                seq, cols, rows = qr.qr_image_sequence(uri, kitty.image_id_for(uri), cell_w=cell_w, cell_h=cell_h, rows=qr_rows)
                sys.stdout.write("  " + seq + "\n" * (rows + 1))
                sys.stdout.flush()
                shown = "image"
            except (qr.QrUnavailable, OSError):
                shown = ""
        if not shown:
            text_style = style if style in qr.TEXT_STYLES else "half"
            try:
                # Dark modules on a light background, as a scanner expects.
                for line in qr.qr_text_lines(uri, text_style):
                    print("  \x1b[48;2;255;255;255m\x1b[38;2;0;0;0m" + line + "\x1b[0m")
            except qr.QrUnavailable as exc:
                print(f"({exc}; paste this into another QR tool)\n{uri}")
        print()
        print("After the scan the phone shows nothing until the link completes; that usually takes")
        print("10–60 seconds while keys are exchanged and contacts sync. Pull down to refresh")
        print("Linked devices afterwards if the new device is not listed yet.\n")

        started = asyncio.get_running_loop().time()
        task = asyncio.ensure_future(client.request("linkFinish", timeout=620))
        frames = "◐◓◑◒"
        i = 0
        import atexit
        if shown == "shell":
            atexit.register(qr.shell_hide_qr)   # killed or crashed: never leave the popup on screen
        try:
            while not task.done():
                elapsed = int(asyncio.get_running_loop().time() - started)
                sys.stdout.write(f"\r  {frames[i % 4]} waiting for the phone… {elapsed:>3}s  (Ctrl-C cancels)")
                sys.stdout.flush()
                i += 1
                await asyncio.wait({task}, timeout=0.25)
        except (asyncio.CancelledError, KeyboardInterrupt):
            # Ctrl-C: tidy up quietly. The pending link simply expires; nothing
            # on the account has changed.
            task.cancel()
            with contextlib.suppress(BaseException):
                await asyncio.wait({task}, timeout=1)
            if not task.cancelled() and task.done():
                task.exception()
            if shown == "shell":
                qr.shell_hide_qr()
            sys.stdout.write("\r" + " " * 60 + "\r")
            print("  Linking cancelled. Nothing was changed; run `omarchy-signal link` again any time.")
            raise
        sys.stdout.write("\r" + " " * 60 + "\r")
        if shown == "shell":
            qr.shell_hide_qr()
        fin = task.result()
        if not fin.get("linked"):
            print("linking did not complete")
            return 1
        number = clean_text(fin.get("number", ""), single_line=True)
        print(f"  ✓ linked as {number or 'your account'}")
        # The bridge restarts signal-cli for the new account and pulls the
        # directory; show that instead of returning to a silent prompt.
        sys.stdout.write("  ◌ syncing contacts and groups…")
        sys.stdout.flush()
        contacts = groups = 0
        for tick in range(120):
            await asyncio.sleep(1)
            try:
                status = await client.request("status")
                if status.get("linked") and status.get("connected"):
                    contacts = len(await client.request("contacts"))
                    groups = len(await client.request("groups"))
                    if contacts or groups or tick > 30:
                        break
            except BridgeError:
                pass
            sys.stdout.write(".")
            sys.stdout.flush()
        print(f"\r  ✓ {contacts} contacts, {groups} groups synced" + " " * 20)
        print("\nAll set. Open the client with `omarchy-signal tui` or SUPER+SHIFT+G.")
        return 0
    return _run(go)


def cmd_demo(args) -> int:
    """Show a sample popup (nothing is sent or stored)."""
    async def go(client, hello):
        await client.request("demo", text=args.text or "", name=args.sender or "")
        print("demo popup sent to the shell")
        return 0
    return _run(go)


TERMINAL_ARGV = {
    # terminal -> argv prefix that sets the Wayland app id and runs a command
    "ghostty": ["ghostty", "--class=org.omarchy.signal", "-e"],
    "kitty": ["kitty", "--class", "org.omarchy.signal", "-e"],
    "wezterm": ["wezterm", "start", "--class", "org.omarchy.signal", "--"],
    "foot": ["foot", "--app-id=org.omarchy.signal", "--"],
    "alacritty": ["alacritty", "--class", "org.omarchy.signal", "-e"],
}


def cmd_open(args) -> int:
    """Open (or focus) the client in a terminal window. Used by the keybinding,
    the menu, the bar widget and the popup's "Open in terminal" button."""
    import shlex
    cfg = Config.load(_paths())
    me = os.path.realpath(sys.argv[0]) if sys.argv and sys.argv[0] else "omarchy-signal"
    tui = [me, "tui"] + (["--new"] if args.new else []) + ([args.conversation] if args.conversation else [])
    if cfg.terminal != "auto" and shutil.which(cfg.terminal):
        launch = TERMINAL_ARGV[cfg.terminal] + tui
        if shutil.which("uwsm-app"):
            launch = ["uwsm-app", "--"] + launch   # same session scoping Omarchy uses for every app
    else:
        launch = ["omarchy-launch-tui", "--app-id=org.omarchy.signal"] + tui
    focus = shutil.which("omarchy-launch-or-focus")
    if focus:
        # omarchy-launch-or-focus <app-id> <command string>: focuses a window
        # with that app id, else runs the command.
        os.execv(focus, [focus, "org.omarchy.signal", " ".join(shlex.quote(a) for a in launch)])
    os.execvp(launch[0], launch)
    return 0


def cmd_settings(args) -> int:
    """List, read or change settings. Live keys reach the running bridge and
    shell at once; the rest are flagged as needing a bridge restart."""
    from .config import RESTART_REQUIRED, SETTINGS, coerce_setting, save_config, setting_spec
    paths = _paths()
    cfg = Config.load(paths)
    as_json = bool(getattr(args, "json", False))
    if args.key is None:
        if as_json:
            items = [{**spec, "restart": bool(spec.get("restart")), "value": getattr(cfg, spec["key"])} for spec in SETTINGS]
            print(json.dumps({"configFile": str(paths.config_file), "items": items}, ensure_ascii=False))
            return 0
        section = None
        for spec in SETTINGS:
            if spec["section"] != section:
                section = spec["section"]
                print(f"\n{section}")
            value = getattr(cfg, spec["key"])
            flag = "  (restart)" if spec.get("restart") else ""
            print(f"  {spec['key']:<24} {str(value).lower() if isinstance(value, bool) else value}{flag}")
        print(f"\nchange one: omarchy-signal settings <key> <value>    file: {paths.config_file}")
        return 0
    spec = setting_spec(args.key)
    if spec is None:
        if as_json:
            print(json.dumps({"error": f"unknown setting: {args.key}"}))
        else:
            print(f"unknown setting: {args.key}", file=sys.stderr)
        return 2
    if args.value is None:
        value = getattr(cfg, args.key)
        if as_json:
            print(json.dumps({"key": args.key, "value": value, "restart": bool(spec.get("restart"))}, ensure_ascii=False))
        else:
            print(str(value).lower() if isinstance(value, bool) else value)
        return 0
    try:
        new = coerce_setting(args.key, args.value)
    except ValueError as exc:
        if as_json:
            print(json.dumps({"error": str(exc)}, ensure_ascii=False))
        else:
            print(f"omarchy-signal: {exc}", file=sys.stderr)
        return 2
    setattr(cfg, args.key, new)
    cfg = Config.from_dict({k: getattr(cfg, k) for k in cfg.__dataclass_fields__})   # re-run the clamps
    actual = getattr(cfg, args.key)
    save_config(cfg, paths)
    needs_restart = args.key in RESTART_REQUIRED
    if needs_restart:
        if as_json:
            print(json.dumps({"key": args.key, "value": actual, "restartRequired": True, "bridgeReloaded": False}, ensure_ascii=False))
        else:
            print(f"{args.key} = {str(actual).lower() if isinstance(actual, bool) else actual}")
            print("takes effect after: systemctl --user restart omarchy-signal")
        return 0

    reloaded = False
    pending: list[str] = []

    async def go(client, hello):
        nonlocal reloaded, pending
        res = await client.request("reloadConfig")
        reloaded = True
        pending = list(res.get("restartRequired") or [])
        return 0
    try:
        asyncio.run(_with_client(go))
    except BridgeUnavailable:
        reloaded = False
    if as_json:
        print(json.dumps({"key": args.key, "value": actual, "restartRequired": False,
                          "bridgeReloaded": reloaded, "pendingRestart": pending}, ensure_ascii=False))
    else:
        print(f"{args.key} = {str(actual).lower() if isinstance(actual, bool) else actual}")
        if not reloaded:
            print("(bridge not running; it will read the new value when it starts)")
        elif pending:
            print("pending a bridge restart: " + ", ".join(pending))
    return 0


def cmd_save_media(args) -> int:
    """Copy a recorded voice or video clip into a user-chosen folder under
    $HOME, optionally renaming it and/or updating the default recordings folder.

    Runs outside the bridge's ProtectHome=read-only sandbox so the user can save
    clips anywhere in their home directory (e.g. ~/Signal Recordings, ~/Videos).
    Never overwrites an existing file: if the target name exists, appends -2, -3…
    """
    import secrets
    from .config import save_config
    from .sanitize import InvalidAttachment, safe_attachment_path, safe_filename

    paths = _paths()
    cfg = Config.load(paths)

    def _fail(msg: str) -> int:
        if args.json:
            _print_json({"ok": False, "error": msg})
        else:
            print(f"omarchy-signal save-media: {msg}", file=sys.stderr)
        return 1

    # Optional delete mode: remove previously saved recording file(s) under $HOME
    # when the user chooses "Discard & delete file" from the preview bar.
    delete_targets = list(getattr(args, "delete", None) or [])
    if delete_targets:
        home = Path.home().resolve()
        allowed_exts = {".m4a", ".wav", ".mp4", ".mkv", ".webm", ".ogg", ".oga", ".opus", ".aac", ".mp3", ".mov"}
        deleted: list[str] = []
        for raw in delete_targets:
            try:
                p = Path(raw).expanduser()
                if not p.is_absolute():
                    p = home / p
                real = p.resolve(strict=False)
            except (OSError, RuntimeError) as exc:
                return _fail(f"invalid path: {exc}")
            if real == home or home not in real.parents:
                return _fail("refusing to delete files outside your home directory")
            if real.suffix.lower() not in allowed_exts:
                return _fail("refusing to delete non-media file")
            if real.is_symlink() or real.is_dir():
                return _fail("refusing to delete directory or symlink")
            if real.is_file():
                try:
                    real.unlink()
                    deleted.append(str(real))
                except OSError as exc:
                    return _fail(f"cannot delete file: {exc}")
        if args.json:
            _print_json({"ok": True, "deleted": deleted})
        else:
            for item in deleted:
                print(item)
        return 0

    if not args.source:
        return _fail("--source is required when saving a recording")

    try:
        src = safe_attachment_path(args.source, max_bytes=2 * 1024 * 1024 * 1024)
    except InvalidAttachment as exc:
        return _fail(str(exc))

    kind = (getattr(args, "kind", "") or "").strip().lower()
    if kind not in ("audio", "video"):
        kind = "video" if src.suffix.lower() in (".mp4", ".mkv", ".webm", ".mov", ".m4v") else "audio"

    default_for_kind = (cfg.video_recordings_dir if kind == "video" else cfg.audio_recordings_dir) or cfg.recordings_dir or "~/Signal Recordings"
    raw_dir = (args.dir or "").strip() or default_for_kind
    home = Path.home().resolve()
    try:
        expanded = Path(raw_dir).expanduser()
        if not expanded.is_absolute():
            expanded = home / expanded
        target_dir = expanded.resolve()
    except (OSError, RuntimeError) as exc:
        return _fail(f"invalid folder: {exc}")

    if target_dir != home and home not in target_dir.parents:
        return _fail("save folder must be inside your home directory")

    try:
        target_dir.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        return _fail(f"cannot create folder: {exc}")

    raw_name = (args.name or "").strip()
    ext = src.suffix.lower() if src.suffix and len(src.suffix) <= 10 else ""
    base = safe_filename(raw_name, fallback=src.stem or "recording")
    if ext and not base.lower().endswith(ext):
        base = f"{base}{ext}"

    stem = Path(base).stem or "recording"
    suffix = Path(base).suffix or ext
    dest = target_dir / f"{stem}{suffix}"
    n = 2
    while dest.exists() and n < 10000:
        dest = target_dir / f"{stem}-{n}{suffix}"
        n += 1

    tmp = target_dir / f".omarchy-signal-save-{os.getpid()}-{secrets.token_hex(4)}.tmp"
    try:
        shutil.copyfile(src, tmp)
        os.chmod(tmp, 0o644)
        os.replace(tmp, dest)
    except OSError as exc:
        with contextlib.suppress(OSError):
            tmp.unlink()
        return _fail(f"cannot save file: {exc}")

    if target_dir == home:
        display_dir = "~"
    else:
        display_dir = "~/" + str(target_dir.relative_to(home))

    default_updated = False
    if args.set_default:
        if kind == "video":
            cfg.video_recordings_dir = display_dir
        else:
            cfg.audio_recordings_dir = display_dir
        cfg = Config.from_dict({k: getattr(cfg, k) for k in cfg.__dataclass_fields__})
        save_config(cfg, paths)
        default_updated = True
        async def _reload(client, hello):
            await client.request("reloadConfig")
        with contextlib.suppress(BridgeUnavailable, BridgeError, OSError):
            asyncio.run(_with_client(_reload))

    if args.json:
        _print_json({
            "ok": True,
            "kind": kind,
            "path": str(dest),
            "filename": dest.name,
            "dir": display_dir,
            "defaultUpdated": default_updated,
        })
    else:
        print(str(dest))
    return 0


def cmd_bridge(args) -> int:
    from .bridge import main as bridge_main
    return bridge_main(["--stderr"] if args.stderr else [])


def _interactive() -> bool:
    return sys.stdin.isatty() and sys.stdout.isatty()


def cmd_update(args) -> int:
    """Check for a newer release, or update through Omarchy's own plugin
    updater. The plugin never fetches or installs code itself."""
    from . import update
    paths = _paths()
    info = update.InstallInfo.detect(state_dir=paths.state_dir)
    if args.check:
        if getattr(args, "if_due", False):
            # The shell's daily check: answered from the cache within a day, and never when switched off.
            result = update.check_if_due(info, paths.state_dir, enabled=Config.load(paths).update_check)
            if result is None:
                result = update.CheckResult(__version__, None, False, 0)
        else:
            result = update.check(info, current=__version__)
            update.store(paths.state_dir, result)      # what `status`, `doctor` and the shell show
        if args.json:
            _print_json({**result.to_json(), "install": info.kind, "how": update.advice(info)})
        elif result.error:
            print(f"omarchy-signal: {result.error}", file=sys.stderr)
        elif result.available:
            print(f"omarchy-signal {result.latest} is available (installed: {result.current}). Update with: {update.advice(info)}")
        else:
            print(f"omarchy-signal {result.current} is up to date" + ("" if result.latest else " (no releases published yet)"))
        return 1 if result.error else 0
    rc = 0
    try:
        if info.kind != "git":
            raise update.UpdateError(update.advice(info))
        argv = update.host_update_argv(yes=args.yes)
        print("Updating through Omarchy: " + " ".join(["omarchy"] + argv[1:]))
        # Omarchy shows the changes, asks, fast-forwards and validates. The
        # shell then notices the new files and refreshes the service (sync).
        rc = subprocess.run(argv, check=False).returncode
        if rc == 0:
            with contextlib.suppress(OSError):
                update.cache_file(paths.state_dir).unlink()
    except update.UpdateError as exc:
        print(f"omarchy-signal: {exc}", file=sys.stderr)
        rc = 1
    if args.then_tui:
        # Back to the client, in whatever version is now installed.
        if rc != 0:
            input("  Press Enter to go back to the client… ")
        exe = str(Path.home() / ".local/bin/omarchy-signal")
        os.execv(exe, [exe, "tui"])
    return rc


def cmd_sync(args) -> int:
    """Bring the pieces outside the plugin folder in line with it, quietly. The
    shell runs this after `omarchy plugin update` moved the plugin's files."""
    from . import sync
    result = sync.sync(Path(__file__).resolve().parents[2])
    if args.json:
        _print_json(result)
    else:
        for part in ("unit", "hook", "bindings", "bridge"):
            print(f"{part:<9}: {result[part]}")
    return 0


def cmd_doctor(args) -> int:
    paths = _paths()
    cfg = Config.load(paths)
    ok = True

    def check(label, good, hint=""):
        nonlocal ok
        ok = ok and bool(good)
        print(f"  [{'ok' if good else '!!'}] {label}" + (f"  → {hint}" if not good and hint else ""))

    print("omarchy-signal doctor")
    check("python ≥ 3.11", sys.version_info >= (3, 11), "install python")
    check(f"signal-cli on PATH ({cfg.signal_cli})", shutil.which(cfg.signal_cli) or Path(cfg.signal_cli).exists(),
          "omarchy pkg aur add signal-cli  (or signal-cli-native-bin)")
    check("qrencode (for linking)", shutil.which("qrencode"), "omarchy pkg add qrencode")
    check("ImageMagick (for image previews)", shutil.which("magick") or shutil.which("convert"), "omarchy pkg add imagemagick")
    check("wl-clipboard (for copy and paste)", shutil.which("wl-copy") and shutil.which("wl-paste"), "omarchy pkg add wl-clipboard")
    check("XDG_RUNTIME_DIR set", bool(os.environ.get("XDG_RUNTIME_DIR")))
    check(f"bridge socket {paths.socket}", paths.socket.exists(), "systemctl --user enable --now omarchy-signal")
    theme = paths.omarchy_theme_dir / "colors.toml"
    check(f"omarchy theme {theme}", theme.exists())
    unit = subprocess.run(["systemctl", "--user", "is-active", "omarchy-signal"], capture_output=True, text=True, check=False)
    check("systemd user unit active", unit.stdout.strip() == "active", "systemctl --user enable --now omarchy-signal")
    plugin = Path.home() / ".config/omarchy/plugins/iamteedoh.signal/manifest.json"
    check("Quickshell plugin installed", plugin.exists(), "./install.sh")
    try:
        async def go(client, hello):
            return hello
        hello = asyncio.run(_with_client(go))
        check("bridge answers", True)
        check("signal-cli connected", hello.get("connected"), "journalctl --user -u omarchy-signal")
        if hello.get("linked") or hello.get("accountsKnown", True):
            check("account linked", hello.get("linked"), "omarchy-signal link")
        else:
            print("  [..] account: signal-cli has not said which accounts exist yet; run doctor again in a moment")
    except BridgeUnavailable as exc:
        check("bridge answers", False, str(exc).split(";")[0])
    from . import update
    info = update.InstallInfo.detect(state_dir=paths.state_dir)
    how = {"git": "git checkout: update with `omarchy plugin update iamteedoh.signal`",
           "copy": "plain copy: Omarchy cannot update it; add it again with `omarchy plugin add`",
           "link": "developer link to a checkout", "none": "not installed"}[info.kind]
    print(f"  [..] plugin folder: {how}")
    found = update.cached(paths.state_dir)
    if found is not None and found.available:
        print(f"  [..] update: {found.latest} is available  → omarchy plugin update iamteedoh.signal")
    from .kitty import terminal_supports_graphics
    print(f"  [..] this terminal draws images: {'yes' if terminal_supports_graphics(probe=False) else 'no'}")
    default_term = ""
    try:
        default_term = subprocess.run(["omarchy-default-terminal"], capture_output=True, text=True, timeout=5, check=False).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        pass
    chosen = cfg.terminal if cfg.terminal != "auto" else (default_term or "unknown")
    good = any(t in chosen for t in ("ghostty", "kitty", "wezterm"))
    check(f"client terminal can draw images ({chosen})", good,
          "omarchy default terminal ghostty   (or terminal = \"ghostty\" in config.toml)")
    return 0 if ok else 1


def _run(fn) -> int:
    try:
        return asyncio.run(_with_client(fn))
    except BridgeUnavailable as exc:
        print(f"omarchy-signal: {exc}", file=sys.stderr)
        return 3
    except BridgeError as exc:
        print(f"omarchy-signal: {exc}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 0


# ----------------------------------------------------------------------------- parser

def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="omarchy-signal", description="Signal messenger for the Omarchy terminal and shell.")
    p.add_argument("--version", action="version", version=f"omarchy-signal {__version__}")
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("tui", help="open the terminal client")
    s.add_argument("conversation", nargs="?", help="contact name, number, group or conversation key to open")
    s.add_argument("--new", action="store_true", help="start with the contact picker open")
    s.set_defaults(fn=cmd_tui)

    s = sub.add_parser("open", help="open or focus the client in a terminal window")
    s.add_argument("conversation", nargs="?")
    s.add_argument("--new", action="store_true", help="start with the contact picker open (new conversation)")
    s.set_defaults(fn=cmd_open)

    s = sub.add_parser("send", help="send a message from the command line")
    s.add_argument("recipient", help="contact name, +number, username.NN or group:ID")
    s.add_argument("-m", "--message", help="message text (default: stdin)")
    s.add_argument("-a", "--attachment", action="append", help="file to attach (repeatable)")
    s.add_argument("--quote-ts", type=int, help="reply to the message with this timestamp")
    s.add_argument("--quote-author", help="conversation key of that message's author (number:+1…)")
    s.add_argument("--quote-text", help="its text, shown in the quote")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_send)

    s = sub.add_parser("delete", help="delete a message (for me by default)")
    s.add_argument("conversation")
    s.add_argument("ts", type=int, help="message timestamp")
    s.add_argument("--everyone", action="store_true", help="Signal's remote delete; your own messages only")
    s.add_argument("--sender", help="author key, when two messages share a timestamp")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_delete)

    s = sub.add_parser("delete-chat", help="delete a conversation from this computer")
    s.add_argument("conversation")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_delete_chat)

    s = sub.add_parser("react", help="react to a message")
    s.add_argument("conversation")
    s.add_argument("ts", type=int, help="message timestamp")
    s.add_argument("author", help="author key (number:+1…)")
    s.add_argument("emoji")
    s.add_argument("--remove", action="store_true")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_react)

    s = sub.add_parser("float-window", help=argparse.SUPPRESS)
    s.add_argument("title")
    s.add_argument("--width", type=int, default=720)
    s.add_argument("--height", type=int, default=640)
    s.add_argument("--offset", type=int, default=0, help="cascade step index")
    s.set_defaults(fn=cmd_float_window)

    s = sub.add_parser("raise-window", help=argparse.SUPPRESS)
    s.add_argument("title")
    s.set_defaults(fn=cmd_raise_window)

    s = sub.add_parser("ls-files", help=argparse.SUPPRESS)
    s.add_argument("dir", nargs="?")
    s.set_defaults(fn=cmd_ls_files)

    s = sub.add_parser("paste", help=argparse.SUPPRESS)
    s.add_argument("--primary", action="store_true", help="the selection (middle click) rather than the clipboard")
    s.add_argument("--files", action="store_true", help="copied files and pictures become attachments")
    s.add_argument("--max-chars", type=int, default=60000)
    s.set_defaults(fn=cmd_paste)

    s = sub.add_parser("update", help="check for a newer release, and update through `omarchy plugin update`")
    s.add_argument("--check", action="store_true", help="only say whether a newer release exists")
    s.add_argument("--yes", "-y", action="store_true", help="pass --yes to omarchy plugin update")
    s.add_argument("--json", action="store_true")
    s.add_argument("--then-tui", action="store_true", help=argparse.SUPPRESS)
    s.add_argument("--if-due", action="store_true", help=argparse.SUPPRESS)
    s.set_defaults(fn=cmd_update)

    s = sub.add_parser("sync", help=argparse.SUPPRESS)
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_sync)

    s = sub.add_parser("window", help="open a conversation in its own window, detached from the client")
    s.add_argument("conversation", nargs="?")
    s.set_defaults(fn=cmd_window)

    s = sub.add_parser("conversations", help="list conversations", aliases=["ls"])
    s.add_argument("--all", action="store_true", help="include archived")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_conversations)

    s = sub.add_parser("contacts", help="list contacts and groups")
    s.add_argument("--refresh", action="store_true", help="re-sync from Signal first")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_contacts)

    s = sub.add_parser("history", help="print a conversation")
    s.add_argument("conversation")
    s.add_argument("-n", "--limit", type=int, default=30)
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_history)

    s = sub.add_parser("mark-read", help="mark a conversation read (sends read receipts)")
    s.add_argument("conversation")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_mark_read)

    s = sub.add_parser("status", help="bridge and account status")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_status)

    s = sub.add_parser("events", help="stream the bridge's events as JSON lines")
    s.add_argument("--once", action="store_true", help="exit when the bridge disconnects")
    s.set_defaults(fn=cmd_events)

    s = sub.add_parser("link", help="link this computer to your Signal account (QR code)")
    s.add_argument("-n", "--name", help="device name shown in Signal")
    s.add_argument("--force", action="store_true")
    s.add_argument("--text", action="store_true", help="draw the QR code with block characters even if the terminal can show images")
    s.add_argument("--qr-size", type=int, metavar="ROWS", help="height of the image QR code in rows (default from config, 9)")
    s.add_argument("--qr-style", choices=["auto", "image", "shell", "half", "quad", "braille"],
                   help="auto: Omarchy shell popup, else an image in a graphics terminal, else half-block text")
    s.set_defaults(fn=cmd_link)

    s = sub.add_parser("settings", help="list or change settings (notifications, privacy, media, appearance)")
    s.add_argument("--json", action="store_true", help="output JSON for programmatic callers")
    s.add_argument("key", nargs="?")
    s.add_argument("value", nargs="?")
    s.set_defaults(fn=cmd_settings)

    s = sub.add_parser("save-media", help=argparse.SUPPRESS)
    s.add_argument("--source", default="", help="recorded audio or video file to save")
    s.add_argument("--delete", action="append", default=[], help="delete saved recording file(s) under $HOME")
    s.add_argument("--kind", choices=["audio", "video"], default="", help="media kind (audio or video) for default folder selection")
    s.add_argument("--dir", dest="dir", default="", help="destination folder under $HOME")
    s.add_argument("--name", default="", help="destination file name (with or without extension)")
    s.add_argument("--set-default", action="store_true", help="also set this folder as the default folder for this media kind")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_save_media)

    s = sub.add_parser("demo", help="show a sample notification popup (nothing is sent)")
    s.add_argument("text", nargs="?")
    s.add_argument("--from", dest="sender", help="name shown as the sender")
    s.set_defaults(fn=cmd_demo)

    s = sub.add_parser("bridge", help="run the bridge daemon in the foreground")
    s.add_argument("--stderr", action="store_true", help="log to stderr instead of the log file")
    s.set_defaults(fn=cmd_bridge)

    s = sub.add_parser("doctor", help="check the installation")
    s.set_defaults(fn=cmd_doctor)
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    return int(args.fn(args) or 0)


if __name__ == "__main__":
    sys.exit(main())
