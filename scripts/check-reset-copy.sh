#!/bin/sh
# Reset lines and spike-alert days follow the time zone selected in Settings.
# v2.2 stopped hardcoding Central Time. Do not put that claim back in the
# guide or the README. CHANGELOG.md keeps the historical note.
set -eu
if grep -n 'Central Time' README.md GrokCursorUsage/Views/GuideView.swift; then
  echo "error: reset copy must name the time zone selected in Settings, not Central Time." >&2
  exit 1
fi
if grep -n 'follows this Mac’s time zone' GrokCursorUsage/Views/GuideView.swift; then
  echo "error: spike-alert days follow the selected time zone. System is this Mac’s clock only when that is the selection." >&2
  exit 1
fi
echo "ok: reset copy follows the selected time zone"
