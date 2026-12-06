# SPDX-License-Identifier: GPL-3.0-or-later
"""Unit and integration tests for audio waveforms, video posters, and voice note recording."""

from __future__ import annotations

import asyncio
import json
import math
import os
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "lib"))

from omarchy_signal import protocol  # noqa: E402
from omarchy_signal.audio import AudioError, METER_FRAME_MS  # noqa: E402
from omarchy_signal.bridge import Bridge  # noqa: E402
from omarchy_signal.config import Config, Paths  # noqa: E402
from omarchy_signal.media import (MAX_WAVE_FRAMES, MediaCache, MicMeter,  # noqa: E402
                                  RECORD_RATE, VIDEO_PRESETS, VideoManager,
                                  VoiceRecorder, _fold_levels, audio_levels,
                                  video_poster, video_presets_payload,
                                  video_scrub_proxy)

FAKE_CLI = Path(__file__).resolve().parent / "fake_signal_cli.py"


def _write_tone_wav(path: Path, *, rate: int = 8000, seconds: float = 0.6, amp: int = 16000) -> None:
    n = int(rate * seconds)
    frames = bytearray()
    for i in range(n):
        sample = int(amp * math.sin(2 * math.pi * 440.0 * i / rate))
        frames.extend(struct.pack("<h", sample))
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(rate)
        wf.writeframes(bytes(frames))


