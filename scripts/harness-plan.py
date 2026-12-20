#!/usr/bin/env python3
"""Choose and run the Mac harnesses a change needs.

The harness list lives here (one place).  For each harness the tweak files it
builds are derived from its build scripts and the quoted imports of its own
sources, then closed over quoted imports.  ``plan`` prints a GitHub Actions
matrix (at most five shards) and ``run`` executes one shard sequentially.
Python 3 standard library only: the plan job runs on ubuntu with no Apple SDK.

    harness-plan.py explain <path>...
    harness-plan.py plan --changed-from <file|-> [--all] [--github-output PATH]
    harness-plan.py run --names "Pitch" "Palette"
    harness-plan.py run --shard 1/5 --names pitch,palette
"""

import argparse
import ast
from collections import Counter
import fcntl
import io
import json
import os
import plistlib
import posixpath
import re
import runpy
import select
import shlex
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import ExitStack, contextmanager, nullcontext
from functools import lru_cache
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
TWEAK = "tweak/Sources"

# CI names, commands and Theos requirements; ``dir`` is the harness directory.
# simulator marks entries that launch simulator apps (or names their opt-in flag).
# Explicit weights estimate CI minutes. Mutation checks prove a check catches its
# bug while it is written; they run by hand, not on every push.
HARNESSES = [
    {"name": "Clover shaders", "dir": "shader-port", "theos": True,
     "run": "bash harness/shader-port/check.sh && bash harness/shader-port/native-cards.sh && bash harness/shader-port/draft.sh && bash vendor/clover-wgsl/smoke.sh"},
    {"name": "DJ queue", "dir": "dj-queue", "theos": True,
     "run": "sh harness/dj-queue/check.sh"},
    {"name": "Glass notice", "dir": "glass-notice", "theos": True,
     "run": "sh harness/glass-notice/check.sh"},
    {"name": "Tab organizer backup", "dir": "backup", "weight": 8, "simulator": True,
     "run": "sh harness/backup/build.sh"},
    {"name": "Flag catalog", "dir": "launch", "builders": ["harness/launch/build.sh"],
     "run": "python3 -B harness/launch/check.py"},
    {"name": "Tab organizer editor", "dir": "addtab", "theos": True, "weight": 8, "simulator": True, "mixed": True,
     "builders": ["harness/addtab/build.sh"], "run": "sh harness/addtab/check.sh"},
    {"name": "Tab bar rendering", "dir": "tabbar", "theos": True, "weight": 16, "simulator": True,
     "builders": ["harness/tabbar/build.sh"],
     "run": "sh harness/tabbar/fade-check.sh && sh harness/tabbar/bar-check.sh"},
    {"name": "Legacy tab bar", "dir": "tabbar", "theos": True, "weight": 8, "simulator": True,
     "builders": ["harness/tabbar/build.sh"], "run": "sh harness/tabbar/legacy-check.sh"},
    {"name": "Data migration", "dir": "data-migration",
     "run": "bash harness/data-migration/build.sh"},
    {"name": "Unavailable clip storage", "dir": "data-migration", "theos": True,
     "run": "bash harness/data-migration/clip-unavailable.sh"},
    {"name": "Page zoom", "dir": "page-zoom", "theos": True, "weight": 8, "simulator": True,
     "run": "python3 harness/page-zoom/check.py"},
    {"name": "AutoMix facts", "dir": "automix",
     "run": "sh harness/automix/check.sh"},
    {"name": "AutoMix activity", "dir": "automix", "theos": True,
     "run": "sh harness/automix/activity-check.sh"},
    {"name": "AutoMix glow and status", "dir": "automix", "theos": True,
     "run": "sh harness/automix/ui-check.sh"},
    {"name": "Album notes", "dir": "album-notes", "theos": True,
     "run": "bash harness/album-notes/build.sh"},
    {"name": "Album counts", "dir": "album-counts", "theos": True,
     "run": "bash harness/album-counts/check.sh && sh harness/album/search-check.sh"},
    {"name": "Album cover", "dir": "album", "theos": True, "weight": 5,
     "run": "sh harness/album/cover-check.sh"},
    {"name": "Album cover menu", "dir": "album-cover-menu",
     "run": "sh harness/album-cover-menu/check.sh"},
    {"name": "Album cover choices", "dir": "album-covers",
     "run": "python3 harness/album-covers/check.py && sh harness/artwork-studio/check.sh"},
    {"name": "Local cover election", "dir": "animated-covers", "theos": True, "weight": 12, "simulator": True,
     "run": "python3 harness/animated-covers/check.py"},
    {"name": "Artist logo choices", "dir": "artist-logos",
     "builders": ["harness/artist-logos/build.sh"],
     "run": "python3 harness/artist-logos/check.py"},
    {"name": "Artist logo editor", "dir": "artist", "theos": True, "weight": 10, "simulator": True,
     "builders": ["harness/artist/build.sh"],
     "run": "python3 harness/artist/title-check.py --logos"},
    {"name": "Artist hidden releases", "dir": "artist", "theos": True, "weight": 10, "simulator": True,
     "builders": ["harness/artist/build.sh"],
     "run": "python3 harness/artist/hidden-releases-check.py"},
    {"name": "Header decoder suspension", "dir": "album", "theos": True, "weight": 19, "simulator": True,
     "builders": ["harness/album/build.sh", "harness/artist/build.sh"],
     "run": "bash harness/album/motion-visibility.sh"},
    {"name": "Album faces and row more", "dir": "album", "theos": True, "weight": 32, "simulator": True, "mixed": True,
     "run": "sh harness/album/build.sh && sh harness/album/faces-more-check.sh"},
    {"name": "Appearance accent", "dir": "appearance-accent", "theos": True,
     "run": "bash harness/appearance-accent/check.sh"},
    {"name": "Redesigned themes", "dir": "theme", "theos": True,
     "run": "bash harness/theme/check.sh"},
    {"name": "Browsing backgrounds", "dir": "app-background", "theos": True,
     "run": "bash harness/app-background/check.sh"},
    {"name": "Search result rows", "dir": "search", "theos": True,
     "run": "bash harness/search/result-rows.sh"},
    {"name": "Appearance rows", "dir": "appearance-page",
     "run": "bash harness/appearance-page/rows-check.sh"},
    {"name": "Motion and haptics", "dir": "motion-policy",
     "run": "sh harness/motion-policy/check.sh"},
    {"name": "Floating settings bar", "dir": "appearance-page", "theos": True, "weight": 8, "simulator": True,
     "run": "sh harness/appearance-page/bar-check.sh"},
    {"name": "Explicit badges", "dir": "ui-refinements", "theos": True,
     "run": "bash harness/ui-refinements/badge-check.sh"},
    {"name": "Settings search", "dir": "settings-search",
     "run": "sh harness/settings-search/build.sh"},
    {"name": "Home podcasts", "dir": "home-podcasts", "theos": True,
     "run": "bash harness/home-podcasts/check.sh"},
    {"name": "Home header", "dir": "home-header", "theos": True,
     "run": "sh harness/home-header/check.sh"},
    {"name": "Home shortcut tiles", "dir": "home-tiles",
     "run": "sh harness/home-tiles/check.sh"},
    {"name": "Home Following", "dir": "home", "theos": True,
     "run": "sh harness/home/check.sh"},
    {"name": "Library and page headers", "dir": "library", "theos": True,
     "run": "sh harness/library/header-check.sh"},
    {"name": "Settings bars inset", "dir": "settings-bars",
     "run": "sh harness/settings-bars/build.sh"},
    {"name": "Ad block hubs", "dir": "adblock", "theos": True,
     "run": "sh harness/adblock/build.sh"},
    {"name": "Free fonts registration", "dir": "fonts",
     "run": "sh harness/fonts/build.sh"},
    {"name": "Player visualiser", "dir": "player-visualiser",
     "run": "sh harness/player-visualiser/build.sh"},
    {"name": "Now playing bar text", "dir": "now-playing-bar", "theos": True,
     "run": "bash harness/now-playing-bar/check.sh"},
    {"name": "Artwork clear", "dir": "artwork-clear",
     "run": "sh harness/artwork-clear/build.sh"},
    {"name": "Meaning translation", "dir": "meaning-translate",
     "run": "sh harness/meaning-translate/build.sh"},
    {"name": "Artist artwork", "dir": "artist-artwork",
     "run": "bash harness/artist-artwork/build.sh"},
    {"name": "Artist profiles", "dir": "artist-profile", "theos": True,
     "run": "bash harness/artist-profile/check.sh"},
    {"name": "Artist photo", "dir": "artist-artwork", "theos": True,
     "run": "sh harness/artist-artwork/photo-check.sh"},
    {"name": "Artist cut-out Play", "dir": "artist",
     "run": "bash harness/artist/cutout-check.sh"},
    {"name": "Album credits", "dir": "album-credits",
     "run": "sh harness/album-credits/build.sh && harness/album-credits/build/album-credits-check"},
    {"name": "Audio effects routes", "dir": "audio-effects",
     "run": "sh harness/audio-effects/build.sh route && harness/audio-effects/build/route-check"},
    {"name": "Audio effects format text", "dir": "audio-effects",
     "run": "sh harness/audio-effects/build.sh format && harness/audio-effects/build/audio-format-check"},
    {"name": "Audio effects presets", "dir": "audio-effects",
     "run": "sh harness/audio-effects/build.sh presets && harness/audio-effects/build/preset-files-check"},
    {"name": "Automatic translation settings", "dir": "auto-translation-settings",
     "run": "sh harness/auto-translation-settings/check.sh"},
    {"name": "AutoEq offline", "dir": "autoeq",
     "run": "sh harness/autoeq/build.sh && harness/autoeq/build/autoeq-check"},
    {"name": "Clean links", "dir": "clean-links",
     "run": "sh harness/clean-links/build.sh && harness/clean-links/build/clean-links-check"},
    {"name": "Connection test settings", "dir": "connection-test-settings",
     "run": "sh harness/connection-test-settings/check.sh"},
    {"name": "Driver auth and redaction", "dir": "driver",
     "run": "sh harness/driver/auth-check.sh && sh harness/driver/command-check.sh && python3 harness/driver/phone-check.py"},
    {"name": "Fluid clips", "dir": "fluid-clip",
     "run": "sh harness/fluid-clip/build.sh && harness/fluid-clip/build/fluid-clip"},
    {"name": "Haptic track", "dir": "haptics",
     "run": "sh harness/haptics/build.sh && harness/haptics/build/track"},
    {"name": "Hangul pronunciation", "dir": "hangul-pronunciation",
     "run": "bash harness/hangul-pronunciation/check.sh && bash harness/hangul-pronunciation/settings.sh"},
    {"name": "Liveprog guard", "dir": "liveprog-guard",
     "run": "python3 harness/liveprog-guard/run.py"},
    {"name": "Gesture hold speed", "dir": "gesture-hold",
     "run": "sh harness/gesture-hold/check.sh"},
    {"name": "Head gestures", "dir": "head-gestures", "simulator": "HEAD_GESTURES_SIM",
     "run": "sh harness/head-gestures/build.sh && harness/head-gestures/build/head-gestures"},
    {"name": "Keyboard commands", "dir": "keyboard-commands",
     "run": "sh harness/keyboard-commands/build.sh"},
    {"name": "Keyboard top controller", "dir": "keyboard-top-controller",
     "run": "sh harness/keyboard-top-controller/build.sh"},
    {"name": "Listening stats", "dir": "listening-stats", "theos": True,
     "run": "sh harness/listening-stats/build.sh && harness/listening-stats/build/listening-stats"},
    {"name": "Local files and LRC", "dir": "local-files", "theos": True,
     "run": "sh harness/local-files/build.sh"},
    {"name": "Local file Find Info", "dir": "local-files",
     "run": "python3 harness/local-files/suggest-build.py"},
    {"name": "Lyrics menu translation", "dir": "lyrics",
     "run": "sh harness/lyrics/translation-check.sh"},
    {"name": "Lyrics clips", "dir": "lyrics-clip",
     "run": "sh harness/lyrics-clip/build.sh && harness/lyrics-clip/build/lyrics-clip"},
    {"name": "Lyrics backgrounds", "dir": "lyrics-background",
     "run": "sh harness/lyrics-background/build.sh"},
    {"name": "Lyrics PiP text", "dir": "lyrics-pip", "theos": True,
     "run": "sh harness/lyrics-pip/build.sh && harness/lyrics-pip/build/lyrics-pip"},
    {"name": "Lossless add-ons", "dir": "lossless-addons", "theos": True,
     "run": "sh harness/lossless-addons/check.sh"},
    {"name": "Lyrics sources", "dir": "lyrics-sources",
     "run": "sh harness/lyrics-sources/build.sh"},
    {"name": "Genius lyrics", "dir": "genius-lyrics",
     "run": "sh harness/genius-lyrics/build.sh"},
    {"name": "Offline lyrics store", "dir": "lyrics-store",
     "run": "sh harness/lyrics-store/build.sh"},
    {"name": "Lyrics state and concurrent walk", "dir": "lyrics-sources",
     "run": "sh harness/lyrics-sources/state-build.sh"},
    {"name": "Lyrics translation and AI", "dir": "lyrics-translation",
     "run": "sh harness/lyrics-translation/build.sh && harness/lyrics-translation/build/check --auto-retry-only"},
    {"name": "Bulk lyrics translation", "dir": "bulk-translate",
     "run": "sh harness/bulk-translate/build.sh"},
    {"name": "On-device kept translation", "dir": "lyrics-translation",
     "run": "bash harness/lyrics-translation/ondevice-kept-check.sh"},
    {"name": "Moving artwork", "dir": "motion",
     "run": "sh harness/motion/build.sh && harness/motion/build/motion"},
    {"name": "Native declutter", "dir": "native-declutter",
     "run": "sh harness/native-declutter/check.sh"},
    {"name": "Now playing", "dir": "now-playing", "theos": True,
     "run": "sh harness/now-playing/build.sh"},
    {"name": "Palette", "dir": "palette",
     "run": "sh harness/palette/build.sh && harness/palette/build/palette-check"},
    {"name": "Player field palette", "dir": "palette",
     "run": "bash harness/palette/field-check.sh"},
    {"name": "Pitch", "dir": "pitch",
     "run": "sh harness/pitch/build.sh && harness/pitch/build/pitch"},
    {"name": "Speed and pitch restore", "dir": "song-audio", "theos": True,
     "run": "sh harness/song-audio/restore-check.sh"},
    {"name": "Library Add thumbnail reuse", "dir": "library", "theos": True,
     "run": "sh harness/library/action-check.sh"},
    {"name": "Player title notification", "dir": "player", "theos": True,
     "run": "sh harness/player/title-notification-check.sh"},
    {"name": "Player title style", "dir": "player", "theos": True,
     "run": "sh harness/player/title-style-check.sh"},
    {"name": "Player repeat transitions", "dir": "player",
     "run": "sh harness/player/repeat-check.sh"},
    {"name": "Player lyrics layout", "dir": "player", "theos": True, "weight": 24, "simulator": True, "mixed": True,
     "builders": ["harness/player/build.sh", "harness/now-playing-bar/check.sh"],
     "run": "sh harness/player/lyrics-layout-check.sh"},
    {"name": "Player lyrics open", "dir": "player", "theos": True, "weight": 9, "simulator": True,
     "builders": ["harness/player/build.sh"], "run": "python3 harness/player/ui-check.py lyrics-open lyrics-open-offline lyrics-placeholder lyrics-placeholder-line"},
    {"name": "Player Connect volume", "dir": "player", "theos": True,
     "run": "sh harness/player/volume-check.sh"},
    {"name": "Player volume layout", "dir": "player",
     "run": "sh harness/player/volume-layout-check.sh"},
    {"name": "Player progress timers", "dir": "player", "theos": True,
     "run": "sh harness/player/progress-check.sh"},
    {"name": "Player progress tail", "dir": "player", "theos": True, "weight": 9, "simulator": True,
     "builders": ["harness/player/build.sh"], "run": "python3 harness/player/ui-check.py rail-tail"},
    {"name": "Player backdrop ink", "dir": "player",
     "run": "sh harness/player/backdrop-ink-check.sh"},
    {"name": "Player motion lifecycle", "dir": "player",
     "run": "sh harness/player/motion-lifecycle-check.sh && sh harness/custom-video/check.sh"},
    {"name": "Player footer disc", "dir": "player", "theos": True,
     "run": "sh harness/player/footer-disc-check.sh"},
    {"name": "Player footer route", "dir": "player", "theos": True,
     "run": "sh harness/player/route-check.sh"},
    {"name": "Player podcast buffering", "dir": "player", "theos": True,
     "run": "sh harness/player/buffering-check.sh"},
    {"name": "Redesigned podcast", "dir": "podcast", "theos": True,
     "run": "sh harness/podcast/check.sh"},
    {"name": "Player scroll layout", "dir": "player", "theos": True,
     "run": "sh harness/player/scroll-layout-check.sh"},
    {"name": "Player video and podcast", "dir": "player", "theos": True,
     "run": "sh harness/player/video-podcast-check.sh"},
    {"name": "Player DJ title slot", "dir": "player", "theos": True, "weight": 8, "simulator": True,
     "run": "sh harness/player/dj-title-slot-check.sh"},
    {"name": "Player floating pills", "dir": "player", "theos": True,
     "run": "sh harness/player/floating-pills-check.sh"},
    {"name": "Queue history", "dir": "queue-history",
     "run": "sh harness/queue-history/check.sh"},
    {"name": "Queue toast", "dir": "queue-toast",
     "run": "sh harness/queue-toast/check.sh"},
    {"name": "Queue playing bars", "dir": "player",
     "run": "sh harness/player/queue-check.sh"},
    {"name": "Page playing bars", "dir": "album", "theos": True, "weight": 16, "simulator": True,
     "builders": ["harness/album/build.sh", "harness/artist/build.sh", "harness/playlist/build.sh"],
     "run": "python3 harness/album/playing-bars-check.py"},
    {"name": "Pinned menu claim", "dir": "system-menu", "theos": True,
     "run": "bash harness/system-menu/pinned-check.sh"},
    {"name": "Legacy dropdown and alert", "dir": "system-menu", "theos": True,
     "run": "bash harness/system-menu/group-check.sh"},
    {"name": "Legacy sheet menus", "dir": "system-menu", "theos": True, "weight": 8, "simulator": True,
     "builders": ["harness/system-menu/build.sh"], "run": "sh harness/system-menu/legacy-check.sh"},
    {"name": "Podcast chapters menu", "dir": "system-menu", "theos": True,
     "run": "sh harness/system-menu/chapters-check.sh"},
    {"name": "Song menu album", "dir": "system-menu",
     "run": "sh harness/system-menu/song-check.sh"},
    {"name": "Home hooks on other pages", "dir": "home-tiles", "theos": True,
     "run": "bash harness/home-tiles/label-scroll-check.sh"},
    {"name": "Volume bar haptics", "dir": "haptics-page",
     "run": "sh harness/haptics-page/volume-check.sh"},
    {"name": "Player lyric line", "dir": "player-lyric-line",
     "run": "sh harness/player-lyric-line/build.sh"},
    {"name": "Player lyric preview margin", "dir": "player-lyric-line", "theos": True,
     "run": "sh harness/player-lyric-line/margin-check.sh"},
    {"name": "Playlist chip row", "dir": "playlist", "theos": True,
     "run": "sh harness/playlist/chip-check.sh && bash harness/liked-songs/check.sh"},
    {"name": "Player refinements", "dir": "player-refinements", "theos": True,
     "run": "sh harness/player-refinements/check.sh"},
    {"name": "Player upcoming tracks", "dir": "player",
     "run": "sh harness/player/upcoming-tracks-check.sh"},
    {"name": "Player settings", "dir": "player", "theos": True, "weight": 15, "simulator": True,
     "run": "python3 harness/player/ui-check.py settings"},
    {"name": "Player background sheet", "dir": "player", "theos": True, "weight": 12, "simulator": True,
     "run": "python3 harness/player/ui-check.py cold-still cold-colors background-sheet sheet-photo sheet-photo-sound"},
    {"name": "Player CD cover", "dir": "player", "theos": True, "weight": 9, "simulator": True,
     "run": "python3 harness/player/ui-check.py cd"},
    {"name": "Player visualizer shuffle and heat", "dir": "player", "theos": True, "weight": 9, "simulator": True,
     "run": "python3 harness/player/ui-check.py shuffle heat"},
    {"name": "Player AutoMix UI", "dir": "player", "theos": True, "weight": 11, "simulator": True,
     "run": "python3 harness/player/ui-check.py automix"},
    {"name": "Preferences and counters", "dir": "prefs",
     "run": "sh harness/prefs/check.sh"},
    {"name": "Radio modes", "dir": "radio-modes",
     "run": "sh harness/radio-modes/build.sh"},
    {"name": "Right-to-left layout", "dir": "rtl", "theos": True, "weight": 8, "simulator": True,
     "run": "sh harness/rtl/check.sh"},
    {"name": "Song audio retention", "dir": "song-audio",
     "run": "sh harness/song-audio/build.sh"},
    {"name": "Signing sheet", "dir": "signing",
     "run": "bash harness/signing/check.sh"},
    {"name": "Sing model-free", "dir": "sing",
     "run": "sh harness/sing/build.sh && harness/sing/build/sing spatial"},
    {"name": "Sing render regressions", "dir": "sing",
     "run": "OUT=harness/sing/build/render sh harness/sing/render-regressions-build.sh"},
    {"name": "Sleep timer", "dir": "sleep-timer",
     "run": "sh harness/sleep-timer/build.sh && harness/sleep-timer/build/sleep-timer"},
    {"name": "Spicy lyrics", "dir": "spicy-lyrics",
     "run": "sh harness/spicy-lyrics/build.sh"},
    {"name": "SponsorBlock", "dir": "sponsorblock",
     "run": "sh harness/sponsorblock/build.sh"},
    {"name": "SponsorBlock screens", "dir": "onboarding", "weight": 12, "simulator": True,
     "run": "sh harness/onboarding/sponsorblock-check.sh"},
    {"name": "UI refinements album menu", "dir": "ui-refinements", "theos": True,
     "run": "sh harness/ui-refinements/menu-check.sh"},
    {"name": "Update offline", "dir": "update",
     "run": "sh harness/update/offline-check.sh"},
    {"name": "Visualizer", "dir": "visualiser",
     "run": "sh harness/visualiser/build.sh && harness/visualiser/build/spectrum"},
    {"name": "Plan label", "dir": "plan-label", "theos": True,
     "run": "bash harness/plan-label/check.sh"},
]

