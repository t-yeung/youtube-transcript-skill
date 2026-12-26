"""python3 -m unittest discover tests   (no extra packages, no network)"""
import subprocess, sys, tempfile, unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1] / "skills/youtube-transcript/scripts"
sys.path.insert(0, str(SCRIPTS))
import yt2text as y


class Links(unittest.TestCase):
    def test_accepts_single_videos(self):
        for u in ("https://youtu.be/abcdefghijk?si=x", "https://www.youtube.com/watch?list=PL1&v=abcdefghijk&t=3",
                  "youtube.com/shorts/abcdefghijk"):
            self.assertEqual(y.URL_RE.match(u)[1], "abcdefghijk", u)

    def test_rejects_everything_else(self):
        for u in ("https://evil.com/watch?v=abcdefghijk", "https://youtube.com.evil.com/watch?v=abcdefghijk",
                  "https://www.youtube.com/@channel", "file:///etc/passwd"):
            self.assertIsNone(y.URL_RE.match(u), u)


class Captions(unittest.TestCase):
    def pick(self, lang, subs=(), auto=()):
        return y.pick_caption({"language": lang, "subtitles": dict.fromkeys(subs), "automatic_captions": dict.fromkeys(auto)})

    def test_prefers_manual_captions_in_the_spoken_language(self):
        self.assertEqual(self.pick("en", ["zh-Hans", "en"], ["en-orig"]), ("en", True))

    def test_ignores_a_translation_when_original_auto_captions_exist(self):
        self.assertEqual(self.pick("en", ["zh-Hans"], ["en-orig", "zh"]), ("en-orig", False))

    def test_no_captions(self):
        self.assertEqual(self.pick(None, ["live_chat"]), (None, False))


class Check(unittest.TestCase):
    def run_check(self, raw, corrected, *flags):
        with tempfile.TemporaryDirectory() as d:
            a, b = Path(d, "raw.txt"), Path(d, "c.md")
            a.write_text(raw, encoding="utf-8"); b.write_text(corrected, encoding="utf-8")
            return subprocess.run([sys.executable, str(SCRIPTS / "yt2text.py"), "check", str(a), str(b), *flags],
                                  capture_output=True, text=True, encoding="utf-8", env={"PYTHONIOENCODING": "utf-8", "PYTHONUTF8": "1"})

    zh = [f"[{i // 60:02}:{i % 60:02}] " + "今天我们来聊一聊市场的变化" * 8 for i in range(0, 900, 30)]

    def test_complete_text_passes(self):
        self.assertEqual(self.run_check("\n".join(self.zh), "\n\n".join(self.zh)).returncode, 0)

    def test_missing_part_is_found(self):
        self.assertEqual(self.run_check("\n".join(self.zh), "\n\n".join(self.zh[:8] + self.zh[22:])).returncode, 1)

    def test_bilingual_needs_a_translation(self):
        en = [f"[00:{i:02}] " + "this is a short test sentence " * 6 for i in (0, 25, 50)]
        both = [x + "\n\n" + "这是一句测试用的话" * 6 for x in en]
        self.assertEqual(self.run_check("\n".join(en), "\n\n".join(en)).returncode, 0)
        self.assertEqual(self.run_check("\n".join(en), "\n\n".join(en), "--bilingual").returncode, 1)
        self.assertEqual(self.run_check("\n".join(en), "\n\n".join(both), "--bilingual").returncode, 0)


class Safety(unittest.TestCase):
    def test_tampered_model_is_deleted(self):
        def fake_curl(cmd, **kw):
            Path(cmd[cmd.index("-o") + 1]).write_bytes(b"not the real model")
        with tempfile.TemporaryDirectory() as d, mock.patch.object(y, "CACHE", Path(d)), \
                mock.patch.object(y.subprocess, "run", fake_curl):
            with self.assertRaisesRegex(RuntimeError, "fingerprint"):
                y.model()
            self.assertEqual([p for p in Path(d).rglob("*") if p.is_file()], [])

    def test_results_folder_pointing_elsewhere_is_refused(self):
        with tempfile.TemporaryDirectory() as d, tempfile.TemporaryDirectory() as other, mock.patch.object(y, "ROOT", Path(d)):
            Path(d, "jobs").mkdir(); Path(d, "jobs/abcdefghijk").symlink_to(other)
            with self.assertRaises(RuntimeError):
                y.job_dir("abcdefghijk")


class Setup(unittest.TestCase):
    def test_installer_embeds_the_same_program(self):
        t = (SCRIPTS / "youtube-setup.sh").read_text(encoding="utf-8")
        body = t.split("<<'PYEOF'\n", 1)[1].split("PYEOF\n", 1)[0]
        self.assertEqual(body, (SCRIPTS / "yt2text.py").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
