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
import Init.System.Platform
import Lake.Util.IO
import Init.Data.String.Basic
import Init.Data.String.TakeDrop
import Init.Data.String.Search
import Init.Data.String.Modify

/-! # The rupm package index

A Git repository with one JSON file per package (`packages/<name>.json`) that
lists the published versions: tag, commit, and toolchain of each.
See `doc/ccc-claude/index-format.md`. Lake keeps a bare clone of the index next to
its Git mirrors and reads the files with `git show`, so the index works offline
once fetched.
-/

open System Lean

namespace Lake.Index

/-- A prebuilt build of a version: a build archive (as `lake pack` makes) to unpack into `.lake/build`. -/
public structure Build where
  /-- The toolchain the build was made with. -/
  toolchain : String
  /-- The platform (see `platform`), or `any`. -/
  platform : String
  url : String
  deriving Inhabited

public protected def Build.fromJson? (val : Json) : Except String Build := do
  let obj ← JsonObject.fromJson? val
  return {
    toolchain := ← obj.get "toolchain"
    platform := ← obj.getD "platform" "any"
    url := ← obj.get "url"
  }

public instance : FromJson Build := ⟨Build.fromJson?⟩

/--
A requirement of a published version on another package of the index (one with no
Git or path source), as `lake publish` records it.
-/
public structure Dep where
  name : String
  /-- The version range; `none` for any release version. -/
  range? : Option VerRange := none
  deriving Inhabited

/-- The requirements of an entry's `deps` that are on packages of the index. -/
def parseDeps (deps : Array Json) : Except String (Array Dep) :=
  deps.filterMapM fun d => do
    let obj ← JsonObject.fromJson? d
    if (← obj.get? "git" : Option String).isSome then return none
    if (← obj.getD "path" false) then return none
    let name ← obj.get "name"
    match (← obj.get? "version" : Option String) with
    | some r => return some {name, range? := some (← VerRange.parse r)}
    | none => return some {name}

/-- A published version of a package. -/
public structure Version where
  version : StdVer
  tag : String
  rev : String
  toolchain : String
  subDir? : Option FilePath := none
  yanked : Bool := false
  builds : Array Build := #[]
  deps : Array Dep := #[]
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
    builds := ← obj.getD "builds" #[]
    deps := ← parseDeps (← obj.getD "deps" #[])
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

/- The index URLs this Lake process has fetched (an update resolves many dependencies). -/
builtin_initialize fetchedThisRun : IO.Ref (Array String) ← IO.mkRef #[]

/--
Makes the index at `url` available locally and returns its clone: fetches it
once per Lake run, unless Lake is offline.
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
  if fetched && (← fetchedThisRun.get).contains url then
    return repo
  logInfo s!"updating the package index {url}"
  if (← repo.testExecGit #["fetch", "--quiet", "--no-tags", url, s!"+HEAD:{indexRef}"]) then
    fetchedThisRun.modify (·.push url)
  else if fetched then
    logWarning s!"could not update the package index {url}; using the copy fetched earlier"
  else
    error s!"could not fetch the package index {url}"
  return repo

/- Index URLs a quiet lookup (`updateQuiet?`) already tried to fetch in this Lake run. -/
builtin_initialize triedQuietly : IO.Ref (Array String) ← IO.mkRef #[]

/--
The local clone of the index at `url` for an optional lookup (prebuilt builds of Git
dependencies): fetches it at most once per Lake run, says so only in verbose output,
and on failure uses an earlier copy or returns `none` instead of failing.
-/
public def updateQuiet? (env : Env) (url : String) : LoggerIO (Option GitRepo) := do
  let some repo := localRepo env url | return none
  try
    GitMirror.ensure repo
    let fetched ← repo.testGit #["rev-parse", "--verify", "--quiet", indexRef]
    if env.offline || (← fetchedThisRun.get).contains url || (← triedQuietly.get).contains url then
      return if fetched then some repo else none
    triedQuietly.modify (·.push url)
    logVerbose s!"updating the package index {url}"
    if (← repo.testExecGit #["fetch", "--quiet", "--no-tags", url, s!"+HEAD:{indexRef}"]) then
      fetchedThisRun.modify (·.push url)
      return some repo
    return if fetched then some repo else none
  catch _ =>
    return none

/-- Whether two Git URLs name the same repository (ignoring scheme, `.git`, and case). -/
public def sameRepo (a b : String) : Bool :=
  norm a == norm b
where
  norm (u : String) : String :=
    let u := u.trimAscii.copy.map Char.toLower
    let u := if u.startsWith "git@" then (u.drop 4).copy.map (fun c => if c == ':' then '/' else c) else u
    let u := if u.startsWith "https://" then (u.drop 8).copy
      else if u.startsWith "http://" then (u.drop 7).copy else u
    let u := if u.endsWith "/" then (u.dropEnd 1).copy else u
    if u.endsWith ".git" then (u.dropEnd 4).copy else u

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
The platform name of builds in the index: the one Lean releases (and elan) use,
`darwin_aarch64`, `darwin`, `linux`, `linux_aarch64` or `windows`. Unlike
`System.Platform.target`, it does not change with the OS version.
-/
public def platform : String :=
  let t := System.Platform.target
  let arm := t.startsWith "aarch64" || t.startsWith "arm64"
  let os := if System.Platform.isOSX then "darwin"
    else if System.Platform.isWindows then "windows" else "linux"
  if arm then s!"{os}_aarch64" else os

/-- The URL of a prebuilt build of `v` for Lean `leanVer` on this platform, if the index lists one. -/
public def Version.buildUrl? (v : Version) (leanVer : String) : Option String :=
  v.builds.find? (fun b =>
    toolchainLeanVersion b.toolchain == leanVer &&
    (b.platform == "any" || b.platform == platform)) |>.map (·.url)

/--
**lake-plus.** The prebuilt build of a Git dependency at commit `rev` of `gitUrl`: that
of the version of package `name` that the index at `env`'s URL lists at this commit
of the same repository, if it has one for Lean `leanVer` on this platform. Fetches
the index at most once per run (`updateQuiet?`); any problem means no build.
-/
public def buildForCommit? (env : Env) (name gitUrl rev leanVer : String) : LoggerIO (Option String) := do
  let some url := env.indexUrl? | return none
  let some index ← updateQuiet? env url | return none
  let pkg? ← try readPackage? index name catch _ => pure none
  let some pkg := pkg? | return none
  unless sameRepo pkg.repo gitUrl do return none
  let some v := pkg.versions.find? (·.rev == rev) | return none
  return v.buildUrl? leanVer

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

/--
The versions a solver may pick for `pkg` under the ranges `ranges` (all must hold),
best first: built for Lean `leanVer` before the others, newer before older. Yanked
versions are left out, and prereleases unless a range asks for them.
-/
public def candidates (pkg : Package) (ranges : Array VerRange) (leanVer : String) : Array Version :=
  let ok := pkg.versions.filter fun v =>
    !v.yanked && (if ranges.isEmpty then v.version.specialDescr.isEmpty
      else ranges.all (·.test v.version))
  let key (v : Version) := toolchainLeanVersion v.toolchain == leanVer
  ok.qsort fun a b =>
    if key a != key b then key a else compare a.version b.version == .gt

/-- The newest version (not yanked) of a package, whatever its toolchain. -/
public def newest? (pkg : Package) : Option Version :=
  pkg.versions.foldl (init := none) fun best v =>
    if v.yanked then best else
    match best with
    | some b => if compare v.version b.version == .gt then some v else some b
    | none => some v

end Lake.Index