SOURCE_SUFFIXES = {".m", ".mm", ".h", ".x", ".inc", ".c", ".cc", ".cpp", ".swift"}
SKIP_PARTS = {"build", ".build"}

# Cross-directory executable-name collisions in the host build/check scripts.
# Bundled Catalyst checks have distinct CFBundleIdentifiers; bare executables
# use their process name even when CFFIXED_USER_HOME points somewhere else.
SHARED_PREFERENCE_DOMAINS = {
    "check": {
        "adblock", "appearance-page", "driver", "genius-lyrics", "gesture-hold", "home-tiles", "local-files", "lossless-addons", "lyrics-sources",
        "lyrics-translation", "native-declutter", "player",
        "prefs", "radio-modes", "search", "spicy-lyrics", "update",
    },
    "now-playing": {"local-files", "now-playing", "shader-port"},
    "dj-check": {"adblock", "dj-queue"},
    "volume-check": {"haptics-page", "player"},
    "state-check": {"lyrics-sources", "motion"},
}

HARNESS_TERMINATION_GRACE_SECONDS = 2.0
HARNESS_GROUP_POLL_SECONDS = 0.05

IMPORT_RE = re.compile(r'^\s*#\s*(?:import|include)\s+(?:"([^"]+)"|<([^>]+)>)', re.MULTILINE)
EMBEDDED_IMPORT_RE = re.compile(r'#\s*(?:import|include)\s+"([^"]+)"')
DIRNAME_RE = re.compile(r'\$\(\s*dirname\s+(?:--\s+)?"?\$0"?\s*\)')
DEFAULT_VAR_RE = re.compile(r'\$\{([A-Za-z_]\w*|\d+):-([^{}]*)\}')
BRACE_RE = re.compile(r'([^{}]*)\{([^{}]+)\}(.*)')
WITH_NAME_RE = re.compile(r'\.with_name\(\s*["\']([^"\']+)["\']\s*\)')
QUOTED_STRING_RE = re.compile(r'''["']([^"'\n]+)["']''')
FIXTURE_STRING_RE = re.compile(r'["\'](fixtures/[^"\'\n]+)["\']')
SEARCH_PATH_FLAGS = ("-isystem", "-iframework", "-I", "-L", "-F")
DEFAULT_MAX_SHARDS = 5
PLAN_TIERS = ("full", "fast", "weekly")
WEEKLY_ONLY = {
    "Header decoder suspension", "Legacy sheet menus", "Legacy tab bar", "Player background sheet",
    "Artist logo editor", "Page playing bars", "Local cover election", "Page zoom",
}


