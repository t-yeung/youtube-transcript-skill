#!/bin/bash
# YouTube transcript helper: install (once) and transcribe one video
# Usage: bash youtube-setup.sh "YouTube link"
set -e
URL="$1"
if [ "$(uname -s)" = Darwin ] && { [ "$(uname -m)" != arm64 ] || [ "$(sw_vers -productVersion | cut -d. -f1)" -lt 14 ]; }; then
  echo "✗ This needs an Apple silicon Mac with macOS 14 or later."; exit 1
fi
echo "1/2 Installing, about 2-5 minutes..."
DIR="$HOME/Movies/youtube-transcript"; HOMEDIR="$HOME/.youtube-transcript"; V="$HOMEDIR/venv"
mkdir -p "$DIR/queue" "$HOMEDIR" "$HOME/Library/LaunchAgents"
cat > "$HOMEDIR/yt2text.py" <<'PYEOF'
#!/usr/bin/env python3
"""yt2text kit v4: YouTube link -> audio -> timestamped draft transcript

  watch                          Mac background helper: handles queue/*.json ({"url": "...", "lang": "auto", "full": false})
  file <audio> --out <folder>    transcribe a local audio file
  check <raw.txt> <corrected.md> find missing parts, out-of-order timestamps and changed numbers
                                 (--bilingual: also require a Chinese translation in every English paragraph)

Each video gets jobs/<video ID>/: meta.json  audio.*  raw.txt  raw_tw.txt (mostly Mandarin)  captions.txt (if any)  status.json
"""
import argparse, collections, hashlib, json, os, re, subprocess, sys, time
from pathlib import Path

# The shared folder holds only links and results; this program lives in ~/.youtube-transcript, which is not shared
ROOT = Path(os.environ.get("YT2TEXT_ROOT", Path.home() / "Movies/youtube-transcript"))
CACHE = Path(os.environ.get("YT2TEXT_CACHE", Path.home() / ".youtube-transcript"))
BIN = Path(sys.executable).parent
REL = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models"
SV = "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2024-07-17"
# A download that does not match its fingerprint is deleted and never loaded
SHA256 = {SV + ".tar.bz2": "7d1efa2138a65b0b488df37f8b89e3d91a60676e416f515b952358d83dfd347e",
          "silero_vad.onnx": "9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6"}
# MediaTek Breeze ASR 25, for Taiwanese Mandarin and Mandarin-English mixing (Apple silicon build, pinned revision, ~2.9 GB, Mac only)
TW_REPO, TW_REV = "schsu/breeze-asr-25-mlx", "6e48985d562fcf19e80daf8bebf84fb994fb3cc7"
LANGS = ("auto", "zh", "yue", "en", "ja", "ko")
# Accept single YouTube video links only; reject everything else
URL_RE = re.compile(r"^(?:https?://)?(?:(?:www\.|m\.|music\.)?youtube\.com/(?:watch\?(?:[^\s#]*&)?v=|shorts/|live/|embed/)"
                    r"|youtu\.be/)([A-Za-z0-9_-]{11})(?![A-Za-z0-9_-])")

def hms(t):
    t = int(t); h, m, s = t // 3600, t % 3600 // 60, t % 60
    return f"{h}:{m:02}:{s:02}" if h else f"{m:02}:{s:02}"

def status(d, state, **kw):
    tmp = d / "status.tmp"
    tmp.write_text(json.dumps({"state": state, "time": time.strftime("%F %T"), **kw}, ensure_ascii=False), encoding="utf-8")
    tmp.replace(d / "status.json")
    print(state, kw, flush=True)

# ------------------------------------------------------------ download
def ytdlp(*args):
    cmd = [str(BIN / "yt-dlp"), "--ignore-config", "--no-playlist", "--no-warnings"]
    if (BIN / "deno").exists(): cmd += ["--js-runtimes", f"deno:{BIN / 'deno'}"]
    return subprocess.run(cmd + list(args), capture_output=True, text=True)

