# youtube-transcript-skill

Paste a YouTube link, get a proofread, sectioned, timestamped transcript in your own Google Drive.

It is a skill for Claude plus a small helper that runs on your Mac. It is built for the shows that ordinary tools get wrong: Mandarin, Cantonese, Taiwanese accents, and speakers who switch into English mid-sentence.

## How it works

| Step | Who | What happens |
|---|---|---|
| 1. Pick a video | You | Anything worth reading instead of watching |
| 2. Paste the link | You | In a Claude desktop chat that has your Movies folder connected |
| 3. Get a draft | Helper on your Mac | Uses captions if they are good enough; otherwise downloads the audio and transcribes it locally |
| 4. Proofread | Claude | Fixes wrong words, names and numbers, adds sections and clickable timestamps, marks anything uncertain with 【?】 |
| 5. Save | Claude | Creates a Google Doc in your "YouTube Transcripts" folder |

- **Mixed languages.** The language is detected for each short segment, so speakers can move between Mandarin, Cantonese and English.
- **Two drafts for Mandarin.** SenseVoice is fast; Breeze ASR 25 understands Taiwanese accents. Claude compares both.
- **Nothing quietly dropped.** `yt2text.py check` compares the draft with the final text and reports missing parts, out-of-order timestamps and changed numbers.
- **Optional translation.** English shows can be saved as English plus Chinese, paragraph by paragraph.

## Requirements

- An Apple silicon Mac with macOS 14 or later, `python3`, and about 5 GB of free space
- Claude with skills; the Claude desktop app and the Google Drive connector for the automatic flow

## Install

1. Get the code, read the installer, then run it once:
   ```bash
   git clone https://github.com/t-yeung/youtube-transcript-skill.git
   cd youtube-transcript-skill
   less skills/youtube-transcript/scripts/youtube-setup.sh
   bash skills/youtube-transcript/scripts/youtube-setup.sh
   ```
2. Add the skill to Claude: zip the `skills/youtube-transcript` folder and upload it as a skill, or copy it to `~/.claude/skills/` for Claude Code.

## Use

**Automatic:** open a chat in the Claude desktop app, connect your Movies folder, and paste a link.

**Manual:**
```bash
bash skills/youtube-transcript/scripts/youtube-setup.sh "https://www.youtube.com/watch?v=VIDEO_ID"
```
When it finishes, a folder opens. Drag `raw.txt`, `meta.json` and, if present, `raw_tw.txt` and `captions.txt` into a Claude chat.

## Privacy and security

- The helper runs in the background as your user and checks for new links every two minutes. It never asks for administrator rights.
- The program lives in `~/.youtube-transcript`, outside the shared folder. `~/Movies/youtube-transcript` holds only links and results, and nothing in it is run as a program.
- It accepts links to single YouTube videos only, and refuses results folders that point elsewhere.
- It does not read cookies, passwords or browser data, and does not sign in to anything.
- Audio stays on your Mac. The text you ask Claude to proofread is sent to Claude, and the result goes to your Google Drive.
- Python packages are pinned to exact versions, the speech models downloaded from GitHub are checked against a SHA-256 fingerprint, and the Hugging Face model is pinned to one revision. Nothing updates itself.

To uninstall (your transcripts in `~/Movies/youtube-transcript` are kept):
```bash
launchctl unload ~/Library/LaunchAgents/io.github.youtube-transcript-skill.plist
rm -rf ~/Library/LaunchAgents/io.github.youtube-transcript-skill.plist ~/.youtube-transcript
```

## Responsible use

Only process content you have the right to use, and follow YouTube's Terms of Service, which generally do not allow downloading, and your local copyright law. Transcripts are for personal study and research; do not publish full transcripts of other people's shows. The tool does not bypass sign-ins, memberships, age limits or region limits.

This project is not affiliated with YouTube, Google or Anthropic.

## Known limits

- Apple silicon Macs with macOS 14 or later only. On Linux, `yt2text.py file` can transcribe a local audio file, without the Taiwanese accent model.
- No speaker recognition.
- Names and nicknames are still the most likely errors. Listen to the original before quoting.
- Drafts write Chinese in Simplified characters.
- When YouTube changes, downloads can fail until the pinned `yt-dlp` version in `youtube-setup.sh` is updated.

## Tests

```bash
python3 -m unittest discover tests
```

## Built with

[yt-dlp](https://github.com/yt-dlp/yt-dlp), [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx), [SenseVoice](https://github.com/FunAudioLLM/SenseVoice), [Silero VAD](https://github.com/snakers4/silero-vad), [Breeze ASR 25](https://huggingface.co/MediaTek-Research/Breeze-ASR-25) ([MLX conversion](https://huggingface.co/schsu/breeze-asr-25-mlx)), [mlx-whisper](https://github.com/ml-explore/mlx-examples) and [OpenCC](https://github.com/yichen0831/opencc-python). No models are included in this repository; they are downloaded during use and keep their own licenses.

## License

[MIT](LICENSE)