def repo_rel(path):
    return path.relative_to(REPO).as_posix()


def harness_files(hdir):
    """Every source-ish file in a harness directory, build output excluded."""
    root = REPO / hdir
    files = []
    if not root.is_dir():
        return files
    for path in root.rglob("*"):
        if not path.is_file():
            continue
        rel = repo_rel(path)
        if any(part in SKIP_PARTS for part in rel.split("/")):
            continue
        files.append(rel)
    return sorted(files)


def normalize_dirname(text, script_dir):
    return DIRNAME_RE.sub(script_dir, text).replace("${0%/*}", script_dir)


def expand_default_vars(text, values):
    for _ in range(4):
        updated = DEFAULT_VAR_RE.sub(
            lambda m: values[m.group(1)] if values.get(m.group(1)) else m.group(2),
            text,
        )
        if updated == text:
            break
        text = updated
    return text


def shell_vars(text, script_dir):
    """Resolve the shell variables the build scripts use for repo paths.

    ``SRC=../../tweak/Sources``, ``SRC=$(cd "$HERE/../.." && pwd)/tweak/Sources``,
    ``VENDOR=../../vendor/audio`` and ``FX=$SRC/Shared/AudioEffects`` all
    become repo-relative paths.
    """
    values = {"HERE": script_dir}
    for line in text.splitlines():
        match = re.match(r"\s*([A-Za-z_]\w*)=(.*)$", line)
        if not match:
            continue
        name, raw = match.group(1), match.group(2)
        if name in values:
            continue
        raw = normalize_dirname(raw, script_dir)
        raw = expand_default_vars(raw, values)
        raw = substitute(raw, values)
        if "mktemp" in raw or "xcrun" in raw:
            continue
        if re.match(r'"?\$[1-9]"?(?:\s|$)', raw.strip()) and name.upper() in values:
            values[name] = values[name.upper()]
            continue
        # ``$(cd "$HERE/../.." && pwd)/tweak/Sources``: the cd'ed directory
        # plus whatever follows the substitution.
        best = None
        for cd in re.finditer(r'\$\(\s*(?:CDPATH=\s*)?cd\s+(?:--\s+)?([^&]+?)\s*&&\s*pwd\s*\)([^\s"\'`;|&]*)', raw):
            # ``HERE`` is repo-relative, so ``"$HERE/../.."`` normalises to
            # the repo root ('').
            source = cd.group(1).strip().strip('"\'')
            normalized = posixpath.normpath(source)
            if normalized.startswith(".."):
                normalized = posixpath.normpath(posixpath.join(script_dir, source))
            base = None if normalized.startswith("..") else ("" if normalized == "." else normalized)
            if base is not None:
                suffix = cd.group(2).lstrip("/").rstrip("}):,")
                best = posixpath.normpath(posixpath.join(base, suffix)) if base else (suffix or ".")
                break
        if best is None:
            for token in TOKEN_RE.findall(raw.replace('"', "").replace("'", "")):
                if "$" in token:
                    continue
                resolved = resolve_path_token(token, script_dir)
                if resolved and (best is None or len(resolved[0]) > len(best)):
                    best = resolved[0]
                elif "/" in token and exact_case(REPO / TWEAK / token) and (REPO / TWEAK / token).is_file():
                    if best is None or len(token) > len(best):
                        best = token
        if best:
            values[name] = best
    return values


def substitute(text, values):
    for name in sorted(values, key=len, reverse=True):
        value = values[name]
        text = text.replace("${%s}" % name, value)
        text = text.replace("$%s" % name, value)
    return text


def expand_braces(token):
    match = BRACE_RE.match(token)
    if not match or "," not in match.group(2):
        return [token]
    prefix, middle, suffix = match.groups()
    expanded = []
    for option in middle.split(","):
        expanded.extend(expand_braces(prefix + option + suffix))
    return expanded


def expand_glob_token(token, script_dir):
    token = token.rstrip(".,:=+_/").lstrip(":=+_")
    if not token or "/" not in token or "$" in token or token.startswith("~"):
        return []
    if "*" not in token and "?" not in token:
        return []
    if token.startswith("/"):
        normalized = posixpath.normpath(token)
        if not normalized.startswith(str(REPO) + "/"):
            return []
        patterns = [normalized[len(str(REPO)) + 1:]]
    elif token.startswith(".."):
        patterns = [posixpath.normpath(posixpath.join(script_dir, token))]
    else:
        patterns = [
            posixpath.normpath(posixpath.join(script_dir, token)),
            posixpath.normpath(token),
        ]
    found = []
    for pattern in patterns:
        if pattern == "." or pattern.startswith("../") or pattern.startswith("/"):
            continue
        if any(part in DIR_SKIP_PARTS for part in pattern.split("/")):
            continue
        for path in sorted(REPO.glob(pattern)):
            if not path.is_file():
                continue
            rel = repo_rel(path)
            if rel == PLANNER_PATH or any(part in DIR_SKIP_PARTS for part in rel.split("/")):
                continue
            found.append(rel)
        if found:
            break
    return found


TOKEN_RE = re.compile(r"""[^\s"';|&()<>`]+""")
FLAG_PREFIXES = ("-isystem", "-iframework", "-include", "-I", "-L", "-F", "-o")
# Directories whose contents are not enumerated: output trees and Git metadata.
DIR_SKIP_PARTS = {"build", ".build", ".git"}


def resolve_path_token(token, script_dir, from_flag=False):
    """Resolve one shell word to (repo path, is_dir), or None.

    Relative words are tried from the script's directory and from the repo
    root; absolute words must be inside the repo.  ``$THEOS``-style words and
    globs are skipped.
    """
    token = token.rstrip(".,:=+_/").lstrip(":=+_")
    for prefix in FLAG_PREFIXES:
        if token.startswith(prefix) and len(token) > len(prefix):
            token = token[len(prefix):]
            from_flag = True
            break
    token = token.rstrip(".,:=/*")
    # Only path-like words: a bare word such as ``build`` in ``OUT=build`` or
    # ``Makefile`` in prose is not a dependency by itself.  A word given to
    # ``-I``/``-isystem`` is a directory even without a slash.  ``~`` paths
    # are outside the repo.
    if not token or (not from_flag and "/" not in token and "." not in token):
        return None
    if any(marker in token for marker in ("$", "*", "?")) or token.startswith("~"):
        return None
    if token.startswith("/"):
        normalized = posixpath.normpath(token)
        if not normalized.startswith(str(REPO) + "/"):
            return None
        candidates = [normalized[len(str(REPO)) + 1:]]
    else:
        if token.startswith("~") or token.startswith(".."):
            candidates = [posixpath.normpath(posixpath.join(script_dir, token))]
        else:
            candidates = [
                posixpath.normpath(posixpath.join(script_dir, token)),
                posixpath.normpath(token),
            ]
    for candidate in candidates:
        if candidate == "." or candidate.startswith("../"):
            continue
        # Build output is not an input (a local run leaves these behind).
        if any(part in DIR_SKIP_PARTS for part in candidate.split("/")):
            continue
        path = REPO / candidate
        if not exact_case(path):
            continue
        return candidate, path.is_dir()
    return None


def exact_case(path):
    """Existence with Ubuntu's case-sensitive semantics, even on a Mac."""
    try:
        current = REPO
        for part in path.relative_to(REPO).parts:
            if part not in os.listdir(current):
                return False
            current = current / part
    except (OSError, ValueError):
        return False
    return True


def directory_files(directory):
    """Every file under a directory, minus build output and Git metadata."""
    found = set()
    root = REPO / directory
    if not root.is_dir():
        return found
    for path in root.rglob("*"):
        if not path.is_file():
            continue
        rel = repo_rel(path)
        if rel == "scripts/harness-plan.py":
            continue
        if any(part in DIR_SKIP_PARTS for part in rel.split("/")):
            continue
        found.add(rel)
    return found


def reference_paths(text, script_dir):
    """Classify repo paths named in a piece of shell into files, search dirs, positional dirs, and build dirs."""
    files, search_dirs, positional_dirs, build_dirs = set(), set(), set(), set()
    # Quotes are gone by now only if the script had none around a path with
    # variables; remove them so ``"$SRC"/Foo.m`` is one path.
    text = text.replace('"', "").replace("'", "")
    for line in text.splitlines():
        prev = ""
        prev_prev = ""
        for match in TOKEN_RE.finditer(line):
            token = match.group(0)
            if re.match(r"^[A-Za-z_]\w*=", token):
                rhs = token.split("=", 1)[1]
                for part in expand_braces(rhs):
                    globbed = expand_glob_token(part, script_dir)
                    if globbed:
                        files.update(globbed)
                        continue
                    resolved = resolve_path_token(part, script_dir)
                    if resolved:
                        (search_dirs if resolved[1] else files).add(resolved[0])
            else:
                is_search_flag = any(token.startswith(flag) and len(token) > len(flag) for flag in SEARCH_PATH_FLAGS)
                from_search_prev = prev in SEARCH_PATH_FLAGS
                from_cd = prev == "cd" or (prev == "--" and prev_prev == "cd")
                from_git_c = prev == "-C" and prev_prev == "git"
                from_make_c = prev == "-C" and prev_prev in ("make", "gmake")
                for part in expand_braces(token):
                    globbed = expand_glob_token(part, script_dir)
                    if globbed:
                        files.update(globbed)
                        continue
                    resolved = resolve_path_token(part, script_dir, from_flag=(is_search_flag or from_search_prev))
                    if not resolved:
                        continue
                    path, is_dir = resolved
                    if not is_dir:
                        files.add(path)
                    elif is_search_flag or from_search_prev or from_cd or from_git_c:
                        search_dirs.add(path)
                    elif from_make_c:
                        build_dirs.add(path)
                    else:
                        positional_dirs.add(path)
            prev_prev = prev
            prev = token
    return files, search_dirs, positional_dirs, build_dirs


def substitute_loop_var(body, var, word):
    def replace_param(match):
        op, pattern = match.group(1), match.group(2)
        if op == "##" and pattern.startswith("*"):
            needle = pattern[1:]
            idx = word.rfind(needle)
            return word[idx + len(needle):] if idx != -1 else word
        if op == "#" and pattern.startswith("*"):
            needle = pattern[1:]
            idx = word.find(needle)
            return word[idx + len(needle):] if idx != -1 else word
        if op == "%%" and pattern.endswith("*"):
            needle = pattern[:-1]
            idx = word.find(needle)
            return word[:idx] if idx != -1 else word
        if op == "%" and pattern.endswith("*"):
            needle = pattern[:-1]
            idx = word.rfind(needle)
            return word[:idx] if idx != -1 else word
        return match.group(0)

    body = re.sub(r"\$\{" + re.escape(var) + r"(##|#|%%|%)([^{}]+)\}", replace_param, body)
    return substitute(body, {var: word})


def expanded_loops(text):
    """Yield loop bodies with the loop variable set to each word.

    now-playing's ``for f in Shared/... Shared/...; do ... "$SRC/$f"`` is the
    form used in these scripts.
    """
    bodies = []
    loop_re = re.compile(r"for\s+(\w+)\s+in\s+([^;\n]+);?\s*do\b(.*?)\bdone", re.S)
    while True:
        match = loop_re.search(text)
        if not match:
            break
        var, words, body = match.groups()
        for word in words.split():
            bodies.append(substitute_loop_var(body, var, word))
        text = text[:match.start()] + text[match.end():]
    return bodies, text