class MediaHelpersTests(unittest.TestCase):
    def test_audio_levels_wav_fallback_and_ffmpeg(self):
        with tempfile.TemporaryDirectory() as td:
            wav = Path(td) / "tone.wav"
            _write_tone_wav(wav, rate=8000, seconds=0.5, amp=18000)
            # Pure-Python WAV fallback when ffmpeg is absent.
            res = asyncio.run(audio_levels(wav, ffmpeg="/nonexistent/ffmpeg"))
            self.assertEqual(res["frameMs"], METER_FRAME_MS)
            self.assertGreaterEqual(res["durationMs"], 450)
            self.assertGreaterEqual(len(res["levels"]), 8)
            self.assertTrue(all(0.0 <= v <= 1.0 for v in res["levels"]))
            self.assertGreater(max(res["levels"]), 0.5)

            # With real ffmpeg if installed on this machine.
            if shutil.which("ffmpeg"):
                res2 = asyncio.run(audio_levels(wav))
                self.assertEqual(res2["frameMs"], METER_FRAME_MS)
                self.assertGreaterEqual(len(res2["levels"]), 8)
                self.assertGreater(max(res2["levels"]), 0.5)

    def test_video_poster_extracts_cached_jpg_and_meta(self):
        if not shutil.which("ffmpeg"):
            self.skipTest("ffmpeg not installed")
        with tempfile.TemporaryDirectory() as td:
            mp4 = Path(td) / "clip.mp4"
            posters = Path(td) / "posters"
            subprocess.run(
                ["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "color=c=blue:s=320x180:d=0.6",
                 "-pix_fmt", "yuv420p", "-y", str(mp4)],
                check=True,
            )
            res = asyncio.run(video_poster(mp4, posters))
            self.assertTrue(res["poster"])
            poster_path = Path(res["poster"])
            self.assertTrue(poster_path.is_file())
            self.assertEqual(stat.S_IMODE(poster_path.stat().st_mode), 0o600)
            self.assertEqual(res["width"], 320)
            self.assertEqual(res["height"], 180)
            self.assertGreater(res["durationMs"], 0)

            cache = MediaCache(posters)
            hit1 = asyncio.run(cache.get_video_poster(mp4))
            hit2 = asyncio.run(cache.get_video_poster(mp4))
            self.assertEqual(hit1, hit2)

    def test_voice_recorder_records_emits_levels_and_encodes(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            fake_parec = td_path / "fake-parec.py"
            fake_parec.write_text(
                "#!/usr/bin/env python3\n"
                "import math, struct, sys, time\n"
                "rate = 48000\n"
                "chunk = b''.join(struct.pack('<h', int(14000 * math.sin(2*math.pi*440*i/rate))) for i in range(2400))\n"
                "for _ in range(12):\n"
                "    try:\n"
                "        sys.stdout.buffer.write(chunk)\n"
                "        sys.stdout.buffer.flush()\n"
                "    except BrokenPipeError:\n"
                "        break\n"
                "    time.sleep(0.03)\n",
                encoding="utf-8",
            )
            fake_parec.chmod(0o755)

            class StubPactl:
                parec = str(fake_parec)

                def available(self) -> str:
                    return ""

                async def default(self, kind: str) -> str:
                    return "alsa_input.test"

            seen: list[dict] = []
            voice_dir = td_path / "voice-notes"
            rec = VoiceRecorder(voice_dir, pactl=StubPactl(), on_level=seen.append)  # type: ignore[arg-type]

            async def run():
                started = await rec.start("number:+15550002222")
                self.assertTrue(started["id"].startswith("rec-"))
                self.assertEqual(started["mic"], "alsa_input.test")
                self.assertTrue(rec.active)
                await asyncio.sleep(0.4)
                stopped = await rec.stop()
                self.assertFalse(rec.active)
                out = Path(stopped["path"])
                self.assertTrue(out.is_file())
                self.assertEqual(stat.S_IMODE(out.stat().st_mode), 0o600)
                self.assertGreaterEqual(stopped["durationMs"], 250)
                self.assertGreater(len(seen), 0)
                self.assertTrue(rec.is_owned_voice_note(out))
                # Cancel with path deletes the owned voice note file.
                res = await rec.cancel(str(out))
                self.assertTrue(res["discarded"])
                self.assertFalse(out.exists())

            asyncio.run(run())

    def test_voice_recorder_pause_resume_and_telemetry(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            fake_parec = td_path / "fake-parec.py"
            fake_parec.write_text(
                "#!/usr/bin/env python3\n"
                "import math, struct, sys, time\n"
                "rate = 48000\n"
                "chunk = b''.join(struct.pack('<h', int(12000 * math.sin(2*math.pi*440*i/rate))) for i in range(2400))\n"
                "for _ in range(100):\n"
                "    try:\n"
                "        sys.stdout.buffer.write(chunk)\n"
                "        sys.stdout.buffer.flush()\n"
                "    except BrokenPipeError:\n"
                "        break\n"
                "    time.sleep(0.02)\n",
                encoding="utf-8",
            )
            fake_parec.chmod(0o755)

            class StubPactl:
                parec = str(fake_parec)

                def available(self) -> str:
                    return ""

                async def default(self, kind: str) -> str:
                    return "alsa_input.test"

            seen: list[dict] = []
            rec = VoiceRecorder(td_path / "voice-notes", pactl=StubPactl(), on_level=seen.append)  # type: ignore[arg-type]

            async def run():
                st0 = await rec.start("number:+15550002222")
                self.assertTrue(st0["recording"])
                self.assertFalse(st0["paused"])
                self.assertGreater(st0["maxDurationMs"], 0)
                self.assertGreater(st0["maxBytes"], 0)
                await asyncio.sleep(0.25)
                paused = await rec.pause()
                self.assertTrue(paused["paused"])
                dur_paused = paused["durationMs"]
                self.assertGreater(dur_paused, 0)
                self.assertGreater(paused["remainingMs"], 0)
                await asyncio.sleep(0.15)
                # Duration does not advance while paused.
                self.assertEqual(rec.status()["durationMs"], dur_paused)
                resumed = await rec.resume()
                self.assertFalse(resumed["paused"])
                await asyncio.sleep(0.25)
                stopped = await rec.stop()
                self.assertGreater(stopped["durationMs"], dur_paused)
                self.assertTrue(Path(stopped["path"]).is_file())
                self.assertTrue(any("remainingMs" in ev and "estimatedBytes" in ev for ev in seen))

            asyncio.run(run())

    def test_fold_levels_compacts_multi_hour_audio_and_doubles_frame_ms(self):
        raw = [0.1 if i % 2 == 0 else 0.9 for i in range(MAX_WAVE_FRAMES + 500)]
        folded, step = _fold_levels(raw, METER_FRAME_MS)
        self.assertLessEqual(len(folded), MAX_WAVE_FRAMES)
        self.assertEqual(step, METER_FRAME_MS * 2)
        self.assertTrue(all(v == 0.9 for v in folded[:100]))

    def test_video_manager_presets_finalize_trim_and_discard(self):
        presets = video_presets_payload()
        self.assertEqual(presets[0]["id"], "best")
        self.assertEqual(presets[-1]["id"], "compact")
        self.assertGreaterEqual(VIDEO_PRESETS["compact"]["height"], 720)
        self.assertGreater(presets[-1]["maxDurationMs"], presets[0]["maxDurationMs"])
        if not shutil.which("ffmpeg"):
            self.skipTest("ffmpeg not installed")
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            vm = VideoManager(td_path / "video-notes", td_path / "posters")
            prep = vm.prepare()
            raw = Path(prep["path"])
            subprocess.run(
                ["ffmpeg", "-nostdin", "-v", "error",
                 "-f", "lavfi", "-i", "testsrc=duration=2.5:size=640x360:rate=25",
                 "-f", "lavfi", "-i", "sine=frequency=440:duration=2.5",
                 "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-y", str(raw)],
                check=True,
            )
            fin = asyncio.run(vm.finalize(str(raw), quality="compact", trim_start_ms=500, trim_end_ms=1700))
            out = Path(fin["path"])
            self.assertTrue(out.is_file())
            self.assertFalse(raw.exists())
            self.assertEqual(stat.S_IMODE(out.stat().st_mode), 0o600)
            self.assertEqual(fin["quality"], "compact")
            self.assertGreaterEqual(fin["durationMs"], 900)
            self.assertLessEqual(fin["durationMs"], 1500)
            self.assertTrue(fin["poster"] and Path(fin["poster"]).is_file())
            disc = vm.discard(str(out))
            self.assertTrue(disc["discarded"])
            self.assertFalse(out.exists())

    def test_protocol_validates_media_ops_and_voice_note_send(self):
        rid, op, p = protocol.validate_request({"id": 1, "op": "send", "conversation": "number:+1",
                                                "attachments": ["/a.m4a"], "voiceNote": True})
        self.assertEqual((rid, op, p["voiceNote"]), (1, "send", True))
        with self.assertRaises(protocol.ProtocolError):
            protocol.validate_request({"id": 2, "op": "audioLevels"})
        _, op2, p2 = protocol.validate_request({"id": 3, "op": "audioLevels", "path": "/tmp/a.m4a"})
        self.assertEqual((op2, p2["path"]), ("audioLevels", "/tmp/a.m4a"))
        _, op3, _ = protocol.validate_request({"id": 4, "op": "voiceRecordStart", "conversation": "number:+1"})
        self.assertEqual(op3, "voiceRecordStart")
        _, op4, _ = protocol.validate_request({"id": 5, "op": "voiceRecordStop"})
        self.assertEqual(op4, "voiceRecordStop")
        _, op5, _ = protocol.validate_request({"id": 6, "op": "voiceRecordCancel", "path": "/x"})
        self.assertEqual(op5, "voiceRecordCancel")
        _, op6, _ = protocol.validate_request({"id": 7, "op": "voiceRecordPause"})
        self.assertEqual(op6, "voiceRecordPause")
        _, op7, _ = protocol.validate_request({"id": 8, "op": "voiceRecordResume"})
        self.assertEqual(op7, "voiceRecordResume")
        _, op8, _ = protocol.validate_request({"id": 9, "op": "videoRecordPrepare"})
        self.assertEqual(op8, "videoRecordPrepare")
        _, op9, p9 = protocol.validate_request({"id": 10, "op": "videoRecordFinalize", "path": "/v.mp4",
                                                "quality": "high", "trimStartMs": 500, "trimEndMs": 2000})
        self.assertEqual((op9, p9["quality"], p9["trimStartMs"], p9["trimEndMs"]), ("videoRecordFinalize", "high", 500, 2000))
        _, op10, _ = protocol.validate_request({"id": 11, "op": "videoRecordDiscard", "path": "/v.mp4"})
        self.assertEqual(op10, "videoRecordDiscard")
        _, op11, _ = protocol.validate_request({"id": 12, "op": "micMeterStart"})
        self.assertEqual(op11, "micMeterStart")
        _, op12, _ = protocol.validate_request({"id": 13, "op": "micMeterStop"})
        self.assertEqual(op12, "micMeterStop")
        _, op13, p13 = protocol.validate_request({"id": 14, "op": "audioTrim", "path": "/a.m4a",
                                                  "trimStartMs": 250, "trimEndMs": 1500})
        self.assertEqual((op13, p13["trimStartMs"], p13["trimEndMs"]), ("audioTrim", 250, 1500))
        _, op14, p14 = protocol.validate_request({"id": 15, "op": "videoPoster", "path": "/v.mp4", "atMs": 1200})
        self.assertEqual((op14, p14["atMs"]), ("videoPoster", 1200))
        _, op15, p15 = protocol.validate_request({"id": 16, "op": "videoScrubProxy", "path": "/v.mp4"})
        self.assertEqual((op15, p15["path"]), ("videoScrubProxy", "/v.mp4"))

    @unittest.skipUnless(shutil.which("ffmpeg"), "ffmpeg not installed")
    def test_video_poster_scrub_frame_at_ms(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            video = root / "clip.mp4"
            posters = root / "posters"
            proc = subprocess.run(
                [
                    "ffmpeg", "-nostdin", "-v", "error", "-y",
                    "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=15:duration=2",
                    "-c:v", "libx264", "-pix_fmt", "yuv420p", str(video),
                ],
                capture_output=True, text=True, check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            f0 = asyncio.run(video_poster(video, posters, at_ms=0))
            f1 = asyncio.run(video_poster(video, posters, at_ms=1000))
            self.assertTrue(f0["poster"] and Path(f0["poster"]).is_file())
            self.assertTrue(f1["poster"] and Path(f1["poster"]).is_file())
            self.assertNotEqual(f0["poster"], f1["poster"])
            self.assertEqual(f0["atMs"], 0)
            self.assertEqual(f1["atMs"], 1000)

            proxy = asyncio.run(video_scrub_proxy(video, posters))
            self.assertTrue(proxy["proxy"] and Path(proxy["proxy"]).is_file())
            self.assertFalse(proxy["cached"])
            proxy2 = asyncio.run(video_scrub_proxy(video, posters))
            self.assertEqual(proxy["proxy"], proxy2["proxy"])
            self.assertTrue(proxy2["cached"])

    def test_voice_recorder_trim_creates_new_file_without_overwriting_original(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            voice_dir = root / "voice"
            voice_dir.mkdir()
            src = voice_dir / "voice-orig.wav"
            _write_tone_wav(src, rate=16000, seconds=2.0)
            orig_bytes = src.read_bytes()
            rec = VoiceRecorder(voice_dir, ffmpeg="/nonexistent/ffmpeg")
            trimmed = asyncio.run(rec.trim(src, trim_start_ms=400, trim_end_ms=1400))
            out_path = Path(trimmed["path"])
            self.assertTrue(out_path.is_file())
            self.assertNotEqual(out_path.resolve(), src.resolve())
            self.assertEqual(src.read_bytes(), orig_bytes)
            self.assertGreaterEqual(trimmed["durationMs"], 900)
            self.assertLessEqual(trimmed["durationMs"], 1100)
            self.assertGreater(len(trimmed["levels"]), 0)
            # Files outside voice_dir are rejected.
            outside = root / "outside.wav"
            _write_tone_wav(outside, rate=16000, seconds=1.0)
            with self.assertRaises(ValueError):
                asyncio.run(rec.trim(outside, trim_start_ms=0, trim_end_ms=500))

    def test_save_media_cli_renames_dedups_and_sets_default(self):
        from omarchy_signal import cli as sig_cli
        import io
        from contextlib import redirect_stdout

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            home = root / "home"
            home.mkdir()
            src = home / "recorded.m4a"
            src.write_bytes(b"fake-audio-payload-1234")
            old_home = os.environ.get("HOME")
            old_cfg = os.environ.get("XDG_CONFIG_HOME")
            old_run = os.environ.get("XDG_RUNTIME_DIR")
            os.environ["HOME"] = str(home)
            os.environ["XDG_CONFIG_HOME"] = str(home / ".config")
            os.environ["XDG_RUNTIME_DIR"] = str(root / "run")
            try:
                # Save with rename into a custom folder under $HOME + set as default.
                buf = io.StringIO()
                with redirect_stdout(buf):
                    rc = sig_cli.main([
                        "save-media", "--source", str(src), "--dir", "~/My Clips",
                        "--name", "team-update", "--set-default", "--json",
                    ])
                self.assertEqual(rc, 0)
                res1 = json.loads(buf.getvalue())
                self.assertTrue(res1["ok"])
                self.assertEqual(res1["filename"], "team-update.m4a")
                self.assertEqual(res1["dir"], "~/My Clips")
                self.assertTrue(res1["defaultUpdated"])
                self.assertTrue(Path(res1["path"]).is_file())
                self.assertEqual(Path(res1["path"]).read_bytes(), b"fake-audio-payload-1234")

                # Saving again with the same name creates a new file (-2) instead of overwriting.
                buf2 = io.StringIO()
                with redirect_stdout(buf2):
                    rc2 = sig_cli.main([
                        "save-media", "--source", str(src), "--dir", "~/My Clips",
                        "--name", "team-update", "--json",
                    ])
                self.assertEqual(rc2, 0)
                res2 = json.loads(buf2.getvalue())
                self.assertTrue(res2["ok"])
                self.assertEqual(res2["filename"], "team-update-2.m4a")
                self.assertNotEqual(res1["path"], res2["path"])

                # Persisted default audio_recordings_dir without clobbering video_recordings_dir.
                cfg = Config.load(Paths())
                self.assertTrue(cfg.save_recordings)
                self.assertEqual(cfg.audio_recordings_dir, "~/My Clips")
                self.assertEqual(cfg.video_recordings_dir, "~/Signal Recordings")

                # Setting a different video default keeps audio default untouched.
                vsrc = home / "recorded.mp4"
                vsrc.write_bytes(b"fake-video-payload-5678")
                buf_v = io.StringIO()
                with redirect_stdout(buf_v):
                    rc_v = sig_cli.main([
                        "save-media", "--source", str(vsrc), "--kind", "video",
                        "--dir", "~/My Videos", "--name", "demo-vid", "--set-default", "--json",
                    ])
                self.assertEqual(rc_v, 0)
                res_v = json.loads(buf_v.getvalue())
                self.assertTrue(res_v["ok"])
                self.assertEqual(res_v["kind"], "video")
                self.assertEqual(res_v["filename"], "demo-vid.mp4")
                cfg2 = Config.load(Paths())
                self.assertEqual(cfg2.audio_recordings_dir, "~/My Clips")
                self.assertEqual(cfg2.video_recordings_dir, "~/My Videos")

                # Folder outside $HOME is rejected.
                buf3 = io.StringIO()
                with redirect_stdout(buf3):
                    rc3 = sig_cli.main([
                        "save-media", "--source", str(src), "--dir", "/tmp", "--name", "bad", "--json",
                    ])
                self.assertEqual(rc3, 1)
                res3 = json.loads(buf3.getvalue())
                self.assertFalse(res3["ok"])

                # Deleting saved media files under $HOME works, and refuses non-media or outside $HOME.
                buf_del = io.StringIO()
                with redirect_stdout(buf_del):
                    rc_del = sig_cli.main([
                        "save-media", "--delete", res1["path"], "--delete", res_v["path"], "--json",
                    ])
                self.assertEqual(rc_del, 0)
                res_del = json.loads(buf_del.getvalue())
                self.assertTrue(res_del["ok"])
                self.assertEqual(len(res_del["deleted"]), 2)
                self.assertFalse(Path(res1["path"]).exists())
                self.assertFalse(Path(res_v["path"]).exists())

                txt = home / "keep.txt"
                txt.write_text("do not delete", encoding="utf-8")
                buf_bad_del = io.StringIO()
                with redirect_stdout(buf_bad_del):
                    rc_bad_del = sig_cli.main(["save-media", "--delete", str(txt), "--json"])
                self.assertEqual(rc_bad_del, 1)
                self.assertTrue(txt.exists())
            finally:
                if old_home is not None:
                    os.environ["HOME"] = old_home
                if old_cfg is not None:
                    os.environ["XDG_CONFIG_HOME"] = old_cfg
                else:
                    os.environ.pop("XDG_CONFIG_HOME", None)
                if old_run is not None:
                    os.environ["XDG_RUNTIME_DIR"] = old_run
                else:
                    os.environ.pop("XDG_RUNTIME_DIR", None)

    def test_mic_meter_streams_levels_and_stops_cleanly(self):
        with tempfile.TemporaryDirectory() as td:
            fake = Path(td) / "fake-meter.py"
            fake.write_text(
                "#!/usr/bin/env python3\n"
                "import math, struct, sys, time\n"
                "chunk = b''.join(struct.pack('<h', int(15000 * math.sin(2*math.pi*440*i/8000))) for i in range(400))\n"
                "for _ in range(30):\n"
                "    try:\n"
                "        sys.stdout.buffer.write(chunk)\n"
                "        sys.stdout.buffer.flush()\n"
                "    except BrokenPipeError:\n"
                "        break\n"
                "    time.sleep(0.02)\n",
                encoding="utf-8",
            )
            fake.chmod(0o755)

            class StubPactl:
                def available(self) -> str:
                    return ""

                async def default(self, kind: str) -> str:
                    return "alsa_input.test"

                async def record(self, source: str):
                    return await asyncio.create_subprocess_exec(
                        str(fake), stdin=asyncio.subprocess.DEVNULL,
                        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
                    )

            seen: list[dict] = []
            meter = MicMeter(pactl=StubPactl(), on_level=seen.append)  # type: ignore[arg-type]

            async def run():
                st = await meter.start()
                self.assertTrue(st["running"])
                await asyncio.sleep(0.2)
                await meter.stop()
                self.assertFalse(meter.active)
                self.assertGreater(len(seen), 0)
                self.assertTrue(all(0.0 <= ev["level"] <= 1.0 for ev in seen))

            asyncio.run(run())


class BridgeMediaOpsTests(unittest.TestCase):
    def test_audio_levels_rejects_outside_home_and_send_forwards_voice_note(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            home = root / "home"
            home.mkdir()
            paths = Paths(
                config_dir=home / ".config/omarchy-signal",
                data_dir=home / ".local/share/omarchy-signal",
                state_dir=home / ".local/state/omarchy-signal",
                run_dir=root / "run",
                signal_cli_data=home / ".local/share/signal-cli",
                omarchy_theme_dir=home / "theme",
            )
            paths.run_dir.mkdir(mode=0o700)
            cfg = Config(signal_cli=str(FAKE_CLI))
            bridge = Bridge(cfg, paths)
            bridge.account = "+15550001111"

            sent_calls: list[dict] = []

            async def fake_call(method, params=None, *, timeout=None):
                sent_calls.append({"method": method, "params": params})
                return {"timestamp": 1700000001000, "results": [{"type": "SUCCESS"}]}

            bridge.supervisor.call = fake_call  # type: ignore[method-assign]

            old_home = os.environ.get("HOME")
            os.environ["HOME"] = str(home)
            try:
                # Path outside $HOME is rejected by safe_attachment_path.
                resp = asyncio.run(bridge._dispatch(1, "audioLevels", {"path": "/etc/hosts"}))
                self.assertFalse(resp["ok"])
                self.assertEqual(resp["code"], "invalid")

                # Voice note under $HOME forwards voiceNote: True and persists voiceNote=True.
                vn = home / "note.wav"
                _write_tone_wav(vn, rate=8000, seconds=0.4)
                resp2 = asyncio.run(bridge._dispatch(2, "send", {
                    "conversation": "number:+15550002222", "attachments": [str(vn)], "voiceNote": True,
                }))
                self.assertTrue(resp2["ok"], resp2)
                self.assertEqual(len(sent_calls), 1)
                self.assertTrue(sent_calls[0]["params"].get("voiceNote"))
                hist = bridge.store.history("number:+15550002222", limit=5)
                self.assertEqual(len(hist), 1)
                self.assertTrue(hist[0].attachments[0].voice_note)
                conv = bridge.store.conversation("number:+15550002222")
                self.assertEqual(conv.last_preview, "[voice message]")
            finally:
                bridge.store.close()
                if old_home is not None:
                    os.environ["HOME"] = old_home


if __name__ == "__main__":
    unittest.main()
