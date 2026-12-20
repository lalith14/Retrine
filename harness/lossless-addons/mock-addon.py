#!/usr/bin/env python3
"""A stand-in for BitChord add-ons, on loopback only, for harness/lossless-addons/check.m.

  mock-addon.py --make-flac OUT.flac        20 s of stereo noise as FLAC (afconvert), served as every song's file
  mock-addon.py --serve DIR --port-file F   serves DIR/song.flac and the add-ons below, writes the port to F

Add-ons, each under its own base path (the protocol's token-bearing path):
  /good/   answers every endpoint; refuses any search or stream not asking for its Hi-Res quality option
  /busy/   answers its manifest, then HTTP 429 to everything; /busy/count reads how many searches it was sent
  /empty/  answers its manifest and has nothing
"""
import argparse
import json
import os
import random
import subprocess
import sys
import tempfile
import threading
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

SONGS = {
    "test song": {"id": "t1", "title": "Test Song", "artist": "Harness Band", "duration": 20, "format": "flac",
                  "audioQuality": "HI_RES_LOSSLESS"},
    "preview song": {"id": "p1", "title": "Preview Song", "artist": "Harness Band", "duration": 120, "format": "flac"},
}
MANIFEST = {
    "good": {"id": "good", "name": "Good Mock", "version": "1", "resources": ["search", "stream"],
             "settings": [{"key": "quality", "default": "HIGH", "options": [
                 {"value": "LOW"}, {"value": "HIGH"}, {"value": "HI_RES_LOSSLESS", "label": "Hi-Res FLAC"}]},
                 {"key": "region", "default": "AU"}]},
    "busy": {"id": "busy", "name": "Busy Mock", "resources": ["search", "stream"]},
    "empty": {"id": "empty", "name": "Empty Mock", "resources": ["search", "stream"]},
}


def make_flac(path):
    with tempfile.TemporaryDirectory() as tmp:
        raw = os.path.join(tmp, "song.wav")
        with wave.open(raw, "wb") as out:
            out.setnchannels(2)
            out.setsampwidth(2)
            out.setframerate(44100)
            out.writeframes(random.Random(7).randbytes(44100 * 20 * 4))
        subprocess.run(["afconvert", "-f", "flac", "-d", "flac", raw, path], check=True)


class Handler(BaseHTTPRequestHandler):
    busy_searches = 0
    lock = threading.Lock()
    root = "."

    def log_message(self, *args):
        pass

    def send(self, status, body=b"", kind="application/json", headers=None):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def json(self, value, status=200):
        self.send(status, json.dumps(value).encode())

    def file(self):
        data = open(os.path.join(self.root, "song.flac"), "rb").read()
        wanted = self.headers.get("Range", "")
        if wanted.startswith("bytes="):
            first, _, last = wanted[6:].partition("-")
            start, end = int(first or 0), min(int(last) if last else len(data) - 1, len(data) - 1)
            self.send(206, data[start:end + 1], "audio/flac", {"Content-Range": f"bytes {start}-{end}/{len(data)}"})
        else:
            self.send(200, data, "audio/flac")

    def do_GET(self):
        url = urlsplit(self.path)
        query = {key: values[-1] for key, values in parse_qs(url.query).items()}
        parts = [part for part in url.path.split("/") if part]
        if parts == ["files", "song.flac"]:
            return self.file()
        if len(parts) < 2 or parts[0] not in MANIFEST:
            return self.send(404)
        addon, endpoint = parts[0], parts[1]
        if endpoint == "manifest.json":
            return self.json(MANIFEST[addon])
        if addon == "busy":
            if endpoint == "count":
                return self.json({"searches": Handler.busy_searches})
            with Handler.lock:
                Handler.busy_searches += 1
            return self.send(429, b"{}", headers={"Retry-After": "1"})
        if addon == "empty":
            return self.json({"tracks": []} if endpoint == "search" else {}, 200 if endpoint == "search" else 404)
        # good: the declared default for region, and quality negotiated to its Hi-Res option.
        if query.get("quality") != "HI_RES_LOSSLESS" or query.get("region") != "AU":
            return self.json({"error": f"wrong settings {query}"}, 400)
        if endpoint == "search":
            text = query.get("q", "").lower()
            return self.json({"tracks": [song for key, song in SONGS.items() if key in text]})
        if endpoint == "stream" and len(parts) == 3 and parts[2] in ("t1", "p1"):
            base = f"http://{self.headers.get('Host')}"
            return self.json({"url": f"{base}/files/song.flac", "codec": "flac", "quality": "Hi-Res FLAC"})
        return self.send(404)


def serve(root, port_file):
    Handler.root = root
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(port_file + ".tmp", "w") as out:
        out.write(str(server.server_address[1]))
    os.replace(port_file + ".tmp", port_file)
    server.serve_forever()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--make-flac")
    parser.add_argument("--serve")
    parser.add_argument("--port-file")
    args = parser.parse_args()
    if args.make_flac:
        make_flac(args.make_flac)
    elif args.serve and args.port_file:
        serve(args.serve, args.port_file)
    else:
        parser.print_usage(sys.stderr)
        sys.exit(2)
