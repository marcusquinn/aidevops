#!/usr/bin/env python3
"""Retrieve YouTube captions first, with local ASR or explicitly selected hosted API."""

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn

import argparse
import html
from http.client import HTTPSConnection
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import parse_qs, urlencode, urlparse


VIDEO_ID = re.compile(r"^[A-Za-z0-9_-]{11}$")
LANGUAGE = re.compile(r"^[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8})?$|^all$")
REGIONAL = re.compile(r"^([A-Za-z]{2,3})-(?:[A-Za-z]{2}|\d{3})$")
TIMING = re.compile(
    r"(?P<start>\d{2}:\d{2}:\d{2}[,.]\d{3})\s*-->\s*"
    r"(?P<end>\d{2}:\d{2}:\d{2}[,.]\d{3})"
)


def video_id(value):
    parsed = urlparse(value)
    if parsed.scheme or parsed.netloc:
        if parsed.scheme != "https" or parsed.hostname not in (
            "youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"
        ):
            raise ValueError("Only HTTPS YouTube video URLs or video IDs are supported")
        if parsed.hostname == "youtu.be":
            value = parsed.path.strip("/")
        elif parsed.path == "/watch":
            value = parse_qs(parsed.query).get("v", [""])[0]
        elif parsed.path.startswith("/shorts/") or parsed.path.startswith("/live/"):
            value = parsed.path.split("/")[2]
        else:
            raise ValueError("Expected a YouTube watch, shorts, or live URL")
    if not VIDEO_ID.fullmatch(value):
        raise ValueError("Invalid YouTube video ID")
    return value


def seconds(stamp):
    hours, minutes, remainder = stamp.replace(",", ".").split(":")
    return int(hours) * 3600 + int(minutes) * 60 + float(remainder)


def captions(path):
    text = path.read_text(encoding="utf-8-sig")
    segments = []
    for block in re.split(r"\n\s*\n", text.replace("\r\n", "\n")):
        lines = block.splitlines()
        timing_index = next((i for i, line in enumerate(lines) if TIMING.search(line)), None)
        if timing_index is None:
            continue
        timing = TIMING.search(lines[timing_index])
        raw = " ".join(lines[timing_index + 1:])
        cleaned = html.unescape(re.sub(r"<[^>]*>", "", raw)).strip()
        if cleaned:
            start = seconds(timing.group("start"))
            segments.append({"start": start, "duration": max(0, seconds(timing.group("end")) - start), "text": cleaned})
    return segments


def caption_attempts(language):
    """yt-dlp subtitle selections in order: uploader captions, then the
    original-speech automatic track (<lang>-orig). The plain automatic <lang>
    track can be a machine translation (tlang), which YouTube throttles with
    HTTP 429, so it is never requested unless the caller asks for "all".
    A yt-dlp config file can enable both kinds and add languages (yt-dlp
    appends --sub-langs to it): --no-write-* and a leading -all reset that."""
    uploader_only = ["--write-subs", "--no-write-auto-subs", "--sub-langs"]
    automatic_only = ["--write-auto-subs", "--no-write-subs", "--sub-langs"]
    if language == "all":
        return [["--write-subs", "--write-auto-subs", "--sub-langs", "-all,all"]]
    if language.endswith("-orig"):
        return [[*automatic_only, "-all," + language]]
    # A bare code also matches regional uploader tracks such as en-US;
    # automatic tracks carry no region, so en-US maps to en-orig.
    uploader = language if "-" in language else f"{language},{language}-.+"
    automatic = REGIONAL.sub(r"\1", language) + "-orig"
    return [[*uploader_only, "-all," + uploader], [*automatic_only, "-all," + automatic]]


def local_captions(url, language, temp):
    errors = []
    for index, selection in enumerate(caption_attempts(language)):
        attempt = temp / f"captions-{index}"
        attempt.mkdir()
        command = [
            "yt-dlp", "--no-playlist", "--skip-download", *selection,
            "--sub-format", "vtt/srt", "-o", str(attempt / "%(id)s.%(ext)s"), url,
        ]
        result = subprocess.run(command, capture_output=True, text=True, check=False)
        for path in sorted([*attempt.glob("*.vtt"), *attempt.glob("*.srt")]):
            segments = captions(path)
            if segments:
                return segments
        if result.stderr.strip():
            errors.append(result.stderr[-500:])
    print("No usable captions: " + " | ".join(errors)[-1000:], file=sys.stderr)
    return None


