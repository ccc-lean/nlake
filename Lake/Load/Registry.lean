/-
Copyright (c) 2026 ccc-lean. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Init.System.IO
import Init.Data.String.Basic
import Init.Data.String.TakeDrop
import Init.Data.String.Search

/-! # Workspace Registry

Lake records every workspace it loads in a registry directory
(by default `~/.cache/nlake/workspaces`): one small file per workspace,
named after a hash of its path and containing the path.
`lake cache du` and `lake cache gc` use it to find what the shared
caches (artifacts and Git mirrors) are still used by.
-/

open System
namespace Lake.Registry

/-- The registry file for the workspace at `wsDir`. -/
def entryFile (registryDir wsDir : FilePath) : FilePath :=
  registryDir / (String.ofList (Nat.toDigits 16 (hash wsDir.toString).toNat) ++ ".path")

/-- Records the workspace at `wsDir` (an absolute path). Never fails. -/
public def register (registryDir wsDir : FilePath) : BaseIO PUnit := do
  let file := entryFile registryDir wsDir
  discard <| EIO.toBaseIO do
    unless (← file.pathExists) do
      IO.FS.createDirAll registryDir
      IO.FS.writeFile file (wsDir.toString ++ "\n")

/-- The registered workspaces: their registry file and their directory. -/
public def list (registryDir : FilePath) : IO (Array (FilePath × FilePath)) := do
  let ents ← try registryDir.readDir catch
    | .noFileOrDirectory .. => pure #[]
    | e => throw e
  ents.filterMapM fun ent => do
    unless ent.fileName.endsWith ".path" do return none
    let path := (← IO.FS.readFile ent.path).trimAscii.copy
    if path.isEmpty then return none
    return some (ent.path, FilePath.mk path)

/-- Whether a registered workspace still exists (its directory and `.lake` are there). -/
public def isLive (wsDir : FilePath) : BaseIO Bool := do
  return (← wsDir.isDir) && (← (wsDir / ".lake").isDir)

end Lake.Registry