def pick_caption(info):
    """Manual captions first, then auto captions of the original audio. Returns (language, is_manual)"""
    base = lambda x: (x or "").split("-")[0]
    orig = base(info.get("language")); auto_all = info.get("automatic_captions") or {}
    auto = [k for k in auto_all if k.endswith("-orig")] or [k for k in auto_all if orig and k == info.get("language")]
    man = [k for k in (info.get("subtitles") or {}) if k != "live_chat"]
    same = [k for k in man if orig and base(k) == orig]
    if same: return same[0], True
    if auto: return auto[0], False
    return (man[0], True) if man else (None, False)       # only a translation is left: reference use only

def group(items, span=25):
    """[(seconds, text)] -> lines of '[time] text', about span seconds each"""
    out = []
    for t, x in items:
        x = re.sub(r"\s+", " ", x).strip()
        if not x: continue
        if out and t - out[-1][0] < span: out[-1][1].append(x)
        else: out.append((t, [x]))
    return "\n".join(f"[{hms(t)}] {' '.join(xs)}" for t, xs in out) + "\n"

def json3(path):
    for e in json.loads(path.read_text(encoding="utf-8")).get("events", []):
        yield e.get("tStartMs", 0) / 1000, "".join(s.get("utf8", "") for s in e.get("segs") or [])

def job_dir(name):
    """Results may only be written inside the shared folder; never follow links that point elsewhere"""
    d = ROOT / "jobs" / name; d.mkdir(parents=True, exist_ok=True)
    if d.resolve() != ROOT.resolve() / "jobs" / name or any(p.is_symlink() for p in d.iterdir()):
        raise RuntimeError("the results folder contains a link that points elsewhere; refused")
    return d

def download(vid, d, full=False):
    url = f"https://www.youtube.com/watch?v={vid}"
    status(d, "downloading")
    r = ytdlp("-J", url)
    if r.returncode: raise RuntimeError(r.stderr.strip()[-600:])
    info = json.loads(r.stdout)
    if info.get("is_live") or info.get("live_status") == "is_upcoming":
        raise RuntimeError("the live stream has not ended; try again once the replay is available")
    lang, manual = pick_caption(info)
    meta = {k: info.get(k) for k in ("id", "title", "channel", "upload_date", "duration", "language", "description")}
    meta.update(url=url, chapters=[{"start": hms(c["start_time"]), "title": c["title"]} for c in info.get("chapters") or []],
                caption=None)
    have = lambda: [p for p in d.glob("audio.*") if p.suffix not in (".part", ".ytdl")]
    # Fast mode: captions in the spoken language are used directly, no audio download. Chinese auto captions have too many errors, so those are transcribed
    def fetch_caption():
        ytdlp("--skip-download", "--write-subs" if manual else "--write-auto-subs", "--sub-langs", f"^{re.escape(lang)}$",
              "--sub-format", "json3", "-o", str(d / "cap"), url)
        got = list(d.glob("cap*.json3"))
        if not got: return False
        text = group(json3(got[0])); (d / "captions.txt").write_text(text, encoding="utf-8")
        meta["caption"] = {"lang": lang, "manual": manual}
        return text
    def save_meta(): (d / "meta.json").write_text(json.dumps(meta, ensure_ascii=False, indent=1), encoding="utf-8")
    base = lambda x: (x or "").split("-")[0]
    good = lang and ((manual and base(lang) == base(info.get("language"))) or (not manual and base(lang) == "en"))
    if good and not full:
        text = fetch_caption()
        words = len(re.findall(r"[\u3400-\u9fff]|[A-Za-z]+", text or ""))
        if words > (info.get("duration") or 0) * 0.5:      # captions with only a few lines do not count
            save_meta(); (d / "raw.txt").write_text(text, encoding="utf-8"); return None
    if not have():
        r = ytdlp("-f", "bestaudio[ext=m4a]/bestaudio/best", "-o", str(d / "audio.%(ext)s"), url)
        if r.returncode: raise RuntimeError(r.stderr.strip()[-600:])
    if lang and not meta["caption"]: fetch_caption()       # proofreading reference only; fine if unavailable
    save_meta()
    return have()[0]