def script_refs(script_rel, hdir):
    """Repo paths (files, search_dirs, build_dirs) a build/check script uses."""
    try:
        raw_text = (REPO / script_rel).read_text(errors="replace")
    except OSError:
        return set(), set(), set()
    script_dir = posixpath.dirname(script_rel)
    text = raw_text.replace("\\\n", " ")
    values = shell_vars(text, script_dir)
    text = normalize_dirname(text, script_dir)
    text = expand_default_vars(text, values)
    text = substitute(text, values)
    bodies, rest = expanded_loops(text)
    files, search_dirs, positional_dirs, build_dirs = reference_paths(rest, script_dir)
    for body in bodies:
        b_files, b_search, b_pos, b_build = reference_paths(body, script_dir)
        files |= b_files
        search_dirs |= b_search
        positional_dirs |= b_pos
        build_dirs |= b_build

    # Inline Python helpers (e.g. ``Path(sys.argv[1]).with_name("Player.h")``)
    # read sibling files next to a referenced file or inside a positional dir.
    with_names = set(WITH_NAME_RE.findall(raw_text))
    if with_names:
        parents = {posixpath.dirname(path) for path in files} | {script_dir}
        for parent in parents:
            for name in with_names:
                candidate = posixpath.normpath(posixpath.join(parent, name))
                if not candidate.startswith("../") and not any(part in DIR_SKIP_PARTS for part in candidate.split("/")):
                    path = REPO / candidate
                    if exact_case(path) and path.is_file():
                        files.add(candidate)

    quoted_strings = set(QUOTED_STRING_RE.findall(raw_text))
    for directory in positional_dirs:
        if is_broad_root(directory):
            search_dirs.add(directory)
            continue
        matched = set()
        for literal in quoted_strings:
            if "/" in literal and literal.startswith("/"):
                continue
            candidate = posixpath.normpath(posixpath.join(directory, literal))
            if not candidate.startswith(directory + "/") or any(part in DIR_SKIP_PARTS for part in candidate.split("/")):
                continue
            path = REPO / candidate
            if exact_case(path) and path.is_file():
                matched.add(candidate)
        if matched:
            files |= matched
            search_dirs.add(directory)
        else:
            build_dirs.add(directory)

    # Follow #import/#include directives generated inline by shell builders
    # (for example ``printf '#import "seek-deadline.inc"\n'``).
    for name in set(EMBEDDED_IMPORT_RE.findall(raw_text)):
        for base in [script_dir, *sorted(search_dirs), TWEAK]:
            candidate = posixpath.normpath(posixpath.join(base, name))
            if candidate.startswith("../") or any(part in DIR_SKIP_PARTS for part in candidate.split("/")):
                continue
            path = REPO / candidate
            if exact_case(path) and path.is_file():
                files.add(candidate)

    return files, search_dirs, build_dirs


def quoted_imports(rel):
    try:
        text = (REPO / rel).read_text(errors="replace")
    except OSError:
        return set()
    return {a or b for a, b in IMPORT_RE.findall(text)}


def fixture_refs(rel, hdir):
    try:
        text = (REPO / rel).read_text(errors="replace")
    except OSError:
        return set()
    found = set()
    for match in FIXTURE_STRING_RE.findall(text):
        candidate = posixpath.normpath(posixpath.join(hdir, match))
        if candidate.startswith(hdir + "/") and not any(part in DIR_SKIP_PARTS for part in candidate.split("/")):
            path = REPO / candidate
            if exact_case(path) and path.is_file():
                found.add(candidate)
    return found


def resolve_import(name, source_rel, hdir, roots):
    candidates = [posixpath.normpath(posixpath.join(root, name)) for root in roots]
    candidates += [
        posixpath.normpath(TWEAK + "/" + name),
        posixpath.normpath(posixpath.join(posixpath.dirname(source_rel), name)),
        posixpath.normpath(posixpath.join(hdir, name)),
    ]
    found = []
    seen = set()
    for candidate in candidates:
        if candidate in seen or candidate.startswith("../"):
            continue
        seen.add(candidate)
        path = REPO / candidate
        if exact_case(path) and path.is_file():
            found.append(candidate)
    return found


def is_broad_root(directory):
    """An include root such as tweak/Sources: imports are followed, files are not."""
    return directory == TWEAK or TWEAK.startswith(directory + "/") or directory in (".", "harness")


def entry_scripts(harness):
    return set(re.findall(r"[\w./-]+\.(?:sh|py)\b", harness["run"]))


def derive_deps(harness, *, shared_dir=False):
    """Files outside the harness dir that changing would affect this harness."""
    hdir = "harness/" + harness["dir"]
    own_all = harness_files(hdir)
    deps = set()
    if harness.get("simulator"):
        deps.add("harness/sim-pool.py")
    roots = set()

    # Follow executed runners, not every script beside them (manual/mutation runners stay out).
    entries = entry_scripts(harness)
    scripts = [*entries, *harness.get("builders", [])]
    seen_scripts, read_only, compiled, own_used = set(), set(), set(), set()
    for rel in scripts:
        if rel.startswith(hdir + "/"):
            own_used.add(rel)
        else:
            deps.add(rel)
    while scripts:
        rel = scripts.pop()
        if rel in seen_scripts:
            continue
        seen_scripts.add(rel)
        if rel.startswith(hdir + "/"):
            own_used.add(rel)
        else:
            deps.add(rel)
        if rel.endswith(".sh"):
            s_files, s_search, s_build = script_refs_for(rel)
            roots |= s_search
            for path in s_files:
                compiled.add(path)
                if path.startswith(hdir + "/"):
                    own_used.add(path)
                else:
                    deps.add(path)
            for directory in s_build:
                if is_broad_root(directory) or rel not in entries:
                    roots.add(directory)
                else:
                    files = directory_files(directory)
                    for path in files:
                        compiled.add(path)
                        if path.startswith(hdir + "/"):
                            own_used.add(path)
                        else:
                            deps.add(path)
        inputs, invoked, reads = script_calls(rel)
        read_only |= reads
        for path, is_dir in inputs:
            if is_dir:
                roots.add(path)
                continue
            if path not in reads:
                compiled.add(path)
            if path.startswith(hdir + "/"):
                own_used.add(path)
            else:
                deps.add(path)
        for target in invoked:
            if target.startswith(hdir + "/"):
                own_used.add(target)
            else:
                deps.add(target)
        scripts.extend(invoked - seen_scripts)

    # Quoted imports of the harness's own sources and of everything found above,
    # then the transitive closure.
    queue = list(deps - (read_only - compiled))
    seen = set(queue)
    own_seed = own_used if shared_dir else own_all
    for rel in own_seed:
        if Path(rel).suffix in SOURCE_SUFFIXES and rel not in seen:
            queue.append(rel)
            seen.add(rel)
    while queue:
        current = queue.pop()
        if current.startswith(hdir + "/"):
            own_used.update(fixture_refs(current, hdir))
        for name in quoted_imports(current):
            for resolved in resolve_import(name, current, hdir, roots):
                if resolved in seen:
                    continue
                seen.add(resolved)
                if resolved.startswith(hdir + "/"):
                    own_used.add(resolved)
                else:
                    deps.add(resolved)
                if Path(resolved).suffix in SOURCE_SUFFIXES:
                    queue.append(resolved)
    # A file in the tweak or a build input elsewhere: both count.  Single-harness
    # directories keep the directory rule at selection time; shared directories
    # select per-harness using ``own_used``.
    deps = {rel for rel in deps if not rel.startswith(hdir + "/")}
    own = sorted(own_used) if shared_dir else own_all
    return own, sorted(deps)


def script_refs_for(script_rel):
    return script_refs(script_rel, posixpath.dirname(script_rel))


def script_calls(script_rel):
    """Inputs and invoked scripts, without executing a runner or following examples in comments."""
    script_dir = posixpath.dirname(script_rel)
    text = (REPO / script_rel).read_text(errors="replace")
    inputs, calls, reads, compiled = set(), set(), set(), set()

    def keep(value, invoked=False, read_only=False):
        if not isinstance(value, (str, Path)):
            return
        resolved = resolve_path_token(str(value), script_dir)
        if resolved and not resolved[1]:
            inputs.add(resolved)
            (reads if read_only else compiled).add(resolved[0])
            if invoked and Path(resolved[0]).suffix in {".sh", ".py"}:
                calls.add(resolved[0])

    if script_rel.endswith(".py"):
        tree = ast.parse(text, filename=script_rel)
        values = {"__file__": str(REPO / script_rel)}

        def value(node):
            if isinstance(node, ast.Constant):
                return node.value
            if isinstance(node, ast.Name):
                return values.get(node.id)
            if isinstance(node, (ast.List, ast.Tuple)):
                return [value(item) for item in node.elts]
            if isinstance(node, ast.BinOp):
                left, right = value(node.left), value(node.right)
                if isinstance(node.op, ast.Div) and isinstance(left, Path) and isinstance(right, str):
                    return left / right
                if isinstance(node.op, ast.Add) and type(left) is type(right) and isinstance(left, (str, list)):
                    return left + right
            if isinstance(node, ast.Attribute) and node.attr == "parent":
                base = value(node.value)
                if isinstance(base, Path):
                    return base.parent
            if isinstance(node, ast.Subscript) and isinstance(node.value, ast.Attribute) and node.value.attr == "parents":
                base, index = value(node.value.value), value(node.slice)
                if isinstance(base, Path) and isinstance(index, int) and 0 <= index < len(base.parents):
                    return base.parents[index]
            if isinstance(node, ast.Call):
                if isinstance(node.func, ast.Name) and node.func.id == "str" and len(node.args) == 1:
                    result = value(node.args[0])
                    return str(result) if result is not None else None
                if ((isinstance(node.func, ast.Name) and node.func.id == "Path") or
                    (isinstance(node.func, ast.Attribute) and isinstance(node.func.value, ast.Name)
                     and node.func.value.id == "pathlib" and node.func.attr == "Path")) and len(node.args) == 1:
                    result = value(node.args[0])
                    return Path(result) if isinstance(result, (str, Path)) else None
                if isinstance(node.func, ast.Attribute) and node.func.attr == "resolve":
                    base = value(node.func.value)
                    if isinstance(base, Path):
                        return base.resolve()
                if isinstance(node.func, ast.Attribute) and node.func.attr == "with_name" and len(node.args) == 1:
                    base, name = value(node.func.value), value(node.args[0])
                    if isinstance(base, Path) and isinstance(name, str):
                        return base.with_name(name)
            return None

        for statement in tree.body:
            if isinstance(statement, ast.Assign):
                for target in statement.targets:
                    if isinstance(target, ast.Name):
                        values[target.id] = value(statement.value)
        for node in ast.walk(tree):
            if not isinstance(node, ast.Call):
                continue
            if isinstance(node.func, ast.Attribute):
                if node.func.attr in {"read_text", "read_bytes"}:
                    keep(value(node.func.value), read_only=True)
                    continue
                if (isinstance(node.func.value, ast.Name) and node.func.value.id == "subprocess"
                        and node.func.attr in {"run", "Popen", "check_call", "check_output", "call"} and node.args):
                    command = value(node.args[0])
                    if isinstance(command, list):
                        for word in command:
                            keep(word)
                        executable = command[0] if command else None
                        if executable in {"sh", "bash", "python", "python3"}:
                            for word in command[1:]:
                                if isinstance(word, str) and word.startswith("-"):
                                    continue
                                keep(word, invoked=True)
                                break
                        else:
                            keep(executable, invoked=True)
                    continue
            for arg in node.args:
                if isinstance(arg, ast.Starred):
                    continue
                resolved_arg = value(arg)
                if isinstance(resolved_arg, Path):
                    keep(resolved_arg)
                elif isinstance(resolved_arg, list):
                    for item in resolved_arg:
                        if isinstance(item, Path):
                            keep(item)
        return inputs, calls, reads - compiled

    text = normalize_dirname(text, script_dir)
    text = substitute(text, shell_vars(text, script_dir)).replace("\\\n", " ")
    delimiter = None
    lines = iter(text.splitlines())
    for line in lines:
        if delimiter is not None:
            if line.strip() == delimiter:
                delimiter = None
            continue
        # A quoted argument (e.g. whats-new.sh's awk program) can span physical lines.
        while True:
            lexer = shlex.shlex(line, posix=True, punctuation_chars=";&|()<>")
            lexer.whitespace_split = True
            try:
                tokens = list(lexer)
                break
            except ValueError as error:
                continuation = next(lines, None)
                if str(error) != "No closing quotation" or continuation is None:
                    raise
                line += "\n" + continuation
        for index, token in enumerate(tokens):
            if token in {"<<", "<<-"} and index + 1 < len(tokens):
                delimiter = tokens[index + 1]
        command_start = True
        interpreter = False
        for token in tokens:
            if token in {";", "&&", "||", "|", "(", ")"}:
                command_start, interpreter = True, False
            elif command_start:
                if token in {"then", "do", "else", "exec", "env"} or re.match(r"^\w+=", token):
                    continue
                interpreter = token in {"sh", "bash", "python", "python3", "source", "."}
                command_start = False
                if not interpreter:
                    keep(token, invoked=True)
            elif interpreter and not token.startswith("-"):
                keep(token, invoked=True)
                interpreter = False
    return inputs, calls, set()


