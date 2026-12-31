#!/bin/zsh
# Unit tests plus the app's off-screen self-test. The self-test uses a scratch settings domain, the recording
# gateway and temporary folders: it shows no window, asks for nothing and changes nothing on the Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
JOBS="${BUILD_JOBS:-2}"
nice -n 15 swift test -j "$JOBS" 2>&1 | grep -E "Executed .* tests|error:|failed" | tail -3
nice -n 15 swift build -j "$JOBS" 2>&1 | grep -E "error:" || true
"$(swift build --show-bin-path)/MacApp" --selftest 2>&1
# cfprefsd can write a scratch domain's file again a moment after it was removed: sweep those (they are scratch
# by name, never real settings).
sleep 2
rm -f ~/Library/Preferences/app.grabwell.archiver.{selftest,unittests}.*.plist(N)
true