# ------------------------------------------------------------ transcribe
def model():
    m = CACHE / "models"; m.mkdir(parents=True, exist_ok=True)
    def get(name, dst):
        tmp = m / (name + ".part")
        subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", str(tmp), f"{REL}/{name}"], check=True)
        with open(tmp, "rb") as f: got = hashlib.file_digest(f, "sha256").hexdigest()
        if got != SHA256[name]: tmp.unlink(); raise RuntimeError(f"{name} does not match its expected fingerprint; deleted")
        tmp.replace(dst)
    if not (m / SV / "model.int8.onnx").exists():
        tb = m / "sv.tar.bz2"; get(SV + ".tar.bz2", tb)
        subprocess.run(["tar", "xjf", str(tb), "-C", str(m)], check=True); tb.unlink()
    if not (m / "silero_vad.onnx").exists(): get("silero_vad.onnx", m / "silero_vad.onnx")
    return m / SV, m / "silero_vad.onnx"

def ffmpeg():
    try:
        import imageio_ffmpeg; return imageio_ffmpeg.get_ffmpeg_exe()
    except Exception: return "ffmpeg"

def transcribe_tw(d, wav, spans, hint):
    """Second draft: better than SenseVoice on slurred Taiwanese Mandarin and Mandarin-English mixing, but slow and Mandarin only"""
    import mlx_whisper, opencc
    from huggingface_hub import snapshot_download
    cc = opencc.OpenCC("t2s"); m = CACHE / "models" / "breeze-asr-25-mlx"
    status(d, "transcribing", step="Taiwanese Mandarin model", done="00:00")
    if not (m / ".ok").exists():
        snapshot_download(TW_REPO, revision=TW_REV, local_dir=m, allow_patterns=["config.json", "weights.safetensors"]); (m / ".ok").touch()
    big = []                               # merge up to 28 s: the model sees 30 s at a time, and more context means fewer errors
    for s0, e0 in spans:
        if big and s0 - big[-1][1] < 2 * 16000 and e0 - big[-1][0] < 28 * 16000: big[-1][1] = e0
        else: big.append([s0, e0])
    segs, last = [], time.time()
    for s0, e0 in big:
        lo = max(0, s0 - 4000)
        r = mlx_whisper.transcribe(wav(lo, e0 + 4000), path_or_hf_repo=str(m), language="zh", initial_prompt=hint or None,
                                   condition_on_previous_text=False, temperature=(0.0, 0.2, 0.4))
        for g in r["segments"]:
            t = cc.convert(g["text"].strip())
            if t: segs.append((lo / 16000 + g["start"], t))
        if time.time() - last > 5: last = time.time(); status(d, "transcribing", step="Taiwanese Mandarin model", done=hms(s0 / 16000))
    if segs: (d / "raw_tw.txt").write_text(group(segs), encoding="utf-8")
    return bool(segs)

