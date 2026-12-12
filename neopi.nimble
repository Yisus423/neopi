version       = "0.0.1"
author        = "jesus"
description   = "Minimal coding agent core: provider primitives + Lua extensibility"
license       = "MIT"
srcDir        = "src"
binDir        = "build"

import std/os
bin           = @["neopi"]

requires "nim >= 2.0.0"
# Pinned by commit, never a local path and never a RANGE: a fresh clone resolves
# these itself, and a range lets two revisions of the same package sit in
# `~/.nimble/pkgs2` while `nimblePath` picks between them by hash order (which is
# how chronos 4.0.4 and 4.4.1 coexisted, with the version number unable to tell
# them apart). The commit is the only thing that decides.
#
# nimterm is OUR fork (upstream `martineastwood/nimterm` is the one that got
# deleted once); the SSE parser's package name is `server_sent_events` even
# though its module is `sse`.
requires "https://github.com/Yisus423/nimterm#d206e94"
requires "https://github.com/iceberg-work/sse#87934ce"
# chronos is pinned by EXACT VERSION, not by commit URL: 4.0.4 is also installed
# for `nimlangserver`, but the two copies carry DIFFERENT versions, and Nim's
# `nimblePath` keeps the higher one — so the compiler's choice is already
# decided by the version, which is what a hash cannot do for two copies of the
# SAME version. The exact requirement stops a fresh install from adding an old
# copy, and nimble 0.24.1 cannot resolve this URL as a commit requirement anyway
# ("Unable to identify url").
requires "chronos == 4.4.1"

task bench, "Run the TUI measurement harness (headless, no terminal)":
  # Same env need as the tests: the disk-backed TMPDIR (/tmp is a small
  # tmpfs). The harness renders through a fake backend, so it needs no
  # terminal.
  if not existsEnv("TMPDIR"):
    putEnv("TMPDIR", getHomeDir() / "tmp-nim")
  exec "nim c -r --hints:off --threads:on --mm:orc -o:build/tui_bench bench/tui_bench.nim"

task test, "Run the test suite":
  # The suite's only env need is a disk-backed TMPDIR (/tmp is a small tmpfs);
  # set here so `nimble test` is self-contained. Existing values win.
  if not existsEnv("TMPDIR"):
    putEnv("TMPDIR", getHomeDir() / "tmp-nim")
  exec "nim c -r --hints:off --threads:on --mm:orc -o:build/tp_all tests/tp_all.nim"
  # The busted specs for the Lua layer, through the test-only runner (never
  # shipped; a failing spec exits non-zero and fails this task).
  exec "nim c --hints:off --threads:on --mm:orc -o:build/busted_main tests/busted_main.nim"
  exec "./build/busted_main tests/spec"

task release, "Build the static release package (bin + share/neopi/runtime)":
  # The RELEASE path, not the development one: LuaJIT is compiled from source
  # ONCE per machine (cached in build/luajit/) and linked statically, so the
  # binary does not depend on a system-wide `libluajit-5.1.so.2` the user may
  # not have. The daily `nim c`/`nimble build` stays dynamic and fast.
  const releaseVersion = "0.0.1"
  const luaJitCache = "build/luajit"
  if not existsEnv("TMPDIR"):
    putEnv("TMPDIR", getHomeDir() / "tmp-nim")
  # 1. LuaJIT static, cached: download + make only when the .a is missing.
  exec """
set -e
mkdir -p build/luajit
if [ ! -f build/luajit/libluajit.a ]; then
  rm -rf build/luajit/src
  mkdir -p build/luajit/src
  curl -fL --retry 3 -o build/luajit/luajit.tar.gz https://github.com/LuaJIT/LuaJIT/archive/refs/heads/v2.1.tar.gz
  tar -xzf build/luajit/luajit.tar.gz -C build/luajit/src
  make -C build/luajit/src/LuaJIT-2.1 -j2
  cp build/luajit/src/LuaJIT-2.1/src/libluajit.a build/luajit/libluajit.a
fi
"""
  # 2. The static neopi binary (lua.nim switches passL on -d:staticLuaJIT).
  exec "nim c --hints:off --threads:on --mm:orc -d:staticLuaJIT -o:build/neopi src/neopi.nim"
  # 3. The distribution package, laid out the way neovim installs its runtime.
  exec """
set -e
PKG=build/package/neopi-""" & releaseVersion & """-linux-x86_64
rm -rf "$PKG"
mkdir -p "$PKG/bin" "$PKG/share/neopi"
cp build/neopi "$PKG/bin/neopi"
cp -r runtime "$PKG/share/neopi/runtime"
tar -czf "$PKG.tar.gz" -C build/package "neopi-""" & releaseVersion & """-linux-x86_64"
echo "release package: $PKG.tar.gz"
"""
