#!/bin/sh
# The iCloud container and the key-value store id live in the two entitlements
# files. NSUbiquitousKeyValueStore.default reads those. A Swift copy is not read.
set -eu
mac=GrokCursorUsage/GrokCursorUsage.entitlements
ios=GrokCursorUsageIOS/GrokCursorUsageIOS.entitlements

extract() {
  python3 - "$1" << 'PY'
import re, sys
text = open(sys.argv[1]).read()
def one(key):
    match = re.search(
        rf"<key>{re.escape(key)}</key>\s*(?:<array>\s*)?<string>([^<]+)</string>",
        text,
    )
    if not match:
        sys.exit(f"error: {sys.argv[1]} is missing {key}")
    print(match.group(1))
one("com.apple.developer.icloud-container-identifiers")
one("com.apple.developer.ubiquity-kvstore-identifier")
PY
}

mac_ids=$(extract "$mac")
ios_ids=$(extract "$ios")
if [ "$mac_ids" != "$ios_ids" ]; then
  echo "error: $mac and $ios must use the same iCloud container and key-value store id." >&2
  echo "Mac:" >&2
  echo "$mac_ids" >&2
  echo "iPhone:" >&2
  echo "$ios_ids" >&2
  exit 1
fi

if grep -nE 'iCloudContainerID|kvStoreIdentifier' -r --include='*.swift' .; then
  echo "error: delete QuotaSnapshotCodec.iCloudContainerID and kvStoreIdentifier. The app never reads them. Change the container in both entitlements files." >&2
  exit 1
fi

echo "ok: both entitlements share one iCloud container, and Swift does not keep a second copy"
