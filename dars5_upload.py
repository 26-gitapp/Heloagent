#!/usr/bin/env python3
"""Download the 8 lesson-5 (analytic geometry) videos from the user's own
Telegram channels and upload them to the user's YouTube channel as UNLISTED,
one at a time (download -> upload -> delete local file).

Designed to run on a GitHub-hosted runner (fast internet, no proxy needed).
Secrets come from environment variables only; nothing secret is printed.

Required env:
  TG_API_ID        Telegram api_id (number) of the "Helo App" (my.telegram.org)
  TG_SESSION_B64   base64 of the existing Telethon user.session file
                   (the saved session; no re-login needed)
  YT_CLIENT_ID, YT_CLIENT_SECRET, YT_REFRESH_TOKEN
                   YouTube Data API v3 OAuth credentials (see get_refresh_token.py)
Optional env:
  TG_API_HASH      Only needs to be non-empty for an existing session
                   (verified 2026-12-05: a dummy 32-zero hash connects fine).
                   Defaults to 32 zeros.
  ONLY            comma-separated video keys from videos.json to run
                   (default: all 8). Example: ONLY=karami-01,azizi-03
  WORKDIR         where to stage downloads (default: ./stage)

Usage: python3 dars5_upload.py
Output: links.json  (key -> YouTube video id / URL), kept as a workflow artifact.
"""

import base64
import json
import os
import sys
import time

import asyncio

from google.oauth2.credentials import Credentials
from googleapiclient.discovery import build
from googleapiclient.errors import HttpError
from googleapiclient.http import MediaFileUpload
from telethon import TelegramClient
from telethon.tl.types import PeerChannel

MANIFEST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "videos.json")
SESSION_PATH = "user.session"
LINKS_PATH = "links.json"


def log(msg):
    print(msg, flush=True)


def load_manifest():
    with open(MANIFEST, encoding="utf-8") as f:
        return json.load(f)


def youtube_service():
    creds = Credentials(
        token=None,
        refresh_token=os.environ["YT_REFRESH_TOKEN"],
        client_id=os.environ["YT_CLIENT_ID"],
        client_secret=os.environ["YT_CLIENT_SECRET"],
        token_uri="https://oauth2.googleapis.com/token",
        scopes=["https://www.googleapis.com/auth/youtube.upload"],
    )
    return build("youtube", "v3", credentials=creds)


def upload_to_youtube(service, path, title, description):
    body = {
        "snippet": {
            "title": title,
            "description": description,
            "categoryId": "27",  # Education
        },
        "status": {"privacyStatus": "unlisted"},
    }
    media = MediaFileUpload(path, chunksize=8 * 1024 * 1024, resumable=True)
    req = service.videos().insert(
        part="snippet,status", body=body, media_body=media
    )
    response = None
    while response is None:
        status, response = req.next_chunk()
        if status:
            log(f"  YouTube upload {int(status.progress() * 100)}%")
    video_id = response["id"]
    return f"https://www.youtube.com/watch?v={video_id}"


async def download_one(client, video, workdir):
    """Download one Telegram message's video. Retries 3 times."""
    channel = PeerChannel(video["channel_id"])
    fname = f"{video['key']}.mp4"
    path = os.path.join(workdir, fname)
    for attempt in range(1, 4):
        try:
            msg = await client.get_messages(channel, ids=video["message_id"])
            if msg is None or not msg.media:
                raise RuntimeError(f"message {video['message_id']} has no media")
            log(f"Downloading {video['key']} (msg {video['message_id']}, "
                f"~{video['size_mb']} MB, attempt {attempt})")
            await client.download_media(msg.media, file=path)
            size = os.path.getsize(path)
            log(f"  downloaded {size / 1024 / 1024:.0f} MB -> {path}")
            if size < 10 * 1024 * 1024:
                raise RuntimeError(f"suspiciously small file: {size} bytes")
            return path
        except Exception as exc:  # noqa: BLE001 - retry then re-raise
            log(f"  download attempt {attempt} failed: {exc}")
            if attempt == 3:
                raise
            await asyncio.sleep(10 * attempt)
    raise RuntimeError("unreachable")


async def main():
    only = os.environ.get("ONLY", "").strip()
    only_keys = [k.strip() for k in only.split(",") if k.strip()] or None
    workdir = os.environ.get("WORKDIR", "stage")
    os.makedirs(workdir, exist_ok=True)

    api_id = int(os.environ["TG_API_ID"])
    api_hash = os.environ.get("TG_API_HASH") or ("0" * 32)
    session_b64 = os.environ["TG_SESSION_B64"]
    with open(SESSION_PATH, "wb") as f:
        f.write(base64.b64decode(session_b64))
    os.chmod(SESSION_PATH, 0o600)

    manifest = load_manifest()
    videos = manifest["videos"]
    if only_keys:
        videos = [v for v in videos if v["key"] in only_keys]
        if not videos:
            raise SystemExit(f"no videos match ONLY={only}")
    log(f"Plan: {len(videos)} video(s): {[v['key'] for v in videos]}")

    if os.path.exists(LINKS_PATH):
        with open(LINKS_PATH, encoding="utf-8") as f:
            links = json.load(f)
    else:
        links = {}

    service = youtube_service()
    client = TelegramClient(SESSION_PATH, api_id, api_hash)
    await client.connect()
    try:
        me = await client.get_me()
        log(f"Telegram connected as user_id={me.id}")
        for video in videos:
            key = video["key"]
            if key in links:
                log(f"Skipping {key}: already uploaded -> {links[key]}")
                continue
            path = await download_one(client, video, workdir)
            try:
                log(f"Uploading {key} to YouTube (unlisted)")
                url = upload_to_youtube(
                    service, path, video["title"], video["description"]
                )
                log(f"  {key} -> {url}")
                links[key] = url
                with open(LINKS_PATH, "w", encoding="utf-8") as f:
                    json.dump(links, f, ensure_ascii=False, indent=2)
            finally:
                if os.path.exists(path):
                    os.remove(path)
                    log(f"  deleted staged file {path}")
    finally:
        await client.disconnect()
        # Never leave the session file on the runner disk longer than needed.
        if os.path.exists(SESSION_PATH):
            os.remove(SESSION_PATH)

    log(f"DONE. {len(links)} link(s) in {LINKS_PATH}")
    for key, url in links.items():
        log(f"  {key}: {url}")


if __name__ == "__main__":
    asyncio.run(main())
