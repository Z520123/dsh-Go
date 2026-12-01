#!/usr/bin/env bash
# `flutter build ios` with these arguments. Reading a job's log takes a GitHub sign-in
# and its annotations don't, so on failure the compiler's errors go up as annotations
# as well (at most ten: GitHub's limit for one step).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
# 引擎的原生部分是在 Xcode 的阶段脚本里编的，而 flutter 平时不显示那些脚本的输出：
# 缺工具或者编不过，这里只看得到一句「Failed to build iOS app」，真正的原因被吞掉。
# 所以先单独编一遍：错就当场把编译器的原话报出来，编好了 Xcode 那一步直接复用。
if [ -f "$ROOT/app/ios/Engine/.ready" ]; then
  ENGINE_OUT="$ROOT/app/ios/Engine/build/iphoneos"
  bash "$ROOT/tooling/ios/build-engine-native.sh" iphoneos "$ENGINE_OUT" || exit 1
  bash "$ROOT/tooling/ios/build-guest-addon.sh" iphoneos "$ENGINE_OUT/guest" || exit 1
  # embed-engine.sh 靠这个 stamp 判断能不能跳过重编，算的东西必须和它一致。
  INPUTS="$(cat "$ROOT/runtime/ios/host/"* "$ROOT/runtime/ohos/host/publication_binding.cc" \
    "$ROOT/app/ohos/entry/src/main/cpp/host_core.cpp" "$ROOT/app/ohos/entry/src/main/cpp/host_core.h" \
    "$ROOT/tooling/ios/build-engine-native.sh" "$ROOT/tooling/ios/embed-engine.sh" | shasum -a 256)"
  printf '%s' "$INPUTS" >"$ENGINE_OUT/.inputs"
fi

# The library ships with the iOS app; sensitive capabilities are disabled until
# the user enables them in the app. This does not install an XCTest runner.
if ! bash "$ROOT/tooling/ios/build-phone-self-runner.sh"; then
  printf '::error::The pinned iOS phone native library did not build.\n' >&2
  exit 1
fi

log="$(mktemp)"
flutter build ios "$@" 2>&1 | tee "$log"
status=${PIPESTATUS[0]}
if [ "$status" -ne 0 ]; then
  # Flutter prints Xcode's message with its file on the line after.
  awk '/\(Xcode\):|error:|Error:/ {
    line = $0
    if (getline following > 0) line = line " | " following
    print line
  }' "$log" | awk '!seen[$0]++' | cut -c1-600 | head -10 | sed -e 's/%/%25/g' -e 's/^/::error::/'
  # 注解最多十条，阶段脚本的原话往往一条都抓不到；把日志尾巴也贴出来。
  printf '\n::group::tail of the flutter log\n'
  tail -n 120 "$log"
  printf '::endgroup::\n'
fi
exit "$status"