def preferred_audio_format(language):
    """Prefer the requested language's original track, never a fixed format ID."""
    if language == "all":
        return "ba[language_preference>0]/ba"
    return (f"ba[language^={language}][language_preference>0]/"
            f"ba[language^={language}]/ba[language_preference>0]/ba")


def local_asr(url, temp, options):
    output = temp / "asr.json"
    download = subprocess.run(
        ["yt-dlp", "--no-config", "--no-playlist", "-f", preferred_audio_format(options.language),
         "-x", "--audio-format", "wav",
         "-o", str(temp / "audio.%(ext)s"), url],
        capture_output=True, text=True, check=False,
    )
    audio = temp / "audio.wav"
    if download.returncode or not audio.is_file():
        raise ValueError("YouTube audio unavailable for local ASR (inspect yt-dlp -F, language, and ffmpeg -version)")
    helper = Path(__file__).with_name("transcription-helper.sh")
    command = [str(helper), "transcribe", str(audio), "--backend", options.backend,
               "--format", "json", "--output", str(output)]
    if options.language != "all":
        command.extend(["--language", options.language.split("-", 1)[0]])
    result = subprocess.run(command, capture_output=True, text=True, check=False)
    if result.returncode:
        raise ValueError("Local ASR failed (check installed yt-dlp, ffmpeg, and selected local backend)")
    data = json.loads(output.read_text(encoding="utf-8"))
    if not isinstance(data.get("segments"), list):
        raise ValueError("Local ASR backend did not return supported segments JSON")
    segments = [
        {"start": row["start"], "duration": row["end"] - row["start"], "text": row["text"]}
        for row in data["segments"]
    ]
    return segments, data.get("language")


def hosted(url, language):
    key = os.environ.get("TRANSCRIPTAPI_API_KEY")
    if not key:
        raise ValueError("Set TRANSCRIPTAPI_API_KEY using aidevops secret set before selecting --source api")
    params = {"video_url": url, "format": "json"}
    if language != "all":
        params["language"] = language
    connection = HTTPSConnection("transcriptapi.com", timeout=30)
    try:
        connection.request("GET", "/api/v2/youtube/transcript?" + urlencode(params),
                           headers={"Authorization": "Bearer " + key})
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError("TranscriptAPI request failed (HTTP " + str(response.status) + ")")
        data = json.load(response)
    finally:
        connection.close()
    segments = data.get("transcript")
    if not isinstance(segments, list) or not segments:
        raise ValueError("TranscriptAPI returned no segments")
    return segments, data.get("language")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("video", help="YouTube video ID or HTTPS URL")
    parser.add_argument("--source", choices=("local", "api"), default="local",
                        help="local captions then ASR (default), or explicitly billed API")
    parser.add_argument("--language", default="en", help="caption/ASR language (default: en)")
    parser.add_argument("--backend", choices=("faster-whisper", "whisper-cpp", "buzz"),
                        default="faster-whisper", help="local ASR backend if captions are absent")
    parser.add_argument("--output", type=Path, help="JSON output file; stdout if omitted")
    args = parser.parse_args()
    try:
        identifier = video_id(args.video)
        if not LANGUAGE.fullmatch(args.language):
            raise ValueError("Expected a language code such as en, fr, en-US, or all")
        url = "https://www.youtube.com/watch?v=" + identifier
        if args.source == "api":
            segments, language = hosted(url, args.language)
            source = "transcriptapi"
        else:
            temp_root = Path(os.environ.get("AIDEVOPS_TEMP_DIR", Path.home() / ".aidevops/.agent-workspace/tmp"))
            temp_root.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(prefix="aidevops-transcript-", dir=temp_root) as directory:
                segments = local_captions(url, args.language, Path(directory))
                language = args.language
                source = "captions"
                if not segments:
                    segments, language = local_asr(url, Path(directory), args)
                    source = "local-asr"
        if not segments:
            raise ValueError("No transcript segments available")
        payload = {"video_id": identifier, "source": source, "language": language,
                   "segments": segments}
        result = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
        if args.output:
            args.output.write_text(result, encoding="utf-8")
        else:
            sys.stdout.write(result)
    except (OSError, ValueError, TypeError, KeyError) as error:
        print("Transcript unavailable: " + str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
