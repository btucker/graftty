#!/bin/bash
# repeat.sh OUT SIMULATOR: three Mac runs of every list, and two more in the simulator, side by side.
set -u; out="$1"; udid="$2"; mac="$out/mac/ChatListTrial.app/Contents/MacOS/ChatListTrial"; r="$out/final"; mkdir -p "$r"
( for i in 1 2 3; do
    for m in tiled swiftui native; do for k in std hard; do timeout 100 "$mac" $m split $k > "$r/mac-$m-split-$k-$i.txt" 2>&1 & done; done; wait
  done
  for m in tiled swiftui native; do timeout 100 "$mac" $m whole std > "$r/macwhole-$m-$i.txt" 2>&1 & done; wait ) &
( for i in 1 2; do for m in tiled swiftui native; do for k in std hard; do
    timeout 120 xcrun simctl launch --console "$udid" com.quotably.chatlisttrial $m split $k > "$r/sim-$m-split-$k-$i.txt" 2>&1
  done; done; done ) &
wait
