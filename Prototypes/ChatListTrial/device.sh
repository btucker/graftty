#!/bin/bash
# device.sh OUT DEVICE: installs the signed trial, runs every list twice, then removes the app again.
set -u; out="$1"; device="$2"; r="$out/device"; mkdir -p "$r"
xcrun devicectl device install app --device "$device" "$out/dev/ChatListTrial.app" || exit 1
for i in 1 2; do for m in tiled swiftui native; do for k in std hard; do
  timeout 120 xcrun devicectl device process launch --console --terminate-existing --device "$device" com.quotably.chatlisttrial $m split $k > "$r/phone-$m-split-$k-$i.txt" 2>&1
done; done; done
xcrun devicectl device uninstall app --device "$device" com.quotably.chatlisttrial
