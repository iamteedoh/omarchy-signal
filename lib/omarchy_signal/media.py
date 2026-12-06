# SPDX-License-Identifier: GPL-3.0-or-later
## Author: Tito Valentin
## Name of Program: omarchy-signal media
## Date Created: 2026-12-06
## Description: Audio waveform analysis, voice note recording (with pause/resume & telemetry), and video recording/compression/trimming for the chat window.
"""Audio/video helpers for the bridge:

* :func:`audio_levels`: stream-decode any local audio attachment to 8 kHz mono
  PCM via ``ffmpeg`` (with a pure-Python WAV fallback) and measure 50 ms frames
  with :func:`omarchy_signal.audio.level_from_pcm`, downsampling gracefully on
  multi-hour audio so long messages keep their live waveform all the way to the
  end without large memory spikes.
* :func:`video_poster`: probe a local video's dimensions and duration and
  extract one poster frame into the bridge's private runtime directory.
* :class:`VoiceRecorder`: record a voice note from the system microphone (or
  the device picked for calls) through ``parec``, supporting pause/resume, live
  50 ms levels and remaining-time telemetry before Signal's 100 MiB limit.
* :class:`VideoManager`: prepare private capture paths, finalize recorded video
  messages with Signal-compatible H.264 ``yuv420p`` + AAC encoding across four
  quality presets (defaulting to Best; lowest Compact still sharp 720p HD) plus
  start/end trimming, and clean up temporary files.
"""

from __future__ import annotations

import asyncio
import contextlib
import hashlib
import json
import logging
import os
import secrets
import shutil
import time
import wave
from collections import OrderedDict
from pathlib import Path
from typing import Any, Callable

from .audio import (AudioError, METER_FRAME_BYTES, METER_FRAME_MS, METER_RATE,
                    Pactl, level_from_pcm, valid_device)
from .sanitize import MAX_ATTACHMENT_BYTES

log = logging.getLogger("omarchy_signal.media")

RECORD_RATE = 48000
RECORD_FRAME_BYTES = RECORD_RATE * 2 * METER_FRAME_MS // 1000   # 4800 bytes per 50 ms
MAX_ANALYSIS_SECONDS = 14400                                     # 4 hours — covers Signal's full 100 MiB audio limit
MAX_WAVE_FRAMES = 18000                                          # compact ceiling (~15 min at 50 ms, folded cleanly beyond)
MIN_RECORD_MS = 250                                              # ignore accidental taps
VOICE_CACHE_LIMIT = 64
SAFE_MEDIA_BUDGET_BYTES = 95 * 1024 * 1024                       # 95 MiB safe ceiling under Signal's 100 MiB limit
AAC_EST_BYTES_PER_SEC = 8200                                     # 64 kbps AAC + ~2.5% MP4 overhead
WAV_EST_BYTES_PER_SEC = RECORD_RATE * 2                          # 48 kHz 16-bit mono PCM

# Ordered from best (default) to most compact. Even "compact" stays crisp 720p HD
# at 1.8 Mbps H.264 so video messages always look genuinely good.
VIDEO_PRESETS: dict[str, dict[str, Any]] = {
    "best": {
        "id": "best", "label": "Best", "width": 1920, "height": 1080,
        "crf": 18, "videoBps": 8_000_000, "audioBps": 128_000,
        "estBytesPerSec": 1_020_000, "summary": "1080p · Best",
    },
    "high": {
        "id": "high", "label": "High", "width": 1920, "height": 1080,
        "crf": 21, "videoBps": 4_500_000, "audioBps": 128_000,
        "estBytesPerSec": 585_000, "summary": "1080p · High",
    },
    "balanced": {
        "id": "balanced", "label": "Balanced", "width": 1280, "height": 720,
        "crf": 22, "videoBps": 2_800_000, "audioBps": 96_000,
        "estBytesPerSec": 368_000, "summary": "720p · Balanced",
    },
    "compact": {
        "id": "compact", "label": "Compact", "width": 1280, "height": 720,
        "crf": 24, "videoBps": 1_800_000, "audioBps": 96_000,
        "estBytesPerSec": 242_000, "summary": "720p · Compact",
    },
}


def video_presets_payload() -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    for key in ("best", "high", "balanced", "compact"):
        p = dict(VIDEO_PRESETS[key])
        p["maxDurationMs"] = int((SAFE_MEDIA_BUDGET_BYTES / p["estBytesPerSec"]) * 1000)
        p["maxBytes"] = SAFE_MEDIA_BUDGET_BYTES
        out.append(p)
    return out


def _resolve_exe(name: str) -> str | None:
    if not name:
        return None
    if "/" in name:
        return name if os.path.isfile(name) and os.access(name, os.X_OK) else None
    return shutil.which(name)


def _fold_levels(levels: list[float], frame_ms: int) -> tuple[list[float], int]:
    """Keep waveform payloads compact for very long audio (>15 min) by folding
    adjacent frames (preserving speech peaks) and doubling ``frame_ms``."""
    cur = levels
    step = frame_ms
    while len(cur) > MAX_WAVE_FRAMES:
        folded: list[float] = []
        for i in range(0, len(cur), 2):
            a = cur[i]
            b = cur[i + 1] if i + 1 < len(cur) else a
            folded.append(a if a >= b else b)
        cur = folded
        step *= 2
    return cur, step


