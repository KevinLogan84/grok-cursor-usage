#!/bin/sh
# Ultra Usage marks use exactSegmentWidths. A 4-point floor draws a percent
# wider than the number it names. Cursor period and sand meters are not
# share inputs; explicitPoolShares reads billing productUsage only.
set -eu
if grep -nE 'visibleSegmentWidths|visibleSegmentMinimum' -r --include='*.swift' .; then
  echo "error: delete visibleSegmentWidths. Draw with exactSegmentWidths so a mark stays the percent of the track it names." >&2
  exit 1
fi
if grep -nE 'periodJSON:|sandJSON:' -r --include='*.swift' .; then
  echo "error: explicitPoolShares(billingJSON:) reads grok productUsage rows only. Do not pass Cursor period or sand JSON into it." >&2
  exit 1
fi
echo "ok: no segment floor and no ignored share inputs"
