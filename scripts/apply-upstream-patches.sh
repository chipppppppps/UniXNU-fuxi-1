#!/usr/bin/env bash
# Check out the commit that each upstream-patches/*.patch is based on and apply the patch.
# usage: scripts/apply-upstream-patches.sh [UNIXNU_CHECKOUT]   (default: ../UniXNU; must be a fresh clone without local changes)
set -euo pipefail
DEV=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
UNI=$(cd "${1:-$DEV/../UniXNU}" && pwd)
one() {   # NAME DIRECTORY
  local patch=$DEV/upstream-patches/$1.patch dir=$2 url base
  case "$1" in
    DarwinBoot) base=f4fda8138f421dad6c85c7911505c74f37c83478 ;;
    RamBlock) base=847e7207056bd9d2b93543b43cc272fdf6ebf57d ;;
    *) base="" ;;
  esac
  if [ -n "$base" ]; then
    url="https://github.com/UniXNU/$1.git"
    patch=""
  else
    url=$(sed -n '1s/.*against \([^ ]*\) @.*/\1/p' "$patch"); base=$(sed -n '1s/.* @ \([0-9a-f]\{40\}\).*/\1/p' "$patch")
  fi
  [ -e "$dir/.git" ] || git clone -q "$url" "$dir"
  [ -z "$(git -C "$dir" status --porcelain --ignore-submodules=all --untracked-files=no)" ] || { echo "$dir has local changes: stopped"; exit 1; }
  git -C "$dir" cat-file -e "$base^{commit}" 2>/dev/null || git -C "$dir" fetch -q "$url" "$base"
  git -C "$dir" checkout -q "$base"
  if [ "$1" = UniXNU ]; then git -C "$dir" submodule update -q --init --recursive; fi
  if [ -z "$patch" ]; then echo "$1 $base"; return; fi
  git -C "$dir" apply --whitespace=nowarn "$patch"
  echo "$1: $base + patch"
}
one UniXNU "$UNI"
for n in DarwinBoot RamBlock Adreno740 AdrenoMetal ArmCpu GopFramebuffer SoftwareAES Ath12kWifi; do one $n "$UNI/drivers/$n"; done
one XnuPrelink "$UNI/kits/XnuPrelink"
one QcomDwc3 "$DEV/drivers/QcomDwc3"