def harness_weight(harness, deps):
    return harness.get("weight") or (
        8 if harness.get("simulator") is True else (3 if harness.get("theos") else 1 + min(3, len(deps) // 6))
    )


def build_index():
    dir_counts = Counter(h["dir"] for h in HARNESSES)
    index = []
    for harness in HARNESSES:
        shared_dir = dir_counts[harness["dir"]] > 1
        own, deps = derive_deps(harness, shared_dir=shared_dir)
        entry = dict(harness)
        entry["files"] = own
        entry["deps"] = deps
        entry["shared_dir"] = shared_dir
        entry["weight"] = harness_weight(harness, deps)
        entry["always"] = not any(rel.startswith(TWEAK + "/") for rel in deps)
        index.append(entry)
    return index


def dependency_root(path):
    """The directory a dependency belongs to, for the ``roots`` report."""
    if path.startswith(TWEAK + "/"):
        return TWEAK
    parts = path.split("/")
    if parts[0] == "vendor":
        return "/".join(parts[:2])
    if parts[0] == "harness":
        # harness/<dir>/<include dir> files, or a shared file such as
        # harness/scene.m, or another harness directory's sources.
        directory = posixpath.dirname(path)
        if directory == "harness":
            return path
        return "/".join(directory.split("/")[:3]) if len(parts) > 3 else directory
    return "/".join(parts[:2]) if len(parts) > 1 else path


def dependency_roots(entry):
    roots = {}
    for path in entry["deps"]:
        root = dependency_root(path)
        roots[root] = roots.get(root, 0) + 1
    return roots


def selected_for(path, index):
    path = posixpath.normpath(path)
    names = []
    for entry in index:
        hdir = "harness/" + entry["dir"]
        if entry.get("shared_dir"):
            if path in entry["files"] or path in entry["deps"]:
                names.append(entry["name"])
        elif path == hdir or path.startswith(hdir + "/") or path in entry["deps"]:
            names.append(entry["name"])
    return names


PLANNER_PATH = "scripts/harness-plan.py"


def registry_parts(source, *, check_runtime=False):
    """Return the exact bytes around the list and its literal entries keyed by name."""
    assignments = [s for s in ast.parse(source.decode("utf-8")).body
                   if isinstance(s, ast.Assign) and len(s.targets) == 1
                   and isinstance(s.targets[0], ast.Name) and s.targets[0].id == "HARNESSES"]
    if len(assignments) != 1 or not isinstance(assignments[0].value, ast.List):
        raise ValueError("expected one HARNESSES list literal")
    literal = assignments[0].value
    if any(isinstance(node, (ast.Call, ast.BinOp)) for node in ast.walk(literal)):
        raise ValueError("expected plain literals inside HARNESSES")
    entries = {}
    parsed = ast.literal_eval(literal)
    if check_runtime and parsed != HARNESSES:
        raise ValueError("runtime HARNESSES differs from the head literal")
    for entry in parsed:
        if not isinstance(entry, dict) or not isinstance(entry.get("name"), str):
            raise ValueError("expected a named HARNESSES entry")
        name = entry["name"]
        if name in entries:
            raise ValueError("duplicate harness name: " + name)
        # Preserve type changes (True == 1 in Python), but not key ordering.
        entries[name] = {key: repr(value) for key, value in entry.items()}
    # AST columns count UTF-8 bytes. Keep comments and whitespace outside
    # the expression significant, even on its opening and closing lines.
    lines = source.splitlines(keepends=True)
    prefix = b"".join(lines[:literal.lineno - 1]) + lines[literal.lineno - 1][:literal.col_offset]
    suffix = lines[literal.end_lineno - 1][literal.end_col_offset:] + b"".join(lines[literal.end_lineno:])
    return (prefix, suffix), entries


def read_base_planner():
    base = os.environ.get("HARNESS_PLAN_BASE", "")
    if not re.fullmatch(r"[0-9a-fA-F]{40}", base):
        raise ValueError("missing or invalid HARNESS_PLAN_BASE")
    return subprocess.check_output(["git", "show", base + ":" + PLANNER_PATH], cwd=REPO)


def changed_registry_entries(old_source, new_source):
    old_code, old = registry_parts(old_source)
    new_code, new = registry_parts(new_source, check_runtime=True)
    if old_code != new_code:
        raise ValueError("planner changed outside the HARNESSES literal")
    # find_harness resolves the first matching name or directory.
    if [n for n in old if n in new] != [n for n in new if n in old]:
        raise ValueError("relative order of existing harnesses changed")
    return [name for name in new if new[name] != old.get(name)]


def is_global_change(path):
    return (
        path.startswith(".github/actions/")
        or path == ".github/workflows/harness.yml"
        or path == "tweak/Makefile"
    )


def default_max_shards():
    raw = os.environ.get("HARNESS_MAX_SHARDS", "").strip()
    if not raw:
        return DEFAULT_MAX_SHARDS
    try:
        value = int(raw)
    except ValueError as error:
        raise ValueError("invalid HARNESS_MAX_SHARDS=%r: expected integer >= 1" % raw) from error
    if value < 1:
        raise ValueError("invalid HARNESS_MAX_SHARDS=%r: expected integer >= 1" % raw)
    return value


def shard_matrix(selected, max_shards=DEFAULT_MAX_SHARDS):
    """At most ``max_shards`` greedy shards by weight; tracks Theos and simulator needs."""
    if max_shards < 1:
        raise ValueError("max_shards must be at least 1")
    if not selected:
        return []
    units = [{"theos": bool(h.get("theos")), "harnesses": [h], "weight": h["weight"]} for h in selected]
    count = min(max_shards, len(units))
    bins = [[] for _ in range(count)]
    loads = [0] * count
    for unit in sorted(units, key=lambda u: u["weight"], reverse=True):
        target = min(range(count), key=lambda i: (loads[i], i))
        bins[target].append(unit)
        loads[target] += unit["weight"]
    # Keep the list order stable inside a shard.
    order = {h["name"]: i for i, h in enumerate(HARNESSES)}
    matrix = []
    for number, units_in_shard in enumerate(bins, 1):
        harnesses = [h for unit in units_in_shard for h in unit["harnesses"]]
        harnesses.sort(key=lambda h: order[h["name"]])
        matrix.append({
            "shard": "%d/%d" % (number, count),
            "harnesses": ",".join(h["name"] for h in harnesses),
            "theos": any(h.get("theos") for h in harnesses),
            "simulator": any(is_simulator_harness(h) for h in harnesses),
        })
    return matrix


def in_tier(harness, tier):
    if tier == "fast":
        return not is_simulator_harness(harness)
    return tier == "weekly" or harness["name"] not in WEEKLY_ONLY


def plan(index, changed, all_harnesses, *, max_shards=DEFAULT_MAX_SHARDS, tier=None):
    tier = tier or ("full" if all_harnesses else "weekly")
    reasons = []
    always = [h["name"] for h in index if h["always"]]
    if all_harnesses:
        reasons.append("run all: all harnesses requested (workflow_dispatch, schedule, or the changed list is unknown)")
        selected = list(index)
    else:
        global_paths = [p for p in changed if is_global_change(p)]
        # A path no longer in the checkout (deleted, or a rename's old name; the workflow diffs with --no-renames)
        # is in no dependency set, as those are read from the files that exist, yet a harness may still use it.
        gone = [p for p in changed if not (REPO / p).exists()]
        registry_names = []
        if global_paths:
            reasons.append("run all: global change: " + ", ".join(global_paths))
        if gone:
            reasons.append("run all: deleted or renamed away, a harness may still use it: " + ", ".join(gone))
        if not reasons and PLANNER_PATH in changed:
            try:
                registry_names = changed_registry_entries(read_base_planner(), (REPO / PLANNER_PATH).read_bytes())
            except (OSError, subprocess.CalledProcessError, SyntaxError, ValueError, TypeError,
                    RecursionError, MemoryError) as error:
                reasons.append("run all: cannot isolate registry change: %s" % error)
        if reasons:
            selected = list(index)
        else:
            if PLANNER_PATH in changed:
                reasons.append("registry change selects: " + (", ".join(registry_names) or "(none)"))
            names = set(registry_names)
            for path in changed:
                names.update(selected_for(path, index))
            selected = [h for h in index if h["always"] or h["name"] in names]
    if always and not all_harnesses:
        for name in always:
            print("warning: no tweak dependency found for %r; always selected" % name,
                  file=sys.stderr)
    total = len(selected)
    selected = [h for h in selected if in_tier(h, tier)]
    reasons.append("tier %s: selected %d, deferred %d" % (tier, len(selected), total - len(selected)))
    matrix = shard_matrix(selected, max_shards=max_shards)
    return selected, matrix, reasons


def read_changed(path):
    try:
        if path == "-":
            data = sys.stdin.read()
        else:
            data = Path(path).read_text()
    except OSError as error:
        print("warning: cannot read changed files (%s); running everything" % error,
              file=sys.stderr)
        return None
    return [line.strip() for line in data.splitlines() if line.strip()]


def write_github_output(path, matrix, manifest):
    payload = json.dumps({"include": matrix}, separators=(",", ":"))
    with open(path, "a") as output:
        output.write("matrix<<HARNESS_MATRIX\n%s\nHARNESS_MATRIX\n" % payload)
        output.write("any=%s\n" % ("true" if matrix else "false"))
        output.write("manifest=%s\n" % manifest)


def cmd_plan(args):
    try:
        tier = getattr(args, "tier", None) or os.environ.get("HARNESS_PLAN_TIER", "").strip() or (
            "full" if args.all else "weekly")
        if tier not in PLAN_TIERS:
            raise ValueError("invalid HARNESS_PLAN_TIER=%r: expected %s" % (tier, ", ".join(PLAN_TIERS)))
        max_shards = args.max_shards if args.max_shards is not None else default_max_shards()
        if max_shards < 1:
            raise ValueError("--max-shards must be at least 1")
    except ValueError as error:
        print("error: %s" % error, file=sys.stderr)
        return 2
    index = build_index()
    changed = []
    unknown = args.all
    if args.changed_from:
        loaded = read_changed(args.changed_from)
        if loaded is None:
            unknown = True
        else:
            changed = loaded
    elif not args.all:
        print("error: plan needs --changed-from <file|-> (or --all)", file=sys.stderr)
        return 2
    selected, matrix, reasons = plan(index, changed, unknown, max_shards=max_shards, tier=tier)
    manifest = json.dumps({"tier": tier, "scope": "all" if args.all else "changed",
                           "selected": len(selected), "eligible": sum(in_tier(h, tier) for h in index),
                           "registered": len(index)}, separators=(",", ":"))

    for reason in reasons:
        print(reason)
    print("changed files: %d" % len(changed))
    print("manifest: " + manifest)
    print("selected (%d of %d):" % (len(selected), len(index)))
    for harness in selected:
        print("  %s [%s]" % (harness["name"], harness["dir"] + ("; theos" if harness.get("theos") else "")))
    if not selected:
        print("  (none)")
    print("shards (%d):" % len(matrix))
    for shard in matrix:
        print("  %s%s: %s" % (shard["shard"], " (theos)" if shard["theos"] else "", shard["harnesses"]))
    payload = json.dumps({"include": matrix}, separators=(",", ":"))
    print("matrix: " + payload)
    print("any: " + ("true" if matrix else "false"))
    if args.github_output:
        write_github_output(args.github_output, matrix, manifest)
    return 0


def find_harness(token, index):
    lowered = token.lower()
    for entry in index:
        if lowered in (entry["name"].lower(), entry["dir"].lower()):
            return entry
    return None


def script_preference_domains(script_rel):
    """Audit the output syntax used by host scripts, refusing unknown names.

    The dependency parser deliberately excludes build outputs and does not
    evaluate shell branches, so it cannot derive these lock domains itself.
    Audit every output branch, using default output names, instead.
    """
    text = (REPO / script_rel).read_text()
    commands = []
    for line in text.replace("\\\n", "").splitlines():
        lexer = shlex.shlex(line, posix=True, punctuation_chars=";&|")
        lexer.whitespace_split = True
        lexer.commenters = "#"
        commands.append(list(lexer))
    text = "\n".join(" ".join(words) for words in commands)
    bundles = re.findall(r"<key>CFBundleIdentifier</key>\s*<string>([^<]+)</string>", text)
    if "CFBundleIdentifier" in text and not bundles:
        raise ValueError("unrecognized bundle identifier syntax in " + script_rel)

    def basenames(word, resolving=()):
        word = word.replace('"', "").replace("'", "")
        word = re.sub(r"\$\{\w+:\+[^{}]*\}", "", word)
        word = re.sub(r"\$\{\w+:-([^{}]+)\}", r"\1", word)
        name = posixpath.basename(word)
        variable = re.fullmatch(r"\$(?:\{(\w+)\}|(\w+))", name)
        if variable:
            variable = variable.group(1) or variable.group(2)
            if variable in resolving:
                raise ValueError("cyclic output variable in " + script_rel)
            assignments = re.findall(r"^\s*" + variable + r"=(.+)$", text, re.M)
            # A script may canonicalize an already assigned output directory.
            assignments = [value for value in assignments if not value.startswith("$(cd ")]
            if assignments:
                return set().union(*(basenames(value, resolving + (variable,)) for value in assignments))
        if not name or any(char in name for char in "$*?{}"):
            raise ValueError("unresolved output name %r in %s" % (word, script_rel))
        return {name}

    outputs = []
    for words in commands:
        words = iter(words)
        for word in words:
            if word == "-o":
                output = next(words, None)
                if not output or output.startswith("-") or re.fullmatch(r"[;&|]+", output):
                    raise ValueError("missing output path after -o in " + script_rel)
                outputs.append(output)
            elif word.startswith("-o"):
                outputs.append(word[2:])

    domains = set()
    for output in outputs:
        names = {name for name in basenames(output) if not name.endswith(".o")}
        if bundles and names:
            if not any(marker in output for marker in (".app/", "$APP/", "${APP}/")):
                raise ValueError("cannot associate output %s with its bundle in %s" % (output, script_rel))
            if any("$" in bundle for bundle in bundles):
                raise ValueError("unresolved bundle identifier in " + script_rel)
            domains.update(bundles)
        else:
            domains.update(names)
    return domains


@lru_cache(maxsize=None)
def runner_domains(script):
    # Non-shell builders, embedded programs and per-run randomized bundle IDs.
    special = {
        "harness/local-files/suggest-build.py": {"check"},
        "harness/album-covers/check.py": {"app.retrine.covers.check"},
        "harness/adblock/dj-check.py": {"dj-check"},
        "harness/liveprog-guard/run.py": {"guard", "route", "messages"},
        "harness/sing/preference-check.py": {"sing-pref-check"},
        "harness/now-playing/build-resend.sh": {"resend"},
        "harness/home-podcasts/shelves.sh": {"com.retrine.homeshelves.check"},
        "harness/local-files/pages-build.sh": {"pages", "com.retrine.localpagesharness"},
        "harness/prefs/last-track-check.sh": set(),
        "harness/prefs/mode-source.sh": set(),
    }
    if script in special:
        return special[script]
    domains = script_preference_domains(script) if script.endswith(".sh") else set()
    for nested in script_calls(script)[1]:
        # --clover runs just the primary executable, not the other Now playing checks.
        if script == "harness/shader-port/check.sh" and nested == "harness/now-playing/build.sh":
            domains.update(script_preference_domains(nested))
        else:
            domains.update(runner_domains(nested))
    return domains


def preference_domains(harness):
    if harness.get("simulator") is True:
        return set()
    scripts = entry_scripts(harness).union(harness.get("builders", []))
    return set().union(*(runner_domains(script) for script in scripts))


def check_preference_lock_coverage():
    domains = {}
    for harness in HARNESSES:
        for domain in preference_domains(harness):
            domains.setdefault(domain, set()).add(harness["dir"])
    for domain, directories in sorted(domains.items()):
        if len(directories) > 1 and not directories <= SHARED_PREFERENCE_DOMAINS.get(domain, set()):
            raise ValueError("uncovered preference domain %r shared by %s; update SHARED_PREFERENCE_DOMAINS"
                             % (domain, ", ".join(sorted(directories))))


DEFAULT_JOBS = min(os.cpu_count() or 1, 4)
LEASE_UPGRADE_TIMEOUT_SECONDS = 1


def is_simulator_harness(harness):
    simulator = harness.get("simulator")
    return simulator is True or (isinstance(simulator, str) and os.environ.get(simulator) == "1")


def order_simulators(harnesses):
    if len(harnesses) < 2:
        return harnesses
    try:
        inventory = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "-j"]))
    except (OSError, subprocess.CalledProcessError, json.JSONDecodeError) as error:
        print(f"warning: grouping simulators without inventory: {error}", file=sys.stderr)
        inventory = {}

    phone = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
    ios = [r for r in inventory.get("runtimes", []) if r["isAvailable"]
           and r["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS-")]
    first = ios[0]["identifier"] if ios else "first-available"
    last = ios[-1]["identifier"] if ios else "latest"
    versioned = [r for r in ios if r.get("version")]
    latest = max(versioned, key=lambda r: tuple(map(int, r["version"].split("."))))["identifier"] if versioned else last

    def profile(harness):
        name = harness["name"]
        if name in ("Legacy tab bar", "Legacy sheet menus", "Head gestures"):
            return phone, "com.apple.CoreSimulator.SimRuntime.iOS-26-5", 0
        if name in ("Artist logo editor", "Artist hidden releases"):
            return phone, first, 0
        if name == "Page playing bars":
            if inventory.get("devicetypes") and versioned:
                resolve = runpy.run_path(str(REPO / "harness/album/playing-bars-check.py"))["simulator_profile"]
                try:
                    runtime, device = resolve(versioned, inventory["devicetypes"])
                    return device, runtime, 0
                except RuntimeError as error:
                    print(f"warning: cannot group {name}: {error}", file=sys.stderr)
            return "first-supported-iPhone", latest, 0
        if name in ("Player lyrics layout", "Album faces and row more"):
            device, runtime = next(((d["deviceTypeIdentifier"], version)
                                    for version, devices in inventory.get("devices", {}).items()
                                    for d in devices if d.get("isAvailable") and d["name"] == "iPhone 17 Pro"),
                                   (phone, "clone"))
            return device, runtime, 0
        if harness["run"].startswith("python3 harness/player/ui-check.py "):
            return phone, last, 1
        if name in ("Tab organizer editor", "Tab bar rendering", "Page zoom") or (
                harness["dir"] == "player" and name != "Player DJ title slot"):
            return phone, last, 0
        return phone, latest, 0

    return sorted(harnesses, key=profile)


