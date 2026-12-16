/-
Copyright (c) 2026 lake-plus contributors. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Config.Env
public import Lake.Util.Log
public import Lake.Util.Version
public import Lake.Util.JsonObject
public import Lake.Util.Git
import Lake.Util.GitMirror
import Lake.Util.IO
import Init.Data.String.Basic
import Init.Data.String.TakeDrop
import Init.Data.String.Search

/-! # The rupm package index

A Git repository with one JSON file per package (`packages/<name>.json`) that
lists the published versions: tag, commit, and toolchain of each.
See `doc/ccc-claude/index-format.md`. Lake keeps a bare clone of the index next to
its Git mirrors and reads the files with `git show`, so the index works offline
once fetched.
-/

open System Lean

namespace Lake.Index

/-- A published version of a package. -/
public structure Version where
  version : StdVer
  tag : String
  rev : String
  toolchain : String
  subDir? : Option FilePath := none
  yanked : Bool := false
  deriving Inhabited

public protected def Version.fromJson? (val : Json) : Except String Version := do
  let obj ← JsonObject.fromJson? val
  let ver : String ← obj.get "version"
  let version ← StdVer.parse ver
  return {
    version
    tag := ← obj.get "tag"
    rev := ← obj.get "rev"
    toolchain := ← obj.getD "toolchain" ""
    subDir? := (← obj.get? "subDir" : Option String).map FilePath.mk
    yanked := ← obj.getD "yanked" false
  }

public instance : FromJson Version := ⟨Version.fromJson?⟩

/-- A package of the index. -/
public structure Package where
  name : String
  repo : String
  versions : Array Version
  deriving Inhabited

public protected def Package.fromJson? (val : Json) : Except String Package := do
  let obj ← JsonObject.fromJson? val
  return {
    name := ← obj.get "name"
    repo := ← obj.get "repo"
    versions := ← obj.getD "versions" #[]
  }

public instance : FromJson Package := ⟨Package.fromJson?⟩

/-- The ref of the local index clone that holds the fetched index. -/
def indexRef : String := "refs/lake/index"

/-- The local bare clone of the index at `url`. -/
public def localRepo (env : Env) (url : String) : Option GitRepo :=
  env.indexDir?.map (GitMirror.ofUrl · url)

/--
Seconds since the index was last fetched, if it ever was. (Lake has no wall clock
API at hand, so compare the stamp's modification time with a new file's.)
-/
def secondsSinceFetch? (repo : GitRepo) : BaseIO (Option Nat) :=
  (do
    let fetched ← getMTime (repo.dir / "lake-index-fetched")
    let tmp := repo.dir / "lake-index-now"
    IO.FS.writeFile tmp ""
    let now ← getMTime tmp
    IO.FS.removeFile tmp
    return some (now.sec.toNat - fetched.sec.toNat)
  ).catchExceptions fun _ => pure none

/--
Makes the index at `url` available locally and returns its clone: fetches it
unless it was fetched in the last minute or Lake is offline.
-/
public def update (env : Env) (url : String) : LoggerIO GitRepo := do
  let some repo := localRepo env url
    | error "the package index needs a cache directory (set `LAKE_INDEX_DIR`)"
  GitMirror.ensure repo
  let fetched ← repo.testGit #["rev-parse", "--verify", "--quiet", indexRef]
  if env.offline then
    unless fetched do
      error s!"the package index {url} has not been fetched yet and Lake is offline; \
        run Lake once without `--offline` (or `LAKE_OFFLINE`)"
    return repo
  if fetched then
    if let some secs ← secondsSinceFetch? repo then
      if secs < 60 then return repo
  logInfo s!"updating the package index {url}"
  if (← repo.testExecGit #["fetch", "--quiet", "--no-tags", url, s!"+HEAD:{indexRef}"]) then
    IO.FS.writeFile (repo.dir / "lake-index-fetched") ""
  else if fetched then
    logWarning s!"could not update the package index {url}; using the copy fetched earlier"
  else
    error s!"could not fetch the package index {url}"
  return repo

/-- Reads a package's entry from the local index clone. -/
public def readPackage? (repo : GitRepo) (name : String) : LoggerIO (Option Package) := do
  let some text ← repo.captureGit? #["show", s!"{indexRef}:packages/{name}.json"]
    | return none
  match Json.parse text >>= fromJson? with
  | .ok pkg => return some pkg
  | .error e => error s!"{name}: invalid entry in the package index: {e}"

/-- The Lean version of a toolchain string such as `leanprover/lean4:v4.37.0`. -/
public def toolchainLeanVersion (toolchain : String) : String :=
  let t := toolchain.trimAscii.copy
  let v := match t.split ':' |>.toStringList with
    | [_, v] => v
    | _ => t
  if v.startsWith "v" then (v.drop 1).copy else v

/--
The version to use for a requirement: the newest version (not yanked) in `range`
built for the Lean version `leanVer`, or else the newest one in `range` (the
returned flag is then `false`).
-/
public def select (pkg : Package) (range? : Option VerRange) (leanVer : String) :
    Option (Version × Bool) :=
  let ok := pkg.versions.filter fun v =>
    !v.yanked && (range?.map (·.test v.version) |>.getD
      -- no range: any release version
      v.version.specialDescr.isEmpty)
  let newest (vs : Array Version) : Option Version :=
    vs.foldl (init := none) fun best v =>
      match best with
      | some b => if compare v.version b.version == .gt then some v else some b
      | none => some v
  match newest (ok.filter (toolchainLeanVersion ·.toolchain == leanVer)) with
  | some v => some (v, true)
  | none => (newest ok).map (·, false)

/-- The newest version (not yanked) of a package, whatever its toolchain. -/
public def newest? (pkg : Package) : Option Version :=
  pkg.versions.foldl (init := none) fun best v =>
    if v.yanked then best else
    match best with
    | some b => if compare v.version b.version == .gt then some v else some b
    | none => some v

end Lake.Index