def _wav_levels_sync(path: Path) -> dict[str, Any]:
    """Pure-Python fallback for uncompressed 16-bit PCM WAV files."""
    with wave.open(str(path), "rb") as wf:
        if wf.getsampwidth() != 2 or wf.getcomptype() != "NONE":
            raise AudioError("ffmpeg is required for this audio format")
        rate = wf.getframerate()
        channels = max(1, wf.getnchannels())
        max_frames = rate * MAX_ANALYSIS_SECONDS
        frames_per_step = max(1, rate * METER_FRAME_MS // 1000)
        levels: list[float] = []
        total_frames = 0
        while total_frames < max_frames:
            raw = wf.readframes(min(frames_per_step, max_frames - total_frames))
            if not raw:
                break
            got = len(raw) // (2 * channels)
            total_frames += got
            if channels == 1:
                mono = raw
            else:
                mono = b"".join(raw[i:i + 2] for i in range(0, got * 2 * channels, 2 * channels))
            levels.append(round(level_from_pcm(mono), 3))
        duration_ms = int(round((total_frames / rate) * 1000)) if rate > 0 else 0
        levels, step_ms = _fold_levels(levels, METER_FRAME_MS)
        return {"durationMs": duration_ms, "frameMs": step_ms, "levels": levels}


async def audio_levels(path: Path, *, ffmpeg: str = "ffmpeg", timeout: float = 60.0) -> dict[str, Any]:
    """Stream-decode ``path`` to 8 kHz mono PCM and return speech levels."""
    exe = _resolve_exe(ffmpeg)
    if not exe:
        if path.suffix.lower() == ".wav":
            return await asyncio.to_thread(_wav_levels_sync, path)
        raise AudioError("ffmpeg is not installed")
    cmd = [
        exe, "-nostdin", "-v", "error", "-t", str(MAX_ANALYSIS_SECONDS),
        "-i", str(path), "-vn", "-ac", "1", "-ar", str(METER_RATE), "-f", "s16le", "-",
    ]
    try:
        proc = await asyncio.create_subprocess_exec(
            *cmd, stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        )
    except OSError as exc:
        raise AudioError(f"cannot run ffmpeg: {exc}") from exc

    max_bytes = MAX_ANALYSIS_SECONDS * METER_RATE * 2
    assert proc.stdout is not None and proc.stderr is not None

    async def read_pcm() -> tuple[list[float], int]:
        levels: list[float] = []
        buf = bytearray()
        total_bytes = 0
        while total_bytes < max_bytes:
            data = await proc.stdout.read(min(65536, max_bytes - total_bytes))
            if not data:
                break
            total_bytes += len(data)
            buf.extend(data)
            while len(buf) >= METER_FRAME_BYTES:
                frame = bytes(buf[:METER_FRAME_BYTES])
                del buf[:METER_FRAME_BYTES]
                levels.append(round(level_from_pcm(frame), 3))
        if len(buf) >= 2:
            levels.append(round(level_from_pcm(bytes(buf)), 3))
        return levels, total_bytes

    async def read_err() -> bytes:
        chunks: list[bytes] = []
        kept = 0
        while True:
            chunk = await proc.stderr.read(4096)
            if not chunk:
                break
            if kept < 4096:
                take = chunk[:4096 - kept]
                chunks.append(take)
                kept += len(take)
        return b"".join(chunks)

    try:
        (levels, total_bytes), err = await asyncio.wait_for(asyncio.gather(read_pcm(), read_err()), timeout)
        await asyncio.wait_for(proc.wait(), 5.0)
    except asyncio.TimeoutError:
        with contextlib.suppress(ProcessLookupError):
            proc.kill()
        with contextlib.suppress(Exception):
            await proc.wait()
        raise AudioError("timed out decoding audio") from None
    except asyncio.CancelledError:
        with contextlib.suppress(ProcessLookupError):
            proc.kill()
        raise

    if proc.returncode != 0 and total_bytes == 0:
        msg = err.decode("utf-8", "replace").strip() or "ffmpeg could not decode audio"
        raise AudioError(msg[:200])
    duration_ms = int(round((total_bytes / (METER_RATE * 2)) * 1000))
    levels, step_ms = _fold_levels(levels, METER_FRAME_MS)
    return {"durationMs": duration_ms, "frameMs": step_ms, "levels": levels}


async def _probe_video(path: Path, *, ffprobe: str = "ffprobe", timeout: float = 6.0) -> dict[str, int]:
    exe = _resolve_exe(ffprobe)
    if not exe:
        return {"durationMs": 0, "width": 0, "height": 0}
    cmd = [
        exe, "-v", "error", "-select_streams", "v:0",
        "-show_entries", "stream=width,height:format=duration",
        "-of", "json", str(path),
    ]
    try:
        proc = await asyncio.create_subprocess_exec(
            *cmd, stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
        )
        out, _ = await asyncio.wait_for(proc.communicate(), timeout)
    except (OSError, asyncio.TimeoutError):
        return {"durationMs": 0, "width": 0, "height": 0}
    if proc.returncode != 0:
        return {"durationMs": 0, "width": 0, "height": 0}
    try:
        data = json.loads(out.decode("utf-8", "replace"))
    except ValueError:
        return {"durationMs": 0, "width": 0, "height": 0}
    w = h = duration_ms = 0
    streams = data.get("streams")
    if isinstance(streams, list) and streams and isinstance(streams[0], dict):
        w = max(0, int(streams[0].get("width") or 0))
        h = max(0, int(streams[0].get("height") or 0))
    fmt = data.get("format")
    if isinstance(fmt, dict) and fmt.get("duration") is not None:
        try:
            dur = float(fmt["duration"])
            if dur > 0 and dur < 86400:
                duration_ms = int(round(dur * 1000))
        except (TypeError, ValueError):
            pass
    return {"durationMs": duration_ms, "width": w, "height": h}


async def _extract_frame(exe: str, path: Path, out: Path, seek: str, timeout: float) -> bool:
    tmp = out.with_name(f".{out.stem}.{secrets.token_hex(4)}.jpg")
    cmd = [
        exe, "-nostdin", "-v", "error", "-ss", seek, "-i", str(path),
        "-frames:v", "1", "-vf", "scale='min(480,iw)':-2", "-q:v", "4", "-y", str(tmp),
    ]
    try:
        proc = await asyncio.create_subprocess_exec(
            *cmd, stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL,
        )
        await asyncio.wait_for(proc.wait(), timeout)
    except (OSError, asyncio.TimeoutError):
        with contextlib.suppress(OSError):
            tmp.unlink()
        return False
    if proc.returncode == 0 and tmp.is_file() and tmp.stat().st_size > 0:
        with contextlib.suppress(OSError):
            os.chmod(tmp, 0o600)
        os.replace(tmp, out)
        return True
    with contextlib.suppress(OSError):
        tmp.unlink()
    return False


async def video_poster(path: Path, poster_dir: Path, *, at_ms: int = -1, ffmpeg: str = "ffmpeg",
                       ffprobe: str = "ffprobe", timeout: float = 12.0) -> dict[str, Any]:
    """Extract a cached JPEG poster frame (or a frame at ``at_ms`` for trim scrubbing)
    and metadata for a local video."""
    poster_dir.mkdir(parents=True, exist_ok=True)
    with contextlib.suppress(OSError):
        os.chmod(poster_dir, 0o700)
    st = path.stat()
    if at_ms >= 0:
        # Bucket to 100 ms so dragging a handle reuses nearby frames cleanly.
        bucket = max(0, int(at_ms // 100) * 100)
        digest = hashlib.sha256(f"{path}:{st.st_mtime_ns}:{st.st_size}:at:{bucket}".encode("utf-8")).hexdigest()[:24]
        out = poster_dir / f"scrub-{digest}.jpg"
        poster_path = str(out) if out.is_file() and out.stat().st_size > 0 else ""
        if not poster_path:
            exe = _resolve_exe(ffmpeg)
            if exe:
                seek = f"{bucket / 1000.0:.3f}"
                ok = await _extract_frame(exe, path, out, seek, timeout)
                if not ok and bucket > 0:
                    ok = await _extract_frame(exe, path, out, "0", timeout)
                if ok:
                    poster_path = str(out)
        return {"poster": poster_path, "atMs": bucket, "durationMs": 0, "width": 0, "height": 0}

    digest = hashlib.sha256(f"{path}:{st.st_mtime_ns}:{st.st_size}".encode("utf-8")).hexdigest()[:24]
    out = poster_dir / f"{digest}.jpg"
    meta = await _probe_video(path, ffprobe=ffprobe)
    poster_path = str(out) if out.is_file() and out.stat().st_size > 0 else ""
    if not poster_path:
        exe = _resolve_exe(ffmpeg)
        if exe:
            ok = await _extract_frame(exe, path, out, "0.2", timeout)
            if not ok:
                ok = await _extract_frame(exe, path, out, "0", timeout)
            if ok:
                poster_path = str(out)
    return {"poster": poster_path, "durationMs": meta["durationMs"],
            "width": meta["width"], "height": meta["height"]}


async def video_scrub_proxy(path: Path, proxy_dir: Path, *, ffmpeg: str = "ffmpeg",
                            timeout: float = 45.0) -> dict[str, Any]:
    """Build a tiny 420p all-intra (-g 1) H.264 preview proxy so Qt MediaPlayer
    can seek and paint every frame in real time while scrubbing trim handles.

    Raw Qt MediaRecorder captures have ~12.5s keyframe intervals in High 4:4:4,
    making random seeks take 500–1500ms each. All-intra 420p seeks in ~2ms.
    """
    proxy_dir.mkdir(parents=True, exist_ok=True)
    with contextlib.suppress(OSError):
        os.chmod(proxy_dir, 0o700)
    st = path.stat()
    digest = hashlib.sha256(f"{path}:{st.st_mtime_ns}:{st.st_size}:proxy".encode("utf-8")).hexdigest()[:24]
    out = proxy_dir / f"proxy-{digest}.mp4"
    if out.is_file() and out.stat().st_size > 0:
        return {"proxy": str(out), "cached": True}
    exe = _resolve_exe(ffmpeg)
    if not exe:
        return {"proxy": "", "cached": False}
    tmp = proxy_dir / f".proxy-{digest}.{secrets.token_hex(4)}.mp4"
    cmd = [
        exe, "-nostdin", "-v", "error", "-y", "-i", str(path),
        "-vf", "scale='min(420,iw)':-2",
        "-c:v", "libx264", "-preset", "ultrafast", "-tune", "fastdecode",
        "-g", "1", "-crf", "27", "-pix_fmt", "yuv420p",
        "-c:a", "copy", "-movflags", "+faststart", str(tmp),
    ]
    try:
        proc = await asyncio.create_subprocess_exec(
            *cmd, stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL,
        )
        await asyncio.wait_for(proc.wait(), timeout)
    except (OSError, asyncio.TimeoutError):
        with contextlib.suppress(OSError):
            tmp.unlink()
        return {"proxy": "", "cached": False}
    if proc.returncode == 0 and tmp.is_file() and tmp.stat().st_size > 0:
        with contextlib.suppress(OSError):
            os.chmod(tmp, 0o600)
        os.replace(tmp, out)
        return {"proxy": str(out), "cached": False}
    with contextlib.suppress(OSError):
        tmp.unlink()
    return {"proxy": "", "cached": False}


class MediaCache:
    """Bounded LRU cache for audio waveforms and video posters."""

    def __init__(self, poster_dir: Path, *, max_entries: int = VOICE_CACHE_LIMIT):
        self.poster_dir = poster_dir
        self.max_entries = max(8, max_entries)
        self._audio: OrderedDict[tuple[str, int, int], dict[str, Any]] = OrderedDict()
        self._video: OrderedDict[tuple[str, int, int], dict[str, Any]] = OrderedDict()

    @staticmethod
    def _key(path: Path) -> tuple[str, int, int]:
        st = path.stat()
        return (str(path), st.st_mtime_ns, st.st_size)

    def put_audio(self, path: Path, data: dict[str, Any]) -> None:
        try:
            key = self._key(path)
        except OSError:
            return
        self._audio[key] = data
        self._audio.move_to_end(key)
        while len(self._audio) > self.max_entries:
            self._audio.popitem(last=False)

    async def get_audio_levels(self, path: Path) -> dict[str, Any]:
        key = self._key(path)
        hit = self._audio.get(key)
        if hit is not None:
            self._audio.move_to_end(key)
            return hit
        data = await audio_levels(path)
        self._audio[key] = data
        self._audio.move_to_end(key)
        while len(self._audio) > self.max_entries:
            self._audio.popitem(last=False)
        return data

    async def get_video_poster(self, path: Path, *, at_ms: int = -1) -> dict[str, Any]:
        if at_ms >= 0:
            data = await video_poster(path, self.poster_dir, at_ms=at_ms)
            self._trim_posters()
            return data
        key = self._key(path)
        hit = self._video.get(key)
        if hit is not None:
            poster = hit.get("poster", "")
            if not poster or Path(poster).is_file():
                self._video.move_to_end(key)
                return hit
        data = await video_poster(path, self.poster_dir)
        self._video[key] = data
        self._video.move_to_end(key)
        while len(self._video) > self.max_entries:
            self._video.popitem(last=False)
        self._trim_posters()
        return data

    async def get_video_scrub_proxy(self, path: Path) -> dict[str, Any]:
        data = await video_scrub_proxy(path, self.poster_dir)
        self._trim_posters()
        return data

    def _trim_posters(self) -> None:
        if not self.poster_dir.is_dir():
            return
        files = [p for p in self.poster_dir.iterdir() if p.is_file() and p.suffix == ".jpg" and not p.is_symlink()]
        if len(files) > self.max_entries:
            files.sort(key=lambda p: p.stat().st_mtime_ns)
            for old in files[:-self.max_entries]:
                with contextlib.suppress(OSError):
                    old.unlink()
        proxies = [p for p in self.poster_dir.iterdir() if p.is_file() and p.name.startswith("proxy-") and p.suffix == ".mp4" and not p.is_symlink()]
        if len(proxies) > 6:
            proxies.sort(key=lambda p: p.stat().st_mtime_ns)
            for old in proxies[:-6]:
                with contextlib.suppress(OSError):
                    old.unlink()


class VoiceRecorder:
    """Single-instance voice note recorder with pause/resume and size/duration telemetry."""

    def __init__(self, voice_dir: Path, *, pactl: Pactl | None = None,
                 on_level: Callable[[dict[str, Any]], None] | None = None,
                 ffmpeg: str = "ffmpeg"):
        self.voice_dir = voice_dir
        self.pactl = pactl or Pactl()
        self.on_level = on_level
        self.ffmpeg = ffmpeg
        self._lock = asyncio.Lock()
        self._id = ""
        self._conversation = ""
        self._mic = ""
        self._started_at = 0
        self._paused = False
        self._limit_reached = False
        self._raw_path: Path | None = None
        self._proc: asyncio.subprocess.Process | None = None
        self._task: asyncio.Task | None = None
        self._levels: list[float] = []
        self._bytes_written = 0

    def available(self) -> tuple[bool, str]:
        reason = self.pactl.available()
        return (not reason, reason)

    @property
    def active(self) -> bool:
        return bool(self._id)

    @property
    def paused(self) -> bool:
        return self._paused

    def _codec_budget(self) -> tuple[str, int, int]:
        """Return ``(codec_label, est_bytes_per_sec, max_duration_ms)``."""
        if _resolve_exe(self.ffmpeg):
            bps = AAC_EST_BYTES_PER_SEC
            codec = "AAC 64K"
        else:
            bps = WAV_EST_BYTES_PER_SEC
            codec = "WAV PCM"
        max_ms = int((SAFE_MEDIA_BUDGET_BYTES / bps) * 1000)
        return codec, bps, max_ms

    def _telemetry(self) -> dict[str, Any]:
        codec, bps, max_ms = self._codec_budget()
        dur_ms = int(round((self._bytes_written / (RECORD_RATE * 2)) * 1000))
        est_bytes = int(round((dur_ms / 1000.0) * bps))
        rem_ms = max(0, max_ms - dur_ms)
        return {
            "durationMs": dur_ms,
            "estimatedBytes": est_bytes,
            "maxBytes": SAFE_MEDIA_BUDGET_BYTES,
            "maxDurationMs": max_ms,
            "remainingMs": rem_ms,
            "codec": codec,
            "limitReached": self._limit_reached,
        }

    def status(self) -> dict[str, Any]:
        ok, reason = self.available()
        codec, _bps, max_ms = self._codec_budget()
        if not self._id:
            return {
                "available": ok, "reason": reason, "recording": False, "paused": False,
                "maxBytes": SAFE_MEDIA_BUDGET_BYTES, "maxDurationMs": max_ms, "codec": codec,
            }
        data = {
            "available": ok, "reason": reason, "recording": True, "paused": self._paused,
            "id": self._id, "conversation": self._conversation,
            "mic": self._mic, "startedAt": self._started_at,
        }
        data.update(self._telemetry())
        return data

    def is_owned_voice_note(self, path: Path) -> bool:
        try:
            real = path.resolve(strict=True)
            base = self.voice_dir.resolve()
        except OSError:
            return False
        return real.parent == base and real.is_file() and real.name.startswith("voice-")

    def sweep_orphan_pcm(self) -> None:
        if not self.voice_dir.is_dir():
            return
        for item in self.voice_dir.iterdir():
            if item.is_symlink() or not item.is_file():
                continue
            if item.name.startswith("rec-") and item.suffix == ".pcm":
                with contextlib.suppress(OSError):
                    item.unlink()

    def gc(self, keep_paths: set[Path], *, recent_grace_s: float = 3600.0) -> None:
        if not self.voice_dir.is_dir():
            return
        base = self.voice_dir.resolve()
        now = time.time()
        for item in self.voice_dir.iterdir():
            if item.is_symlink() or not item.is_file() or not item.name.startswith("voice-"):
                continue
            try:
                real = item.resolve(strict=True)
                st = real.stat()
            except OSError:
                continue
            if real.parent != base or real in keep_paths:
                continue
            if now - st.st_mtime < recent_grace_s:
                continue
            with contextlib.suppress(OSError):
                real.unlink()

    async def _spawn_parec(self, source: str) -> asyncio.subprocess.Process:
        try:
            return await asyncio.create_subprocess_exec(
                self.pactl.parec, f"--device={source}", f"--rate={RECORD_RATE}",
                "--channels=1", "--format=s16le", "--raw",
                f"--latency-msec={METER_FRAME_MS}", "--client-name=omarchy-signal-voice",
                stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL,
            )
        except OSError as exc:
            raise AudioError(f"cannot run parec: {exc}") from exc

    async def _stop_capture_only(self) -> None:
        proc, task = self._proc, self._task
        self._proc = None
        self._task = None
        if proc is not None and proc.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                proc.terminate()
        if task is not None:
            try:
                await asyncio.wait_for(task, 5.0)
            except (asyncio.TimeoutError, asyncio.CancelledError):
                task.cancel()
                with contextlib.suppress(asyncio.CancelledError, Exception):
                    await task
        if proc is not None and proc.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                proc.kill()
            with contextlib.suppress(Exception):
                await proc.wait()

    async def start(self, conversation: str = "", *, mic: str = "") -> dict[str, Any]:
        async with self._lock:
            if self._id:
                raise AudioError("already recording a voice message")
            reason = self.pactl.available()
            if reason:
                raise AudioError(reason)
            source = mic if (mic and valid_device(mic)) else await self.pactl.default("input")
            if not source:
                raise AudioError("no microphone found")
            self.voice_dir.mkdir(parents=True, exist_ok=True)
            with contextlib.suppress(OSError):
                os.chmod(self.voice_dir, 0o700)

            rec_id = f"rec-{secrets.token_hex(6)}"
            raw_path = self.voice_dir / f"{rec_id}.pcm"
            proc = await self._spawn_parec(source)

            self._id = rec_id
            self._conversation = conversation
            self._mic = source
            self._started_at = int(time.time() * 1000)
            self._paused = False
            self._limit_reached = False
            self._raw_path = raw_path
            self._proc = proc
            self._levels = []
            self._bytes_written = 0
            self._task = asyncio.create_task(self._capture_loop(rec_id, conversation, proc, raw_path, append=False))
            return self.status()

    async def pause(self) -> dict[str, Any]:
        async with self._lock:
            if not self._id:
                raise AudioError("no recording in progress")
            if self._paused:
                return self.status()
            await self._stop_capture_only()
            self._paused = True
            return self.status()

    async def resume(self) -> dict[str, Any]:
        async with self._lock:
            if not self._id:
                raise AudioError("no recording in progress")
            if not self._paused:
                return self.status()
            if self._limit_reached:
                raise AudioError("recording reached Signal's attachment size limit")
            if self._raw_path is None or not self._raw_path.is_file():
                raise AudioError("recording file is missing")
            source = self._mic if valid_device(self._mic) else await self.pactl.default("input")
            if not source:
                raise AudioError("no microphone found")
            proc = await self._spawn_parec(source)
            self._mic = source
            self._paused = False
            self._proc = proc
            self._task = asyncio.create_task(
                self._capture_loop(self._id, self._conversation, proc, self._raw_path, append=True)
            )
            return self.status()

    async def _capture_loop(self, rec_id: str, conversation: str,
                            proc: asyncio.subprocess.Process, raw_path: Path, *, append: bool) -> None:
        _codec, _bps, max_ms = self._codec_budget()
        max_bytes = int((max_ms / 1000.0) * RECORD_RATE * 2)
        assert proc.stdout is not None
        flags = os.O_WRONLY | os.O_CREAT | (os.O_APPEND if append else os.O_TRUNC)
        fd = os.open(raw_path, flags, 0o600)
        try:
            with os.fdopen(fd, "ab" if append else "wb") as fp:
                buf = bytearray()
                while self._bytes_written < max_bytes:
                    chunk = await proc.stdout.read(RECORD_FRAME_BYTES)
                    if not chunk:
                        break
                    room = max_bytes - self._bytes_written
                    if len(chunk) > room:
                        chunk = chunk[:room]
                    fp.write(chunk)
                    self._bytes_written += len(chunk)
                    buf.extend(chunk)
                    while len(buf) >= RECORD_FRAME_BYTES:
                        frame = bytes(buf[:RECORD_FRAME_BYTES])
                        del buf[:RECORD_FRAME_BYTES]
                        lvl = round(level_from_pcm(frame), 3)
                        self._levels.append(lvl)
                        if self.on_level is not None:
                            payload = {"id": rec_id, "conversation": conversation, "level": lvl}
                            payload.update(self._telemetry())
                            self.on_level(payload)
                if self._bytes_written >= max_bytes:
                    self._limit_reached = True
                    self._paused = True
        except asyncio.CancelledError:
            raise
        except OSError as exc:
            log.warning("voice capture failed: %s", exc)
        finally:
            if proc.returncode is None:
                with contextlib.suppress(ProcessLookupError):
                    proc.terminate()

    async def stop(self) -> dict[str, Any]:
        async with self._lock:
            if not self._id:
                raise AudioError("no recording in progress")
            rec_id = self._id
            conv = self._conversation
            raw_path = self._raw_path
            await self._stop_capture_only()
            levels = list(self._levels)
            bytes_written = self._bytes_written
            self._clear_state()

            duration_ms = int(round((bytes_written / (RECORD_RATE * 2)) * 1000))
            if raw_path is None or not raw_path.is_file() or duration_ms < MIN_RECORD_MS:
                if raw_path is not None:
                    with contextlib.suppress(OSError):
                        raw_path.unlink()
                raise ValueError("recording was too short")

            try:
                out_path, content_type = await self._encode(raw_path)
            finally:
                with contextlib.suppress(OSError):
                    raw_path.unlink()

            levels, step_ms = _fold_levels(levels, METER_FRAME_MS)
            return {
                "id": rec_id, "conversation": conv, "path": str(out_path),
                "size": out_path.stat().st_size,
                "durationMs": duration_ms, "frameMs": step_ms,
                "contentType": content_type, "levels": levels,
            }

    async def _encode(self, raw_path: Path) -> tuple[Path, str]:
        stamp = int(time.time() * 1000)
        token = secrets.token_hex(4)
        exe = _resolve_exe(self.ffmpeg)
        if exe:
            out = self.voice_dir / f"voice-{stamp}-{token}.m4a"
            cmd = [
                exe, "-nostdin", "-v", "error",
                "-f", "s16le", "-ar", str(RECORD_RATE), "-ac", "1", "-i", str(raw_path),
                "-c:a", "aac", "-b:a", "64k", "-movflags", "+faststart", "-y", str(out),
            ]
            proc = await asyncio.create_subprocess_exec(
                *cmd, stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.PIPE,
            )
            try:
                _, err = await asyncio.wait_for(proc.communicate(), 60.0)
            except asyncio.TimeoutError:
                with contextlib.suppress(ProcessLookupError):
                    proc.kill()
                with contextlib.suppress(OSError):
                    out.unlink()
                raise AudioError("timed out encoding voice message") from None
            if proc.returncode == 0 and out.is_file() and out.stat().st_size > 0:
                with contextlib.suppress(OSError):
                    os.chmod(out, 0o600)
                return out, "audio/aac"
            with contextlib.suppress(OSError):
                out.unlink()
            msg = err.decode("utf-8", "replace").strip() if err else "encoding failed"
            raise AudioError(msg[:200])

        out = self.voice_dir / f"voice-{stamp}-{token}.wav"
        raw = raw_path.read_bytes()
        with wave.open(str(out), "wb") as wf:
            wf.setnchannels(1)
            wf.setsampwidth(2)
            wf.setframerate(RECORD_RATE)
            wf.writeframes(raw)
        with contextlib.suppress(OSError):
            os.chmod(out, 0o600)
        return out, "audio/wav"

    async def trim(self, path_str: str, *, trim_start_ms: int = 0, trim_end_ms: int = 0) -> dict[str, Any]:
        """Trim an owned voice note into a new encoded file and compute its waveform."""
        src = Path(path_str)
        if not self.is_owned_voice_note(src):
            raise ValueError("audio file is not a recorded voice note")
        start_ms = max(0, int(trim_start_ms or 0))
        end_ms = max(0, int(trim_end_ms or 0))
        if end_ms > 0 and end_ms - start_ms < MIN_RECORD_MS:
            raise ValueError("trimmed audio is too short")
        self.voice_dir.mkdir(parents=True, exist_ok=True)
        stamp = int(time.time() * 1000)
        token = secrets.token_hex(4)
        exe = _resolve_exe(self.ffmpeg)
        if exe:
            out = self.voice_dir / f"voice-{stamp}-{token}.m4a"
            cmd = [exe, "-nostdin", "-v", "error"]
            if start_ms > 0:
                cmd += ["-ss", f"{start_ms / 1000.0:.3f}"]
            cmd += ["-i", str(src)]
            if end_ms > start_ms:
                cmd += ["-t", f"{(end_ms - start_ms) / 1000.0:.3f}"]
            cmd += ["-vn", "-c:a", "aac", "-b:a", "64k", "-movflags", "+faststart", "-y", str(out)]
            proc = await asyncio.create_subprocess_exec(
                *cmd, stdin=asyncio.subprocess.DEVNULL,
                stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.PIPE,
            )
            try:
                _, err = await asyncio.wait_for(proc.communicate(), 60.0)
            except asyncio.TimeoutError:
                with contextlib.suppress(ProcessLookupError):
                    proc.kill()
                with contextlib.suppress(OSError):
                    out.unlink()
                raise AudioError("timed out trimming audio") from None
            if proc.returncode != 0 or not out.is_file() or out.stat().st_size == 0:
                with contextlib.suppress(OSError):
                    out.unlink()
                msg = err.decode("utf-8", "replace").strip() if err else "audio trim failed"
                raise AudioError(msg[:200])
            with contextlib.suppress(OSError):
                os.chmod(out, 0o600)
            wave_info = await audio_levels(out, ffmpeg=self.ffmpeg)
            return {
                "path": str(out), "size": out.stat().st_size,
                "durationMs": wave_info["durationMs"], "frameMs": wave_info["frameMs"],
                "contentType": "audio/aac", "levels": wave_info["levels"],
            }
        # Pure-Python WAV slice fallback when ffmpeg is absent.
        if src.suffix.lower() != ".wav":
            raise AudioError("ffmpeg is required to trim this audio format")
        out = self.voice_dir / f"voice-{stamp}-{token}.wav"
        with wave.open(str(src), "rb") as rf:
            rate = rf.getframerate()
            total = rf.getnframes()
            s_frame = min(total, int(round(start_ms / 1000.0 * rate)))
            e_frame = total if end_ms <= 0 else min(total, int(round(end_ms / 1000.0 * rate)))
            if e_frame - s_frame < int(rate * MIN_RECORD_MS / 1000):
                raise ValueError("trimmed audio is too short")
            rf.setpos(s_frame)
            data = rf.readframes(e_frame - s_frame)
            params = rf.getparams()
        with wave.open(str(out), "wb") as wf:
            wf.setnchannels(params.nchannels)
            wf.setsampwidth(params.sampwidth)
            wf.setframerate(params.framerate)
            wf.writeframes(data)
        with contextlib.suppress(OSError):
            os.chmod(out, 0o600)
        wave_info = await audio_levels(out, ffmpeg=self.ffmpeg)
        return {
            "path": str(out), "size": out.stat().st_size,
            "durationMs": wave_info["durationMs"], "frameMs": wave_info["frameMs"],
            "contentType": "audio/wav", "levels": wave_info["levels"],
        }

    async def cancel(self, path: str = "") -> dict[str, Any]:
        cancelled = False
        async with self._lock:
            if self._id:
                cancelled = True
                raw_path = self._raw_path
                await self._stop_capture_only()
                self._clear_state()
                if raw_path is not None:
                    with contextlib.suppress(OSError):
                        raw_path.unlink()
        discarded = False
        if path:
            p = Path(path)
            if self.is_owned_voice_note(p):
                with contextlib.suppress(OSError):
                    p.unlink()
                    discarded = True
        return {"cancelled": cancelled, "discarded": discarded}

    def _clear_state(self) -> None:
        self._id = ""
        self._conversation = ""
        self._mic = ""
        self._started_at = 0
        self._paused = False
        self._limit_reached = False
        self._raw_path = None
        self._proc = None
        self._task = None
        self._levels = []
        self._bytes_written = 0


class VideoManager:
    """Manages private video message captures, compression presets, trimming, and GC."""

    def __init__(self, video_dir: Path, poster_dir: Path, *,
                 ffmpeg: str = "ffmpeg", ffprobe: str = "ffprobe"):
        self.video_dir = video_dir
        self.poster_dir = poster_dir
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe

    def available(self) -> tuple[bool, str]:
        if not _resolve_exe(self.ffmpeg):
            return False, "ffmpeg is not installed"
        return True, ""

    def status(self) -> dict[str, Any]:
        ok, reason = self.available()
        return {
            "available": ok, "reason": reason,
            "defaultQuality": "best",
            "maxBytes": SAFE_MEDIA_BUDGET_BYTES,
            "presets": video_presets_payload(),
        }

    def is_owned_video(self, path: Path) -> bool:
        try:
            real = path.resolve(strict=True)
            base = self.video_dir.resolve()
        except OSError:
            return False
        return real.parent == base and real.is_file() and (
            real.name.startswith("raw-") or real.name.startswith("video-")
        )

    def prepare(self) -> dict[str, Any]:
        ok, reason = self.available()
        if not ok:
            raise AudioError(reason)
        self.video_dir.mkdir(parents=True, exist_ok=True)
        with contextlib.suppress(OSError):
            os.chmod(self.video_dir, 0o700)
        stamp = int(time.time() * 1000)
        token = secrets.token_hex(4)
        capture_path = self.video_dir / f"raw-{stamp}-{token}.mp4"
        return {
            "path": str(capture_path),
            "defaultQuality": "best",
            "maxBytes": SAFE_MEDIA_BUDGET_BYTES,
            "presets": video_presets_payload(),
        }

    async def finalize(self, path_str: str, *, quality: str = "best",
                       trim_start_ms: int = 0, trim_end_ms: int = 0) -> dict[str, Any]:
        exe = _resolve_exe(self.ffmpeg)
        if not exe:
            raise AudioError("ffmpeg is not installed")
        src = Path(path_str)
        if not self.is_owned_video(src):
            raise ValueError("video file is not a recorded capture")
        if src.stat().st_size == 0:
            raise ValueError("video recording is empty")
        preset = VIDEO_PRESETS.get(quality or "best")
        if preset is None:
            raise ValueError("unknown video quality preset")

        meta = await _probe_video(src, ffprobe=self.ffprobe)
        src_dur = meta["durationMs"]
        start_ms = max(0, int(trim_start_ms or 0))
        end_ms = int(trim_end_ms or 0)
        if end_ms <= 0 or (src_dur > 0 and end_ms > src_dur):
            end_ms = src_dur
        if end_ms > 0 and end_ms - start_ms < MIN_RECORD_MS:
            raise ValueError("trimmed video is too short")

        stamp = int(time.time() * 1000)
        token = secrets.token_hex(4)
        out = self.video_dir / f"video-{stamp}-{token}.mp4"

        vf = (
            f"scale=w='min({preset['width']},iw)':h='min({preset['height']},ih)'"
            ":force_original_aspect_ratio=decrease:force_divisible_by=2"
        )
        cmd = [exe, "-nostdin", "-v", "error"]
        if start_ms > 0:
            cmd += ["-ss", f"{start_ms / 1000.0:.3f}"]
        cmd += ["-i", str(src)]
        if end_ms > start_ms:
            cmd += ["-t", f"{(end_ms - start_ms) / 1000.0:.3f}"]
        cmd += [
            "-vf", vf,
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-profile:v", "high",
            "-preset", "veryfast", "-crf", str(preset["crf"]),
            "-maxrate", str(preset["videoBps"]), "-bufsize", str(preset["videoBps"] * 2),
            "-c:a", "aac", "-b:a", str(preset["audioBps"]),
            "-movflags", "+faststart", "-y", str(out),
        ]

        proc = await asyncio.create_subprocess_exec(
            *cmd, stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.PIPE,
        )
        try:
            _, err = await asyncio.wait_for(proc.communicate(), 180.0)
        except asyncio.TimeoutError:
            with contextlib.suppress(ProcessLookupError):
                proc.kill()
            with contextlib.suppress(OSError):
                out.unlink()
            raise AudioError("timed out compressing video message") from None

        if proc.returncode != 0 or not out.is_file() or out.stat().st_size == 0:
            with contextlib.suppress(OSError):
                out.unlink()
            msg = err.decode("utf-8", "replace").strip() if err else "video compression failed"
            raise AudioError(msg[:200])

        with contextlib.suppress(OSError):
            os.chmod(out, 0o600)

        size = out.stat().st_size
        if size > MAX_ATTACHMENT_BYTES:
            # Keep src intact so the user can trim shorter or pick a higher compression level.
            with contextlib.suppress(OSError):
                out.unlink()
            mb = size / (1024 * 1024)
            raise ValueError(
                f"video is {mb:.1f} MB (Signal limit is 100 MB); trim it shorter or choose a smaller compression preset"
            )

        if src.name.startswith("raw-") and src != out:
            with contextlib.suppress(OSError):
                src.unlink()

        poster_info = await video_poster(out, self.poster_dir, ffmpeg=self.ffmpeg, ffprobe=self.ffprobe)
        return {
            "path": str(out),
            "size": size,
            "quality": preset["id"],
            "durationMs": poster_info["durationMs"] or max(0, end_ms - start_ms),
            "width": poster_info["width"],
            "height": poster_info["height"],
            "poster": poster_info["poster"],
        }

    def discard(self, path_str: str) -> dict[str, Any]:
        discarded = False
        if path_str:
            p = Path(path_str)
            if self.is_owned_video(p):
                with contextlib.suppress(OSError):
                    p.unlink()
                    discarded = True
        return {"discarded": discarded}

    def sweep_orphan_raw(self) -> None:
        if not self.video_dir.is_dir():
            return
        for item in self.video_dir.iterdir():
            if item.is_symlink() or not item.is_file():
                continue
            if item.name.startswith("raw-") and item.suffix == ".mp4":
                with contextlib.suppress(OSError):
                    item.unlink()

    def gc(self, keep_paths: set[Path], *, recent_grace_s: float = 3600.0) -> None:
        if not self.video_dir.is_dir():
            return
        base = self.video_dir.resolve()
        now = time.time()
        for item in self.video_dir.iterdir():
            if item.is_symlink() or not item.is_file() or not item.name.startswith("video-"):
                continue
            try:
                real = item.resolve(strict=True)
                st = real.stat()
            except OSError:
                continue
            if real.parent != base or real in keep_paths:
                continue
            if now - st.st_mtime < recent_grace_s:
                continue
            with contextlib.suppress(OSError):
                real.unlink()


class MicMeter:
    """Lightweight 8 kHz live microphone level meter (writes nothing to disk)
    used to drive the audio waveform while recording a video message."""

    def __init__(self, *, pactl: Pactl | None = None,
                 on_level: Callable[[dict[str, Any]], None] | None = None):
        self.pactl = pactl or Pactl()
        self.on_level = on_level
        self._lock = asyncio.Lock()
        self._proc: asyncio.subprocess.Process | None = None
        self._task: asyncio.Task | None = None
        self._active = False

    @property
    def active(self) -> bool:
        return self._active

    async def start(self, *, mic: str = "") -> dict[str, Any]:
        async with self._lock:
            await self._stop_unlocked()
            reason = self.pactl.available()
            if reason:
                return {"running": False, "reason": reason}
            source = mic if (mic and valid_device(mic)) else await self.pactl.default("input")
            if not source:
                return {"running": False, "reason": "no microphone found"}
            try:
                proc = await self.pactl.record(source)
            except AudioError as exc:
                return {"running": False, "reason": str(exc)}
            self._proc = proc
            self._active = True
            self._task = asyncio.create_task(self._loop(proc))
            return {"running": True, "mic": source}

    async def stop(self) -> dict[str, Any]:
        async with self._lock:
            await self._stop_unlocked()
            return {"running": False}

    async def _stop_unlocked(self) -> None:
        self._active = False
        proc, task = self._proc, self._task
        self._proc = None
        self._task = None
        if proc is not None and proc.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                proc.kill()
        if task is not None:
            task.cancel()
            with contextlib.suppress(asyncio.CancelledError, Exception):
                await task

    async def _loop(self, proc: asyncio.subprocess.Process) -> None:
        assert proc.stdout is not None
        try:
            while self._active:
                frame = await proc.stdout.readexactly(METER_FRAME_BYTES)
                if self.on_level is not None and self._active:
                    self.on_level({"level": round(level_from_pcm(frame), 3)})
        except (asyncio.IncompleteReadError, ConnectionResetError, asyncio.CancelledError):
            pass
        finally:
            if proc.returncode is None:
                with contextlib.suppress(ProcessLookupError):
                    proc.kill()
