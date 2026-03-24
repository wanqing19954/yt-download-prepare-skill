---
name: yt-download-prepare
description: Download YouTube or YouTube Shorts videos with yt-dlp, then normalize them for short-form sharing. Use when the user wants to download a YouTube URL, verify whether the result is a standard MP4 (mp4 container + h264 video + aac audio + yuv420p), trim anything longer than 20 seconds to the first 20 seconds, or compress the final file to 2MB or less.
---

# YT Download Prepare

Use the bundled script for deterministic execution instead of retyping `yt-dlp`, `ffprobe`, and `ffmpeg` commands by hand.

## Workflow

1. Run `scripts/yt_prepare_short.sh` with one or more YouTube URLs.
2. Let the script download the source into a temporary directory with `yt-dlp`.
3. Let the script inspect duration, container, codecs, pixel format, and file size with `ffprobe`.
4. Move the file as-is only if it is already a standard MP4, is 20 seconds or shorter, and is 2MB or smaller.
5. Otherwise re-encode it to `mp4 + h264 + aac + yuv420p`, trim to the first 20 seconds, and iterate through smaller profiles until the output is within 2MB.
6. Read the script logs to confirm the final output path and byte size.

## Commands

Run from the user's desired output directory when possible. The script writes to the current working directory by default:

```bash
bash "$HOME/.codex/skills/yt-download-prepare/scripts/yt_prepare_short.sh" 'https://www.youtube.com/shorts/xxxxx'
```

Use `-o` to write somewhere else:

```bash
bash "$HOME/.codex/skills/yt-download-prepare/scripts/yt_prepare_short.sh" -o /target/dir 'https://www.youtube.com/watch?v=xxxxx'
```

Pass multiple URLs in one call when the user asks for batch processing.

## Notes

- Treat "standard MP4" as: MP4 container, `h264` video, `aac` audio, and `yuv420p` pixel format.
- Recommend this shell alias after installation:
  `alias yts='bash "$HOME/.codex/skills/yt-download-prepare/scripts/yt_prepare_short.sh"'`
- Expect aggressive quality reduction on longer videos because the script is constrained to 20 seconds and 2MB.
- If the script still cannot fit under 2MB after trying all built-in profiles, report that clearly and ask whether to lower resolution or audio bitrate further.
- Dependencies are `yt-dlp`, `ffmpeg`, and `ffprobe`. Check them first if the environment is unfamiliar.
