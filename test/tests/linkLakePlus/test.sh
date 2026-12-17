#!/usr/bin/env bash
source ../common.sh

./clean.sh

# An executable that imports Lake links the toolchain's static `libLake.a` (as
# Batteries' `runLinter` does). lake-plus v0.14.1: the installed `libLake.a` must hold
# all of this Lake's modules, including those only lake-plus has (`Lake.Load.Registry`).

mkdir work && cd work
cat > lakefile.toml <<'TOML'
name = "uselake"
[[lean_exe]]
name = "uselake"
root = "Main"
TOML
cat > Main.lean <<'LEAN'
import Lake
import Lake.Load.Registry
def main : IO Unit := do
  let ws ← Lake.Registry.list "registry"
  IO.println s!"registered: {ws.size}"
LEAN
test_out "registered: 0" exe uselake