def harness_lock_resources(harness):
    resources = ["dir-" + harness["dir"]]
    resources.extend("prefs-" + domain for domain in preference_domains(harness)
                     if domain in SHARED_PREFERENCE_DOMAINS)
    return sorted(resources)


@contextmanager
def harness_locks(harness, *, cancel_event=None):
    resources = harness_lock_resources(harness)
    waiting = False
    with ExitStack() as stack:
        directory = Path("/tmp") / ("vitrine-harness-%s" % os.getuid())
        directory.mkdir(mode=0o700, exist_ok=True)
        directory_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        stack.callback(os.close, directory_fd)
        info = os.fstat(directory_fd)
        if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
            raise ValueError("unsafe lock directory %s: requires current uid and mode 0700" % directory)
        # Keep lock files: unlinking lets a new runner lock a different inode
        # while an existing waiter still holds the old one. Use /tmp rather
        # than caller-specific TMPDIR so runners agree on the same resources.
        for resource in resources:
            fd = os.open(resource + ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW,
                         0o600, dir_fd=directory_fd)
            lock = stack.enter_context(os.fdopen(fd, "a"))
            while True:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if cancel_event is not None and cancel_event.is_set():
                        raise HarnessInterrupted(signal.SIGINT)
                    if not waiting:
                        print("=== %s: waiting for shared harness resources" % harness["name"], flush=True)
                        waiting = True
                    if cancel_event is None:
                        fcntl.flock(lock, fcntl.LOCK_EX)
                        break
                    cancel_event.wait(HARNESS_GROUP_POLL_SECONDS)
        yield


class HarnessInterrupted(KeyboardInterrupt):
    def __init__(self, signum):
        self.signum = signum


def harness_group_exists(process):
    process.poll()
    try:
        os.killpg(process.pid, 0)
    except ProcessLookupError:
        return False
    return True


def terminate_harness(process):
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        process.wait()
        return
    deadline = time.monotonic() + HARNESS_TERMINATION_GRACE_SECONDS
    # Reap the terminating leader before probing its group: Darwin can report
    # EPERM for killpg(0) while the last member is exiting.
    try:
        process.wait(timeout=HARNESS_TERMINATION_GRACE_SECONDS)
    except subprocess.TimeoutExpired:
        pass
    while harness_group_exists(process):
        if time.monotonic() >= deadline:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            break
        time.sleep(HARNESS_GROUP_POLL_SECONDS)
    process.wait()
    # Grandchildren are reaped by their parent (or the OS after reparenting).
    # Do not release shared resources while any member of the group remains.
    while harness_group_exists(process):
        time.sleep(HARNESS_GROUP_POLL_SECONDS)


class SimulatorPool:
    """The planner owns creation so killing a harness cannot orphan an unreported UDID."""
    def __init__(self, listener, app_cache=None):
        self.listener = listener
        self.app_cache = app_cache
        self.devices = {}
        self.installed = None

    def acquire(self, device_type, runtime, install=None):
        key = device_type, runtime
        retained = bool(install and install == self.installed and key in self.devices)
        self.installed = install
        if key not in self.devices:
            if self.devices:
                self.clear()
            udid = subprocess.check_output(
                ["xcrun", "simctl", "create", f"Harness-{os.getpid()}", device_type, runtime],
                text=True, start_new_session=True).strip()
            self.devices[key] = udid
            print(f"=== Created {device_type} {udid}", flush=True)
            return udid, True, False
        udid = self.devices[key]
        print(f"=== Resetting {device_type} {udid}", flush=True)
        if not retained:
            apps = subprocess.check_output(["xcrun", "simctl", "listapps", udid])
            xml = subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", "-"], input=apps)
            for bundle, info in plistlib.loads(xml).items():
                if info["ApplicationType"] == "User":
                    subprocess.run(["xcrun", "simctl", "uninstall", udid, bundle], check=True)
        for option, value in (("appearance", "light"), ("content_size", "large"), ("increase_contrast", "disabled")):
            subprocess.run(["xcrun", "simctl", "ui", udid, option, value], check=True)
        return udid, False, retained

    def serve_request(self):
        if select.select([self.listener], [], [], 0)[0]:
            connection, _ = self.listener.accept()
            with connection, connection.makefile("rb") as request:
                result = self.acquire(*json.load(request))
                connection.sendall(json.dumps(result).encode())

    def clear(self):
        pending = None

        def defer(signum, frame):
            nonlocal pending
            pending = signum

        with ExitStack() as stack:
            for sig in (signal.SIGINT, signal.SIGTERM):
                stack.callback(signal.signal, sig, signal.signal(sig, defer))
            for key, udid in list(self.devices.items()):
                # delete accepts both booted and stopped devices, including a failed boot.
                subprocess.run(["xcrun", "simctl", "delete", udid], check=True, start_new_session=True)
                del self.devices[key]
        if pending:
            raise HarnessInterrupted(pending)


@contextmanager
def simulator_pool():
    def interrupt(signum, frame):
        raise HarnessInterrupted(signum)

    with tempfile.TemporaryDirectory() as directory, socket.socket(socket.AF_UNIX) as listener:
        listener.bind(str(Path(directory) / "sim"))
        listener.listen()
        pool = SimulatorPool(listener, app_cache=Path(directory) / "app-cache")
        previous = {sig: signal.signal(sig, interrupt) for sig in (signal.SIGINT, signal.SIGTERM)}
        try:
            yield pool
        finally:
            try:
                pool.clear()
            finally:
                for sig, handler in previous.items():
                    signal.signal(sig, handler)