def transcribe(audio, d, lang="auto", hint=""):
    """Language is detected per segment, so mixed Mandarin, Cantonese and English works"""
    import numpy as np, sherpa_onnx, opencc
    cc = opencc.OpenCC("t2s")
    D, vadp = model()
    rec = sherpa_onnx.OfflineRecognizer.from_sense_voice(model=str(D / "model.int8.onnx"), tokens=str(D / "tokens.txt"),
            language=lang, use_itn=True, num_threads=max(2, (os.cpu_count() or 4) // 2))
    status(d, "transcribing", done="00:00")
    p = subprocess.run([ffmpeg(), "-nostdin", "-v", "error", "-i", str(audio), "-vn", "-ac", "1", "-ar", "16000", "-f", "s16le", "-"], capture_output=True)
    pcm = np.frombuffer(p.stdout, np.int16); n = len(pcm)
    if p.returncode or not n: raise RuntimeError("could not decode the audio")
    wav = lambda i, j: pcm[max(0, i):j].astype(np.float32) / 32768
    # 1) find speech; 2) merge neighbours into segments of up to 15 s with 0.25 s padding. Short cuts lose sentence starts and context, which adds many errors
    cfg = sherpa_onnx.VadModelConfig(); cfg.silero_vad.model = str(vadp); cfg.sample_rate = 16000
    cfg.silero_vad.min_silence_duration = 0.35; cfg.silero_vad.max_speech_duration = 15
    vad = sherpa_onnx.VoiceActivityDetector(cfg, buffer_size_in_seconds=60)
    spans = []
    def drain():
        while not vad.empty():
            s0 = vad.front.start; e0 = s0 + len(vad.front.samples); vad.pop()
            if spans and s0 - spans[-1][1] < 0.7 * 16000 and e0 - spans[-1][0] < 15 * 16000: spans[-1][1] = e0
            else: spans.append([s0, e0])
    for i in range(0, n, 512): vad.accept_waveform(wav(i, i + 512)); drain()
    vad.flush(); drain()
    seen, segs, last = collections.Counter(), [], time.time()
    for s0, e0 in spans:
        st = rec.create_stream(); st.accept_waveform(16000, wav(s0 - 4000, e0 + 4000)); rec.decode_stream(st)
        t = cc.convert(st.result.text.strip())
        if t: segs.append((s0 / 16000, t)); seen[st.result.lang.strip("<|>")] += (e0 - s0) / 16000
        if time.time() - last > 5: last = time.time(); status(d, "transcribing", done=hms(s0 / 16000))
    if not segs: raise RuntimeError("no speech found")
    (d / "raw.txt").write_text(group(segs), encoding="utf-8")
    tot = sum(seen.values()); tw = "skipped (not mostly Mandarin)"
    if lang in ("auto", "zh") and seen["zh"] / tot > 0.5:
        try: tw = "yes" if transcribe_tw(d, wav, spans, hint) else "no result"
        except ImportError: tw = "not installed (Mac only)"
        except Exception as e: tw = "failed: " + str(e)[-300:]    # a failure here does not affect the first draft
    status(d, "done", raw_tw=tw, duration=hms(n / 16000), chars=sum(len(t) for _, t in segs),
           languages={k: f"{v / tot:.0%}" for k, v in seen.most_common()})

# ------------------------------------------------------------ commands
def cmd_watch(a):
    import fcntl
    CACHE.mkdir(parents=True, exist_ok=True); lock = open(CACHE / "lock", "w"); fcntl.flock(lock, fcntl.LOCK_EX)   # one at a time
    q = ROOT / "queue"; q.mkdir(exist_ok=True)
    while True:
        jobs = sorted(q.glob("*.json"), key=lambda p: p.stat().st_mtime)
        if not jobs: break
        j = jobs[0]; d = None
        try:
            if j.is_symlink(): raise ValueError("a job file must not be a link")
            spec = json.loads(j.read_text(encoding="utf-8")); m = URL_RE.match(str(spec.get("url", "")).strip())
            if not m: raise ValueError("not a link to a single YouTube video")
            lang = spec.get("lang") if spec.get("lang") in LANGS else "auto"
            d = job_dir(m[1])
            audio = download(m[1], d, bool(spec.get("full"))); meta = json.loads((d / "meta.json").read_text(encoding="utf-8"))
            (d / "raw_tw.txt").unlink(missing_ok=True)
            if audio is None: status(d, "done", source="captions", caption=meta["caption"]); j.unlink(missing_ok=True); continue
            transcribe(audio, d, lang, f"{meta.get('channel') or ''}, {meta.get('title') or ''}."[:80])
        except Exception as e:
            try: d = d or job_dir("_error")
            except Exception: print("error", e, flush=True); j.unlink(missing_ok=True); continue
            status(d, "error", job=j.name, message=str(e)[-600:])
        j.unlink(missing_ok=True)

def cmd_file(a):
    d = Path(a.out); d.mkdir(parents=True, exist_ok=True); transcribe(a.audio, d, a.lang)

TS = re.compile(r"\[((?:\d+:)?\d{1,2}:\d{2})\]")
def blocks(path):
    parts = TS.split(Path(path).read_text(encoding="utf-8"))
    sec = lambda x: sum(int(p) * k for p, k in zip(reversed(x.split(":")), (1, 60, 3600)))
    clean = lambda x: re.sub(r"\(https?://[^)]*\)", "", x)
    return [(sec(t), clean(x)) for t, x in zip(parts[1::2], parts[2::2])]

def cmd_check(a):
    raw, cor = blocks(a.raw), blocks(a.corrected); bad = 0
    if not cor: sys.exit("✗ no [time] marks in the corrected text")
    for x, y in zip(cor, cor[1:]):
        if y[0] <= x[0]: bad += 1; print(f"✗ timestamps out of order: {hms(x[0])} is followed by {hms(y[0])}")
    alltext = " ".join(x for _, x in raw); en = len(re.findall(r"[A-Za-z]+", alltext)) > 3 * len(re.findall(r"[\u3400-\u9fff]", alltext))
    size = lambda s: len(re.findall(r"[A-Za-z]+(?:['’][A-Za-z]+)?" if en else r"[\u3400-\u9fff]|[A-Za-z]+|\d+", s))
    if en and a.bilingual:                 # every English paragraph needs its Chinese translation
        for t, x in cor:
            w, z = size(x), len(re.findall(r"[\u3400-\u9fff]", x))
            if w > 15 and z < 0.7 * w: bad += 1; print(f"✗ paragraph at {hms(t)}: {w} English words but only {z} Chinese characters; translation missing or too short")
    edges = [t for i, (t, _) in enumerate(cor)]
    if raw[0][0] + 30 < edges[0]: bad += 1; print(f"✗ the opening is missing: the draft starts at {hms(raw[0][0])}")
    # compare lengths in windows of at least 3 minutes, cut at the corrected text's paragraph starts
    i = 0
    while i < len(edges):
        k = i + 1
        while k < len(edges) and edges[k] - edges[i] < 180: k += 1
        lo, hi = edges[i], edges[k] if k < len(edges) else 10 ** 9
        r = sum(size(x) for t, x in raw if lo - 1 <= t < hi - 1); c = sum(size(x) for _, x in cor[i:k])
        if r > 80 and not 0.75 <= c / r <= 1.25:
            bad += 1; print(f"✗ from {hms(lo)}: draft {r} words, corrected {c} ({c / r:.0%}); something may be missing or added")
        i = k
    nums = lambda bs: collections.Counter(re.findall(r"\d+(?:\.\d+)?%?", " ".join(x for _, x in bs).replace(",", "")))
    lost, new = nums(raw) - nums(cor), nums(cor) - nums(raw)
    if lost or new: print(f"· numbers changed, confirm each one: only in the draft {list(lost)[:40]}; only in the corrected text {list(new)[:40]}")
    print("✓ nothing missing" if not bad else f"{bad} to look at"); sys.exit(bool(bad))

if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    s = p.add_subparsers(dest="c", required=True); s.add_parser("watch")
    f = s.add_parser("file"); f.add_argument("audio"); f.add_argument("--out", default="out"); f.add_argument("--lang", default="auto", choices=LANGS)
    k = s.add_parser("check"); k.add_argument("raw"); k.add_argument("corrected"); k.add_argument("--bilingual", action="store_true")
    a = p.parse_args(); {"watch": cmd_watch, "file": cmd_file, "check": cmd_check}[a.c](a)
PYEOF
rm -f "$DIR/yt2text.py" "$DIR/install.sh"   # old versions kept these in the shared folder; remove them
[ -x "$HOMEDIR/boot/bin/uv" ] || { python3 -m venv "$HOMEDIR/boot"; "$HOMEDIR/boot/bin/python" -m pip install -q uv==0.14.0; }
[ -x "$V/bin/python" ] || "$HOMEDIR/boot/bin/uv" venv -q --python 3.12 "$V"
cat > "$HOMEDIR/requirements.txt" <<'REQ'
anyio==4.16.0
brotli==1.2.1
certifi==2026.11.20
charset-normalizer==3.5.3
click==8.5.1
deno==2.9.10
filelock==4.7.0
fsspec==2026.9.0
h11==0.16.0
hf-xet==1.8.2
httpcore2==2.18.2
httpx2==2.18.2
huggingface-hub==2.8.0
idna==3.22
imageio-ffmpeg==0.8.2
jinja2==3.1.6
llvmlite==0.50.0
markupsafe==3.0.4
mlx==0.29.4
mlx-metal==0.29.4
mlx-whisper==0.4.3
more-itertools==11.2.1
mpmath==1.3.0
mutagen==1.48.1
networkx==3.7
numba==0.68.1
numpy==2.5.5
opencc-python-reimplemented==0.1.7
packaging==26.4
pycryptodomex==3.24.2
pyyaml==6.0.5
regex==2026.12.25
requests==2.34.2
scipy==1.18.1
setuptools==84.2.1
sherpa-onnx==2.0.4
sherpa-onnx-core==2.0.4
sympy==1.14.0
tiktoken==0.14.0
torch==2.16.0
tqdm==4.70.2
truststore==0.10.5
typing-extensions==4.16.0
urllib3==2.8.1
uv==0.14.0
websockets==17.4
yt-dlp==2026.12.12
yt-dlp-ejs==0.9.0
REQ
"$HOMEDIR/boot/bin/uv" pip install -q --python "$V/bin/python" -r "$HOMEDIR/requirements.txt"
touch "$DIR/.request"
PLIST="$HOME/Library/LaunchAgents/io.github.youtube-transcript-skill.plist"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>io.github.youtube-transcript-skill</string>
  <key>ProgramArguments</key><array>
    <string>/bin/bash</string><string>-c</string>
    <string>cd "$HOMEDIR" &amp;&amp; echo "v4 \$(date +%s)" &gt; "$DIR/.last_run"; "$V/bin/python" -I yt2text.py watch &gt;&gt; auto.log 2&gt;&amp;1; echo "v4 \$(date +%s)" &gt; "$DIR/.last_run"</string>
  </array>
  <key>WatchPaths</key><array><string>$DIR/.request</string></array>
  <key>StartInterval</key><integer>120</integer>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>RunAtLoad</key><true/>
</dict></plist>
PL
launchctl unload "$PLIST" 2>/dev/null || true
launchctl load "$PLIST"
echo "✅ The helper is installed."
[ -n "$URL" ] || exit 0
ID=$(printf '%s' "$URL" | sed -nE 's#.*(youtu\.be/|[?&]v=|shorts/|live/)([A-Za-z0-9_-]{11}).*#\2#p')
[ -n "$ID" ] || { echo "✗ Not a YouTube video link: $URL"; exit 1; }
J="$DIR/jobs/$ID"; mkdir -p "$J"; rm -f "$J/status.json"
echo "{\"url\":\"https://www.youtube.com/watch?v=$ID\",\"lang\":\"auto\"}" > "$DIR/queue/$ID.json"
date > "$DIR/.request"
echo "2/2 Working. Videos with captions take seconds; others are transcribed, which takes longer. Keep the Mac awake..."
for _ in $(seq 1440); do
  S=$(cat "$J/status.json" 2>/dev/null || true)
  case "$S" in
    *'"state": "done"'*) echo; echo "✅ Done. Drag raw.txt, meta.json and (if present) raw_tw.txt and captions.txt from the folder that just opened into a Claude chat."; open "$J"; exit 0;;
    *'"state": "error"'*) echo; echo "✗ Something went wrong. Send this line to Claude:"; echo "$S"; exit 1;;
  esac
  printf .; sleep 5
done
echo; echo "Not finished yet; it continues in the background. Results: $J"
