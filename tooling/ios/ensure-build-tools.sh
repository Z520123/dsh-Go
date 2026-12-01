#!/usr/bin/env bash
# GitHub 的 macOS 机器不保证装了 lld / meson / ninja，而 iSH 内核那一步编译要用到它们
# （见 tooling/ios/ish/build.py 的 require_build_tools）。这里缺什么补什么，装完把
# 对应的 bin 目录写进 GITHUB_PATH，好让后面 Compile 那一步也能找到。
#
# 只在 CI 里动手：本地机器上不该为了一次构建去 brew install 一堆东西。
set -euo pipefail

if [ "${CI:-}" != "true" ]; then
  printf 'not in CI; leaving the local toolchain alone\n'
  exit 0
fi

need=()
for tool in clang ld.lld meson ninja; do
  command -v "$tool" >/dev/null 2>&1 || need+=("$tool")
done
if [ ${#need[@]} -eq 0 ]; then
  printf 'build tools already present\n'
  exit 0
fi

# ld.lld 来自 lld，clang 来自 llvm，meson / ninja 各有自己的 formula。
formulae=()
for tool in "${need[@]}"; do
  case "$tool" in
    clang) formulae+=(llvm) ;;
    ld.lld) formulae+=(lld) ;;
    meson) formulae+=(meson) ;;
    ninja) formulae+=(ninja) ;;
  esac
done
printf 'installing build tools: %s\n' "${formulae[*]}"
HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 brew install "${formulae[@]}"

# keg-only 的 formula 不会自动进 PATH。
for keg in llvm lld; do
  if prefix="$(brew --prefix "$keg" 2>/dev/null)" && [ -d "$prefix/bin" ]; then
    printf '%s\n' "$prefix/bin" >>"${GITHUB_PATH:-/dev/null}"
  fi
done

for tool in clang ld.lld meson ninja; do
  command -v "$tool" >/dev/null 2>&1 || {
    printf 'still missing after install: %s\n' "$tool" >&2
    exit 1
  }
done
printf 'build tools ready\n'