def run_harness(command, *, output=None, cancel_event=None, pool=None, on_failure=None):
    env = dict(os.environ)
    if pool is None and sys.platform == "darwin":
        # The unqualified SDK can belong to newer Command Line Tools than Xcode's linker.
        env["SDKROOT"] = subprocess.check_output(
            ["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    process = None
    pending_signal = None
    returncode = None

    def interrupted(signum, frame):
        nonlocal pending_signal
        # Never raise asynchronously: cancellation during Popen or cleanup
        # must not escape before we own (or have reaped) the entire group.
        pending_signal = signum

    previous = (
        {sig: signal.signal(sig, interrupted) for sig in (signal.SIGINT, signal.SIGTERM)}
        if cancel_event is None else {}
    )
    # Most harness scripts read $THEOS with no fallback; a local run without it
    # would fail on /bin/logos.pl before checking anything. CI sets its own.
    if pool:
        env["HARNESS_SIM_POOL"] = pool.listener.getsockname()
        if getattr(pool, "app_cache", None):
            env["HARNESS_APP_CACHE"] = str(pool.app_cache)
    env.setdefault("THEOS", os.path.expanduser("~/theos"))
    try:
        if cancel_event is not None and cancel_event.is_set():
            raise HarnessInterrupted(signal.SIGINT)
        popen_kwargs = {}
        if output is not None:
            popen_kwargs["stdout"] = output
            popen_kwargs["stderr"] = subprocess.STDOUT
        process = subprocess.Popen(command, shell=True, executable="/bin/bash",
                                   cwd=REPO, start_new_session=True, env=env, **popen_kwargs)
        while pending_signal is None and not (cancel_event is not None and cancel_event.is_set()):
            if pool:
                pool.serve_request()
            try:
                returncode = process.wait(timeout=HARNESS_GROUP_POLL_SECONDS)
                break
            except subprocess.TimeoutExpired:
                continue
        if pending_signal is not None:
            raise HarnessInterrupted(pending_signal)
        if cancel_event is not None and cancel_event.is_set():
            raise HarnessInterrupted(signal.SIGINT)
        if returncode and on_failure:
            on_failure()
        return returncode
    except BaseException:
        returncode = None
        raise
    finally:
        try:
            if process is not None and returncode != 0:
                terminate_harness(process)
        finally:
            for sig, handler in previous.items():
                signal.signal(sig, handler)


def crash_summary(report):
    def text(*fields):
        # Only scalar diagnostic fields, on one line; never serialize report objects.
        parts = [str(f) for f in fields if isinstance(f, (str, int)) and str(f)]
        return " ".join(" ".join(parts).split())[:512] or "(not recorded)"

    exc = report.get("exception", {})
    reason = report.get("exceptionReason", {})
    objc_reason = reason.get("composed_message") if isinstance(reason, dict) else reason
    term = report.get("termination", {})
    lines = ["  Process: " + text(report.get("procName")),
             "  Exception: " + text(exc.get("type"), exc.get("signal")),
             "  Reason: " + text(objc_reason, exc.get("message"), exc.get("subtype"), exc.get("codes")),
             "  Termination: " + text(term.get("namespace"), term.get("code"), term.get("indicator"),
                                      *term.get("reasons", []))]
    threads = report.get("threads", [])
    index = report.get("faultingThread")
    if not isinstance(index, int) or not 0 <= index < len(threads):
        index = next((i for i, t in enumerate(threads) if t.get("triggered")), None)
    if index is None:
        return lines + ["  Crashed thread: (not recorded)"]
    lines.append(f"  Crashed thread {index}:")
    images = report.get("usedImages", [])
    for i, frame in enumerate(threads[index].get("frames", [])[:15]):
        j = frame.get("imageIndex")
        image = images[j] if isinstance(j, int) and 0 <= j < len(images) else {}
        symbol = frame.get("symbol")
        if not symbol and isinstance(frame.get("imageOffset"), int):
            symbol = "image offset %#x" % frame["imageOffset"]
        lines.append("    %2d  %s  %s" % (i, text(image.get("name") or Path(image.get("path", "")).name),
                                          text(symbol)))
    return lines


_GENERIC_CRASH_PROCS = frozenset({
    "sh", "bash", "zsh", "env", "python", "python3", "ruby", "perl", "node",
    "make", "gmake", "xcrun", "xcodebuild", "clang", "clang++", "swift",
    "swiftc", "true", "false", "sleep", "echo", "test",
    "check", "main", "run", "build", "cli", "app",
})


def _is_new_ips(path, existing, started):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode):
        return False
    # macOS has creation time. On filesystems without it, a newly created
    # file's coarse mtime can trail time.time() by a kernel tick, so rely on
    # the pre-run snapshot instead.
    created = getattr(info, "st_birthtime", None)
    if created is None:
        return path not in existing
    return created >= started


def _read_ips_report(path):
    with path.open(encoding="utf-8") as f:
        first_line = f.readline()  # IPS metadata; the crash payload is the second JSON document.
        payload = json.load(f)
    try:
        header = json.loads(first_line) if first_line.strip() else {}
    except ValueError:
        header = {}
    if not isinstance(header, dict):
        header = {}
    return header, payload


def _harness_crash_identity(harness):
    cmd_paths = set()
    cmd_names = set()
    run = harness.get("run", "")
    try:
        tokens = shlex.split(run)
    except ValueError:
        tokens = run.split()
    for token in tokens:
        if token in ("&&", "||", ";", "|", "&") or token.startswith("-"):
            continue
        if "=" in token and "/" not in token:
            continue
        if "/" in token:
            norm = posixpath.normpath(token)
            if not norm.endswith((".sh", ".py")):
                cmd_paths.add(norm)
                base = posixpath.basename(norm).lower()
                if base and base not in _GENERIC_CRASH_PROCS:
                    cmd_names.add(base)
        elif not token.endswith((".sh", ".py")):
            low = token.lower()
            if low and low not in _GENERIC_CRASH_PROCS:
                cmd_names.add(low)
    name = harness.get("name", "")
    if name and name.lower() not in _GENERIC_CRASH_PROCS:
        cmd_names.add(name.lower())
    return cmd_paths, cmd_names, harness.get("dir", "")


def _name_matches_token(proc_name, stem, token):
    low = token.lower()
    if proc_name and proc_name.lower() == low:
        return True
    stem_low = stem.lower()
    return stem_low == low or stem_low.startswith((low + "-", low + "_", low + "."))


def _path_in_harness_dir(proc_path, dir_name):
    if not proc_path or not dir_name:
        return False
    return f"/harness/{dir_name}/" in proc_path or proc_path.startswith(f"harness/{dir_name}/")


def _attribute_crash_report(path, header, payload, batch_harnesses):
    proc_path = payload.get("procPath") if isinstance(payload.get("procPath"), str) else ""
    if not proc_path:
        images = payload.get("usedImages", [])
        if isinstance(images, list) and images and isinstance(images[0], dict):
            first_path = images[0].get("path")
            if isinstance(first_path, str):
                proc_path = first_path
    proc_path = posixpath.normpath(proc_path) if proc_path else ""
    proc_name = ""
    for candidate in (payload.get("procName"), header.get("app_name"), header.get("name")):
        if isinstance(candidate, str) and candidate:
            proc_name = candidate
            break
    stem = path.stem

    identities = [(h["name"], *_harness_crash_identity(h)) for h in batch_harnesses]
    if proc_path:
        tier1 = [
            name for name, cmd_paths, _, _ in identities
            if any(proc_path == p or proc_path.endswith("/" + p) for p in cmd_paths)
        ]
        if tier1:
            return tier1[0] if len(tier1) == 1 else None

        dir_matches = [
            entry for entry in identities
            if _path_in_harness_dir(proc_path, entry[3])
        ]
        if dir_matches:
            if len(dir_matches) == 1:
                return dir_matches[0][0]
            narrowed = [
                name for name, _, cmd_names, _ in dir_matches
                if any(_name_matches_token(proc_name, stem, tok) for tok in cmd_names)
            ]
            return narrowed[0] if len(narrowed) == 1 else None

        if "/harness/" in proc_path or proc_path.startswith("harness/"):
            return None

    name_matches = [
        name for name, _, cmd_names, dir_name in identities
        if any(_name_matches_token(proc_name, stem, tok) for tok in cmd_names)
        or (dir_name and _name_matches_token(proc_name, stem, dir_name))
    ]
    if len(name_matches) == 1:
        return name_matches[0]
    return None


def scan_crashes(directory, existing, started, printed, stream=None):
    errors = {}
    for path in sorted(directory.rglob("*.ips")):
        if path in printed:
            continue
        try:
            if not _is_new_ips(path, existing, started):
                continue
            _, payload = _read_ips_report(path)
            summary = crash_summary(payload)
            print("Crash report %r:\n%s" % (path.name, "\n".join(summary)), file=stream, flush=True)
            printed.add(path)
        except (OSError, ValueError, TypeError, AttributeError, RecursionError) as error:
            # Report generation/rotation is asynchronous. Keep the harness verdict
            # and continue to the other reports if one is incomplete.
            errors[path] = type(error).__name__
    return errors


def _scan_parallel_crashes(directory, existing, started, harness, batch_harnesses,
                           claimed, crash_lock, seen_unattributed, stream):
    errors = {}
    claimed_count = 0
    for path in sorted(directory.rglob("*.ips")):
        with crash_lock:
            if path in claimed:
                continue
        if path in seen_unattributed:
            continue
        try:
            if not _is_new_ips(path, existing, started):
                continue
            header, payload = _read_ips_report(path)
            summary = crash_summary(payload)
        except (OSError, ValueError, TypeError, AttributeError, RecursionError) as error:
            errors[path] = type(error).__name__
            continue
        owner = _attribute_crash_report(path, header, payload, batch_harnesses)
        if owner == harness["name"]:
            with crash_lock:
                if path in claimed:
                    continue
                claimed.add(path)
            print("Crash report %r:\n%s" % (path.name, "\n".join(summary)), file=stream, flush=True)
            claimed_count += 1
        elif owner is None:
            seen_unattributed.add(path)
    return errors, claimed_count


CRASH_REPORT_WAIT_SECONDS = 10
CRASH_REPORT_QUIET_SECONDS = 2
CRASH_REPORT_POLL_SECONDS = 0.5


def print_new_crashes(directory, existing, started, watch, stream=None):
    deadline = time.monotonic() + (CRASH_REPORT_WAIT_SECONDS if watch else 0)
    quiet_until = deadline  # An initially empty directory is not a settled batch.
    printed = set()
    while True:
        count = len(printed)
        errors = scan_crashes(directory, existing, started, printed, stream=stream)
        now = time.monotonic()
        if len(printed) != count:
            quiet_until = min(deadline, now + CRASH_REPORT_QUIET_SECONDS)
        remaining = (deadline if errors else quiet_until) - now
        if remaining <= 0:
            for path, error in errors.items():
                print("Cannot summarize crash report %r (%s)" % (path.name, error), file=stream, flush=True)
            return
        time.sleep(min(CRASH_REPORT_POLL_SECONDS, remaining))


def _print_parallel_worker_crashes(directory, existing, started, watch, harness, batch_harnesses,
                                   claimed, crash_lock, stream):
    deadline = time.monotonic() + (CRASH_REPORT_WAIT_SECONDS if watch else 0)
    quiet_until = deadline
    seen_unattributed = set()
    while True:
        unattributed_before = len(seen_unattributed)
        errors, claimed_count = _scan_parallel_crashes(
            directory, existing, started, harness, batch_harnesses,
            claimed, crash_lock, seen_unattributed, stream,
        )
        now = time.monotonic()
        if claimed_count or len(seen_unattributed) != unattributed_before:
            quiet_until = min(deadline, now + CRASH_REPORT_QUIET_SECONDS)
        remaining = (deadline if errors else quiet_until) - now
        if remaining <= 0:
            return
        time.sleep(min(CRASH_REPORT_POLL_SECONDS, remaining))


def _print_unclaimed_parallel_crashes(directory, existing, started, batch_harnesses,
                                      passed_names, claimed, stream=None):
    reports_out = []
    errors = {}
    for path in sorted(directory.rglob("*.ips")):
        if path in claimed:
            continue
        try:
            if not _is_new_ips(path, existing, started):
                continue
            header, payload = _read_ips_report(path)
            summary = crash_summary(payload)
        except (OSError, ValueError, TypeError, AttributeError, RecursionError) as error:
            errors[path] = type(error).__name__
            continue
        owner = _attribute_crash_report(path, header, payload, batch_harnesses)
        if owner in passed_names:
            continue
        claimed.add(path)
        reports_out.append((path.name, summary))
    if reports_out or errors:
        print("=== Unattributed crash reports:", file=stream, flush=True)
        for name, summary in reports_out:
            print("Crash report %r:\n%s" % (name, "\n".join(summary)), file=stream, flush=True)
        for path, error in errors.items():
            print("Cannot summarize crash report %r (%s)" % (path.name, error), file=stream, flush=True)


def _run_sequential_harness(harness, reports, pool):
    start = time.monotonic()
    with harness_locks(harness):
        print("=== %s: %s" % (harness["name"], harness["run"]), flush=True)
        existing = set(reports.rglob("*.ips"))
        started = time.time()
        if is_simulator_harness(harness):
            returncode = run_harness(harness["run"], pool=pool)
        else:
            returncode = run_harness(harness["run"])
        if returncode:
            watch = returncode < 0 or returncode > 128 or is_simulator_harness(harness)
            print_new_crashes(reports, existing, started, watch)
            if is_simulator_harness(harness):
                pool.clear()
    seconds = time.monotonic() - start
    return (harness["name"], returncode == 0, seconds)


def _run_parallel_host_harnesses(harnesses, reports, jobs, *, fail_fast=False):
    def weight(h):
        deps = () if h.get("weight") or h.get("theos") else derive_deps(h, shared_dir=True)[1]
        return harness_weight(h, deps)

    pending = sorted(harnesses, key=weight, reverse=True)
    active_resources = set()
    results_by_name = {}
    completed = []
    threads = []
    in_flight = 0
    worker_error = None
    pending_signal = None
    cancel_event = threading.Event()
    cond = threading.Condition()
    batch_existing = set(reports.rglob("*.ips"))
    batch_started = time.time()
    crash_lock = threading.Lock()
    claimed_reports = set()

    def interrupted(signum, frame):
        nonlocal pending_signal
        pending_signal = signum
        cancel_event.set()

    def flush_completed(items):
        for harness, returncode, seconds, captured, crash_text in items:
            print("=== %s: %s" % (harness["name"], harness["run"]), flush=True)
            if captured:
                sys.stdout.write(captured)
                if not captured.endswith("\n"):
                    sys.stdout.write("\n")
                sys.stdout.flush()
            if crash_text:
                sys.stdout.write(crash_text)
                if not crash_text.endswith("\n"):
                    sys.stdout.write("\n")
                sys.stdout.flush()
            print("=== %s: %s (%.1fs)" % (harness["name"], "PASS" if returncode == 0 else "FAIL", seconds),
                  flush=True)
            results_by_name[harness["name"]] = (harness["name"], returncode == 0, seconds)

    def worker(harness, resources):
        nonlocal in_flight, worker_error
        start = time.monotonic()
        captured = ""
        crash_buf = io.StringIO()
        returncode = None
        try:
            with tempfile.TemporaryFile(mode="w+b") as log_file:
                with harness_locks(harness, cancel_event=cancel_event):
                    existing = set(reports.rglob("*.ips"))
                    started = time.time()
                    options = {"on_failure": cancel_event.set} if fail_fast else {}
                    returncode = run_harness(harness["run"], output=log_file, cancel_event=cancel_event, **options)
                    if returncode:
                        watch = returncode < 0 or returncode > 128
                        _print_parallel_worker_crashes(
                            reports, existing, started, watch, harness, harnesses,
                            claimed_reports, crash_lock, crash_buf,
                        )
                log_file.seek(0)
                captured = log_file.read().decode("utf-8", errors="replace")
        except HarnessInterrupted:
            pass
        except (OSError, ValueError, subprocess.CalledProcessError) as exc:
            with cond:
                if worker_error is None:
                    worker_error = exc
                cancel_event.set()
        else:
            seconds = time.monotonic() - start
            with cond:
                completed.append((harness, returncode, seconds, captured, crash_buf.getvalue()))
        finally:
            with cond:
                active_resources.difference_update(resources)
                in_flight -= 1
                cond.notify_all()

    previous = {sig: signal.signal(sig, interrupted) for sig in (signal.SIGINT, signal.SIGTERM)}
    try:
        while True:
            to_print = []
            with cond:
                if completed:
                    to_print, completed = completed, []
                while not cancel_event.is_set() and in_flight < jobs:
                    chosen_idx = None
                    chosen_reqs = None
                    for idx, harness in enumerate(pending):
                        reqs = set(harness_lock_resources(harness))
                        if reqs.isdisjoint(active_resources):
                            chosen_idx = idx
                            chosen_reqs = reqs
                            break
                    if chosen_idx is None:
                        break
                    harness = pending.pop(chosen_idx)
                    active_resources.update(chosen_reqs)
                    in_flight += 1
                    thread = threading.Thread(target=worker, args=(harness, chosen_reqs), daemon=False)
                    threads.append(thread)
                    thread.start()
                done = in_flight == 0 and (not pending or cancel_event.is_set())
                if not done and not to_print:
                    cond.wait(timeout=HARNESS_GROUP_POLL_SECONDS)
            if to_print:
                flush_completed(to_print)
            if done:
                break
    finally:
        if pending_signal is not None or worker_error is not None:
            cancel_event.set()
        for thread in threads:
            thread.join()
        for sig, handler in previous.items():
            signal.signal(sig, handler)

    if pending_signal is not None:
        raise HarnessInterrupted(pending_signal)
    if worker_error is not None:
        raise worker_error
    if completed:
        flush_completed(completed)
    passed_names = {name for name, (_, passed, _) in results_by_name.items() if passed}
    if len(passed_names) < len(results_by_name):
        _print_unclaimed_parallel_crashes(
            reports, batch_existing, batch_started, harnesses, passed_names, claimed_reports,
        )
    return results_by_name


def build_lease_slots(chosen):
    if len(chosen) > 2 or any(
        is_simulator_harness(h) or h.get("kind") in ("sim", "simulator") or h.get("tier") in ("sim", "simulator")
        for h in chosen
    ):
        return 2
    return 1


def cmd_run(args):
    jobs = getattr(args, "jobs", 1)
    fail_fast = getattr(args, "fail_fast", False)
    if jobs is not None and jobs < 1:
        print("error: --jobs must be at least 1", file=sys.stderr)
        return 2

    tokens = []
    if args.names:
        for value in args.names:
            tokens.extend(part.strip() for part in value.split(",") if part.strip())
    if not tokens:
        print("error: run needs --names (or --shard with '=' names)", file=sys.stderr)
        return 2

    chosen = []
    for token in tokens:
        harness = find_harness(token, HARNESSES)
        if not harness:
            # Names contain spaces and --names may receive them split apart.
            print("error: unknown harness %r" % token, file=sys.stderr)
            return 2
        if harness not in chosen:
            chosen.append(harness)

    try:
        check_preference_lock_coverage()
        held = int(os.environ.get("VITRINE_BUILD_LEASE_HELD") or 0)
        slots = build_lease_slots(chosen)
        wrapped = os.environ.pop("HARNESS_PLAN_LEASE_REQUESTED", None)
        if held < slots and hasattr(args, "run_argv"):
            if wrapped:
                raise ValueError(f"build lease requires {slots} slots, got {held}")
            lease = Path(os.environ.get("VITRINE_BUILD_LEASE_BIN") or "~/.local/bin/vitrine-build-lease").expanduser()
            if lease.is_file() and os.access(lease, os.X_OK):
                summary = chosen[0]["name"]
                if len(chosen) > 1:
                    summary += f" +{len(chosen) - 1}"
                command = [str(lease), "run", "--slots", str(slots), "--name", f"harness-plan:{summary}"]
                if held == 1:
                    # An upgrade can wait on another upgrader or an exclusive waiter blocked by our parent.
                    command.extend(["--timeout", str(LEASE_UPGRADE_TIMEOUT_SECONDS)])
                os.execve(lease, [*command, "--", sys.executable, __file__, *args.run_argv],
                          dict(os.environ, HARNESS_PLAN_LEASE_REQUESTED=str(slots)))
    except (OSError, ValueError) as error:
        print("error: %s" % error, file=sys.stderr)
        return 2

    if jobs is None:
        jobs = 1 if held == 1 else DEFAULT_JOBS
    label = args.shard or "local"
    reports = Path.home() / "Library/Logs/DiagnosticReports"
    results_by_name = {}
    host = [h for h in chosen if not is_simulator_harness(h)]
    try:
        sims = order_simulators([h for h in chosen if is_simulator_harness(h)])
        if jobs > 1 and len(host) > 1:
            results_by_name.update(_run_parallel_host_harnesses(host, reports, jobs, fail_fast=fail_fast))
            if fail_fast and any(not passed for _, passed, _ in results_by_name.values()):
                sims = []
            sequential = sims
        elif fail_fast:
            sequential = host + sims
        else:
            ordered_sims = iter(sims)
            sequential = [next(ordered_sims) if is_simulator_harness(h) else h for h in chosen]
        mixed = [h for h in sims if h.get("mixed")]
        phone_results = {}
        with simulator_pool() if sims else nullcontext() as pool:
            phases = [(h, "iphone" if h.get("mixed") else None) for h in sequential]
            phases.extend((h, "ipad") for h in mixed)
            for harness, phase in phases:
                name = harness["name"]
                if phase:
                    harness = dict(harness, run=f"export HARNESS_DEVICE_PHASE={phase}; " + harness["run"])
                _, passed, seconds = _run_sequential_harness(harness, reports, pool)
                if phase == "iphone" and (passed or not fail_fast):
                    phone_results[name] = passed, seconds
                    print(f"=== {name}: iphone {'passed' if passed else 'failed'} ({seconds:.1f}s)", flush=True)
                    continue
                if phase == "ipad":
                    phone_passed, phone_seconds = phone_results[name]
                    passed = passed and phone_passed
                    seconds += phone_seconds
                results_by_name[name] = name, passed, seconds
                print(f"=== {name}: {'PASS' if passed else 'FAIL'} ({seconds:.1f}s)", flush=True)
                if fail_fast and not passed:
                    break
    except HarnessInterrupted as error:
        print("error: interrupted by %s" % signal.Signals(error.signum).name, file=sys.stderr)
        return 128 + error.signum
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print("error: %s" % error, file=sys.stderr)
        return 2

    lines = ["", "| Harness | Result | Seconds |", "| --- | --- | --- |"]
    for harness in chosen:
        name = harness["name"]
        if fail_fast and name not in results_by_name:
            lines.append("| %s | SKIPPED | - |" % name)
            continue
        _, passed, seconds = results_by_name[name]
        lines.append("| %s | %s | %.1f |" % (name, "PASS" if passed else "FAIL", seconds))
    table = "\n".join(lines)
    print(table)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as output:
            output.write("\n## Harnesses %s\n%s\n" % (label, table))
    return 0 if all(passed for _, passed, _ in results_by_name.values()) else 1


def cmd_explain(args):
    index = build_index()
    failed = False
    for raw in args.paths:
        path = posixpath.normpath(raw)
        names = selected_for(path, index)
        print(path)
        if names:
            print("  " + "\n  ".join(names))
        else:
            print("  (no harness)")
        failed = failed or not names
    return 1 if failed else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    plan_parser = sub.add_parser("plan", help="select harnesses and shard them")
    plan_parser.add_argument("--changed-from", metavar="FILE", help="changed paths, one per line; - for stdin")
    plan_parser.add_argument("--all", action="store_true", help="select every harness in the requested tier")
    plan_parser.add_argument("--tier", choices=PLAN_TIERS,
                             help="fast excludes simulators; full excludes weekly-only checks; weekly includes all "
                                  "(default: HARNESS_PLAN_TIER, else full for --all and weekly for changed paths)")
    plan_parser.add_argument("--max-shards", type=int, metavar="N",
                             help="maximum matrix shards (default: HARNESS_MAX_SHARDS or %d)" % DEFAULT_MAX_SHARDS)
    plan_parser.add_argument("--github-output", metavar="PATH", help="append matrix and any outputs")
    plan_parser.set_defaults(func=cmd_plan)

    run_parser = sub.add_parser("run", help="run harnesses (host harnesses in parallel up to --jobs)")
    run_parser.add_argument("--shard", metavar="SPEC", help="shard label such as 1/5")
    run_parser.add_argument("--fail-fast", action="store_true", help="cancel remaining harnesses on first failure")
    run_parser.add_argument("--names", nargs="+", metavar="NAME", help="harness names or directory ids")
    run_parser.add_argument("-j", "--jobs", type=int, metavar="N",
                            help="parallel host harnesses (default: %d; 1 under a single-slot lease)" % DEFAULT_JOBS)
    run_parser.set_defaults(func=cmd_run, run_argv=sys.argv[1:] if argv is None else argv)

    explain_parser = sub.add_parser("explain", help="show which harnesses each path selects")
    explain_parser.add_argument("paths", nargs="+")
    explain_parser.set_defaults(func=cmd_explain)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
