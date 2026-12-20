# Lossless add-ons

`check.sh` builds and runs the checks for `tweak/Sources/Shared/LosslessAddons` on the Mac (Mac Catalyst), with no
simulator and no network beyond loopback:

- Every file of the module compiles with `-Wall -Werror`: the ones `check.m` links, and the Keychain list and the
  settings page, which it only syntax-checks.
- `check.m` runs the matcher's rules (versions, duets, a song 12 s longer, two-script titles and artists), then the
  add-on client against `mock-addon.py`: a 429 rests an add-on for at least 3 minutes and nothing more is sent to it,
  and the quality setting is negotiated to the add-on's Hi-Res option. Last, a song goes through the whole path with
  the Lossless store, the player and the preferences replaced by doubles: a resting add-on skipped, an empty one and
  its backup copy on the same host, the good one matched, its first bytes read, the file downloaded, checked with
  AudioToolbox and handed to the store, with Wait for lossless pausing and resuming the player around it. A 20 s file
  offered for a 2 minute song is refused by the fake-lossless check, and a file the coordinator could not line up is
  deleted.
- `harness/lossless/coordinator.sh` then runs the Lossless coordinator, which calls the add-ons, through Logos.

Needs Xcode, Python 3.9+ and Theos (`THEOS`, or `~/theos`). `mock-addon.py` makes its FLAC with `afconvert`.

```sh
sh harness/lossless-addons/check.sh
```
