#!/bin/sh
# Text Size shows defaultScale as 100%. 0.9375 is 75% of the old 1.25 layout.
# A test that only checks percent(defaultScale) == 100 still passes if this
# goes back to 1.25, which enlarges the menu (b07d1eb, corrected in 0b48ec3).
set -eu
file=${1:-Shared/AppearancePreference.swift}
tests=${2:-GrokCursorUsageTests/QuotaTests.swift}
python3 - "$file" "$tests" << 'PY'
import re, sys
path, tests = sys.argv[1], sys.argv[2]
text = open(path).read()
match = re.search(r"static let defaultScale = ([0-9.]+)", text)
found = match.group(1) if match else None
if found != "0.9375":
    sys.exit(
        "error: MenuMetrics.defaultScale in "
        + path
        + " must stay 0.9375 (found "
        + str(found)
        + "). That is 75% of the old 1.25 layout, and the slider still calls it 100%. "
        + "Setting it back to 1.25 enlarges the menu while percent-of-default tests still pass."
    )
needle = "MenuMetrics.defaultScale == 0.9375"
test_text = open(tests).read()
if needle not in test_text:
    sys.exit(
        "error: "
        + tests
        + " must assert `"
        + needle
        + "`. percent(defaultScale) == 100 stays true if defaultScale returns to 1.25."
    )
print("ok: MenuMetrics.defaultScale is 0.9375 and the suite locks that literal")
PY
