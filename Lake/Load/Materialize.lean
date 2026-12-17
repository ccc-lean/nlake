/-
Copyright (c) 2017 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Gabriel Ebner, Sebastian Ullrich, Mac Malone
-/
module

prelude
public import Lake.Config.Env
public import Lake.Load.Manifest
public import Lake.Config.Package
import Lake.Util.Git
import Lake.Util.GitMirror
import Lake.Util.IO
import Lake.Reservoir
public import Lake.Load.Index

set_option doc.verso true

open System Lean

/-! # Dependency Materialization
Definitions to "materialize" a package dependency.
That is, clone a local copy of a Git dependency at a specific revision
or resolve a local path dependency.
-/

namespace Lake

/--
Materialize the Git repository from {lean}`url` into {lean}`repo` at {lean}`rev?`.

If no revision is specified (i.e., {lean}`rev? = none`), the latest {lit}`master` is used.

If {lean}`mirrorRoot?` is set and {lean}`url` is remote, objects come from the shared
mirror of {lean}`url` under {lean}`mirrorRoot?` (see {lit}`Lake.Util.GitMirror`), which
fetches only what it lacks. Otherwise, the repository fetches from {lean}`url` itself.

If {lean}`offline` is set, nothing is fetched: the revision must already be available.
-/
def materializeGitRepo
  (name : String) (repo : GitRepo) (url : String) (rev? : Option GitRev)
  (mirrorRoot? : Option FilePath := none) (offline := false)
: LoggerIO Unit := do
  let rev := rev?.getD Git.upstreamBranch
  let remote := Git.defaultRemote
  let isLocal ← FilePath.pathExists url
  let url ← resolveUrl url
  -- # Setup repository
  let existed ← repo.gitExists
  if existed then
    -- The URL may be updated even without a `lake update`.
    -- This ensures a package's `remoteUrl?` reflects Git's by default.
    if let some oldUrl ← repo.getRemoteUrl? remote then
      unless oldUrl = url do
        logInfo s!"{name}: remote URL changed\
          \n  old: {oldUrl}\
          \n  new: {url}"
        repo.setRemoteUrl remote url
    else
      repo.addRemote remote url
  else
    logInfo s!"{name}: materializing new dependency"
    IO.FS.createDirAll repo.dir
    repo.quietInit
    repo.addRemote remote url
  if let some root := mirrorRoot? then
    unless isLocal do
      fromMirror (GitMirror.ofUrl root url) url rev
      return
  -- # Workspace-local repository (no mirror)
  if existed then
    -- Skip fetch if already on revision. Avoids errors when offline.
    -- https://github.com/leanprover/lake/issues/104
    if (← repo.getHeadRevision?) = some rev then
      checkDiff
      return
    if rev.isFullSha1 then
      -- If missing, `findCommit?` will fetch to try and find it (on a partial clone).
      if (← repo.findCommit? rev).isSome then
        checkout rev
        return
  if offline then
    error (offlineMissing rev none)
  logInfo s!"{name}: fetching revision '{rev}' from {url}"
  let some rev ← repo.fetchRevision? remote rev
    | error (fetchFailed rev url)
  if (← repo.getHeadRevision?) = some rev then -- e.g., new tag = old rev
    checkDiff
    return
  checkout rev
  -- Cleanup unreachable references and objects to prevent excessive repository growth
  repo.pruneRemote remote
  repo.gcAuto
where
  @[inline] resolveUrl url := do
    if (← FilePath.pathExists url) then
      let some path ← resolvePath? url
        | error s!"{name}: failed to resolve path:\n  {url}"
      return path.toString
    else
      return url
  fromMirror mirror url rev : LoggerIO Unit := do
    GitMirror.ensure mirror
    GitMirror.link repo mirror
    -- Already checked out (and the objects are still readable)
    if rev.isFullSha1 then
      if (← repo.getHeadRevision?) = some rev then
        if (← GitMirror.hasCommitTree repo rev) then
          checkDiff
          return
    -- Available without fetching
    if let some sha ← GitMirror.resolveLocal? mirror rev then
      if rev.isFullSha1 then
        checkoutIfNeeded sha
        return
      if offline then
        logWarning s!"{name}: offline; using commit '{sha}' last fetched for revision '{rev}'"
        checkoutIfNeeded sha
        return
    -- A commit the workspace copy already holds itself (e.g., from before the mirror)
    if rev.isFullSha1 then
      if (← GitMirror.hasCommitTree repo rev) then
        checkoutIfNeeded rev
        return
    if offline then
      error (offlineMissing rev mirror)
    logInfo s!"{name}: fetching revision '{rev}' from {url}"
    let some sha ← GitMirror.fetchRev? mirror url rev
      | error (fetchFailed rev url)
    GitMirror.link repo mirror -- the fetch moved the mirror's shallow boundary
    checkoutIfNeeded sha
    mirror.gcAuto
  checkoutIfNeeded sha : LoggerIO Unit := do
    if (← repo.getHeadRevision?) = some sha then
      if (← GitMirror.hasCommitTree repo sha) then
        checkDiff
        return
    checkout sha
  @[inline] checkout rev := do
    logInfo s!"{name}: checking out revision '{rev}'"
    repo.checkoutDetach rev
    -- Remove untracked files from tracked folders in the package.
    -- This helps ensure reproducible behavior by removing leftovers.
    -- For example, Lake will trust leftover `.hash` files unconditionally,
    -- so stale ones from the previous revision cause incorrect trace computations.
    repo.clean
    checkDiff
  @[inline] checkDiff := do
    if (← repo.hasDiff) then
      logWarning s!"{name}: repository has local changes:\n  {repo.dir}"
  fetchFailed (rev url : String) :=
    s!"{name}: failed to fetch the package revision\
      \n  {rev}\
      \nfrom the Git repository at\
      \n  {url}"
  offlineMissing (rev : String) (mirror? : Option GitRepo) :=
    let where_ := match mirror? with
      | some mirror => s!"the Git mirror\n  {mirror}"
      | none => s!"the repository\n  {repo}"
    s!"{name}: revision '{rev}' is not available offline; it is not in {where_}\
      \nrun Lake once without `--offline` (or `LAKE_OFFLINE`) to fetch it"

public structure MaterializedDep where
  /-- Absolute path to the materialized package. -/
  pkgDir : FilePath
  /-- Path to the materialized package relative to the workspace's root directory. -/
  relPkgDir : FilePath
  /--
  URL for the materialized package.
  Used as the endpoint from which to fetch cloud releases for the package.
  -/
  remoteUrl : String
  /-- The manifest for the dependency or the error produced when trying to load it. -/
  manifest? : Except IO.Error Manifest
  /-- The manifest entry for the dependency. -/
  manifestEntry : PackageEntry
  deriving Inhabited

namespace MaterializedDep

@[inline] public def name (self : MaterializedDep) : Name :=
  self.manifestEntry.name

@[inline] public def prettyName (self : MaterializedDep) : String :=
  self.manifestEntry.name.toString (escape := false)

@[inline] public def scope (self : MaterializedDep) : String :=
  self.manifestEntry.scope

/-- Path to the dependency's manfiest file (relative to {lean}`relPkgDir`). -/
@[inline] public def relManifestFile? (self : MaterializedDep) : Option FilePath :=
  self.manifestEntry.manifestFile?

/-- Path to the dependency's manfiest file (relative to {lean}`relPkgDir`). -/
@[inline] public def relManifestFile (self : MaterializedDep) : FilePath :=
  self.relManifestFile?.getD defaultManifestFile

/-- Absolute path to the dependency's manfiest file. -/
@[inline] public def manifestFile (self : MaterializedDep) : FilePath :=
  self.pkgDir / self.relManifestFile

/-- Path to the dependency's configuration file (relative to {lean}`relPkgDir`). -/
@[inline] public def relConfigFile (self : MaterializedDep) : FilePath :=
  self.manifestEntry.configFile

/-- Absolute path to the dependency's configuration file. -/
@[inline] public def configFile (self : MaterializedDep) : FilePath :=
  self.pkgDir / self.relConfigFile

public def fixedToolchain (self : MaterializedDep) : Bool :=
  match self.manifest? with
  | .ok manifest => manifest.fixedToolchain
  | _ => false

end MaterializedDep

def pkgNotIndexed (dep : Dependency) : String :=
  let (leanVer, tomlVer) :=
    match dep.version with
    | .none => ("", "")
    | .git rev => (s!" @ {repr rev}", s!"\n    rev = {repr rev}")
    | .ver ver => (s!" @ {repr ver.toString}", s!"\n    version = {repr ver.toString}")
s!"{dep.fullName}: package not found on Reservoir.

  If the package is on GitHub, you can add a Git source. For example:

    require ...
      from git \"https://github.com/{dep.scope}/{dep.reservoirName}\"{leanVer}

  or, if using TOML:

    [[require]]
    git = \"https://github.com/{dep.scope}/{dep.reservoirName}\"{tomlVer}
    ...
"

@[inline] def mkPath
  (wsDir relPkgsDir relSrc : FilePath) (dirName : String) (copy update : Bool)
: IO FilePath := do
  if copy then
    let relDst := relPkgsDir / dirName
    let dst := wsDir / relDst
    if update then
      removeDirAllIfExists dst
    else if (← dst.pathExists) then
      return relDst
    let src := wsDir / relSrc
    copyDirAll src dst
    return relDst
  else
    return relSrc

/--
Materializes a configuration dependency.
For Git dependencies, updates it to the latest input revision.
-/
public def Dependency.materialize
  (dep : Dependency) (inherited : Bool)
  (lakeEnv : Env) (wsDir relPkgsDir relParentDir : FilePath)
  (solved? : Option Index.Version := none)
: LoggerIO MaterializedDep := do
  if let some src := dep.src? then
    match src with
    | .path dir copy =>
      let relSrc := relParentDir / dir
      let relPath ← mkPath wsDir relPkgsDir relSrc dep.dirName copy (update := true)
      mkDep dep.prettyName (relPath) "" (.path relSrc copy)
    | .git url inputRev? subDir? => do
      let repoUrl := Git.filterUrl? url |>.getD ""
      materializeGit dep.prettyName (relPkgsDir / dep.dirName) url repoUrl inputRev? subDir?
  else
    if dep.scope.isEmpty then
      return ← materializeFromIndex
    if lakeEnv.offline then
      error s!"{dep.fullName}: cannot look up the package on Reservoir offline; \
        run Lake once without `--offline` (or `LAKE_OFFLINE`), or give it a Git source"
    let pkg ← id do
      match (← Reservoir.fetchPkg? lakeEnv dep.scope dep.reservoirName |>.toLogT) with
      | .ok (some pkg) => return pkg
      | .ok none => error <| pkgNotIndexed dep
      | .error .. => error s!"{dep.fullName}: could not materialize package: \
        this may be a transient error or a bug in Lake or Reservoir"
    let relPkgDir := relPkgsDir / pkg.name
    match pkg.gitSrc? with
    | some (.git _ url githubUrl? defaultBranch? subDir?) =>
      let rev? ← id do
        match dep.version with
        | .none => defaultBranch?
        | .git rev => some rev
        | .ver ver =>
          match (← Reservoir.fetchPkgVersions lakeEnv dep.scope dep.reservoirName |>.toLogT) with
          | .ok vers =>
            if let some ver := vers.find? (ver.test ·.version) then
              logInfo s!"{dep.fullName}: using version `{ver.version}` at revision `{ver.revision}`"
              return ver.revision
            else
              error s!"{dep.fullName}: version `{ver}` not found on Reservoir"
          | .error .. => error s!"{dep.fullName}: could not fetch package versions: \
            this may be a transient error or a bug in Lake or Reservoir"
      materializeGit pkg.fullName relPkgDir url (githubUrl?.getD "") rev? subDir?
    | _ => error s!"{pkg.fullName}: Git source not found on Reservoir"
where
  /-- Resolves a requirement with no source and no scope from the rupm package index. -/
  materializeFromIndex : LoggerIO MaterializedDep := do
    let some url := lakeEnv.indexUrl?
      | error s!"{dep.prettyName}: ill-formed dependency: dependency is missing a source, \
        and the package index is disabled (`LAKE_INDEX_URL` is empty)"
    let index ← Index.update lakeEnv url
    let some pkg ← Index.readPackage? index dep.prettyName
      | error s!"{dep.prettyName}: package not found in the package index {url}; \
        give it a Git source (`git = \"...\"`) or a Reservoir scope"
    let relPkgDir := relPkgsDir / dep.dirName
    match dep.version with
    | .git rev =>
      materializeGit dep.prettyName relPkgDir pkg.repo "" (some rev) none
    | ver =>
      let range? := match ver with | .ver r => some r | _ => none
      let rangeStr := range?.map toString |>.getD "*"
      let selected? := match solved? with
        | some v => some (v, Index.toolchainLeanVersion v.toolchain == Lean.versionString)
        | none => Index.select pkg range? Lean.versionString
      let some (v, compatible) := selected?
        | error s!"{dep.prettyName}: no version matching `{rangeStr}` in the package index {url}"
      unless compatible do
        logWarning s!"{dep.prettyName}: no version matching `{rangeStr}` is built for \
          Lean {Lean.versionString}; using {v.version} (built for {v.toolchain})"
      logInfo s!"{dep.prettyName}: using version {v.version} ({v.tag} at {(v.rev.take 10).copy})"
      let mat ← materializeGit dep.prettyName relPkgDir pkg.repo "" (some v.rev) v.subDir?
      let head ← GitRepo.getHeadRevision ⟨wsDir / relPkgDir⟩
      unless head == v.rev do
        error s!"{dep.prettyName}: checked out {head}, but the package index \
          lists {v.rev} for version {v.version}"
      let buildUrl? := v.buildUrl? Lean.versionString
      if buildUrl?.isSome then
        logVerbose s!"{dep.prettyName}: the package index lists a prebuilt build for \
          Lean {Lean.versionString} on {Index.platform}"
      return {mat with manifestEntry := {mat.manifestEntry with
        version? := some v.version.toString, index? := some url, buildUrl?}}
  materializeGit name relPkgDir gitUrl remoteUrl inputRev? subDir? : LoggerIO MaterializedDep := do
    let gitDir := wsDir / relPkgDir
    let repo := GitRepo.mk gitDir
    let gitUrl := lakeEnv.pkgUrlMap.find? dep.name |>.getD gitUrl
    materializeGitRepo name repo gitUrl inputRev? lakeEnv.gitMirrorDir? lakeEnv.offline
    let rev ← repo.getHeadRevision
    let relPkgDir := if let some subDir := subDir? then relPkgDir / subDir else relPkgDir
    let mat ← mkDep name relPkgDir remoteUrl <| .git gitUrl rev inputRev? subDir?
    -- lake-plus: a Git dependency at the commit of a version in the package index (same
    -- repository) uses that version's prebuilt build, like a dependency from the index
    if let some buildUrl ← Index.buildForCommit? lakeEnv dep.prettyName gitUrl rev Lean.versionString then
      logVerbose s!"{name}: the package index lists a prebuilt build of this commit"
      return {mat with manifestEntry := {mat.manifestEntry with buildUrl? := some buildUrl}}
    return mat
  @[inline] mkDep name relPkgDir remoteUrl src : LoggerIO MaterializedDep := do
    let pkgDir := wsDir / relPkgDir
    let some pkgDir ← resolvePath? pkgDir
      | error s!"{name}: package directory not found: {pkgDir}"
    return {
      pkgDir, relPkgDir, remoteUrl,
      manifest? :=  ← Manifest.load (pkgDir / defaultManifestFile) |>.toBaseIO
      manifestEntry := {name := dep.name, scope := dep.scope, inherited, src}
    }

/--
Materializes a manifest package entry, cloning and/or checking it out as necessary.
-/
public def PackageEntry.materialize
  (manifestEntry : PackageEntry)
  (lakeEnv : Env) (wsDir relPkgsDir : FilePath)
: LoggerIO MaterializedDep := do
  match manifestEntry.src with
  | .path (dir := relSrc) (copy := copy) .. =>
    let relPath ← mkPath wsDir relPkgsDir relSrc manifestEntry.dirName copy (update := false)
    mkDep relPath ""
  | .git (url := url) (rev := rev) (subDir? := subDir?) .. =>
    let relGitDir := relPkgsDir / manifestEntry.dirName
    let repo := GitRepo.mk (wsDir / relGitDir)
    let url := lakeEnv.pkgUrlMap.getD manifestEntry.name url
    materializeGitRepo manifestEntry.prettyName repo url rev lakeEnv.gitMirrorDir? lakeEnv.offline
    let relPkgDir := match subDir? with | .some subDir => relGitDir / subDir | .none => relGitDir
    mkDep relPkgDir (Git.filterUrl? url |>.getD "")
where
  @[inline] mkDep relPkgDir remoteUrl : LoggerIO MaterializedDep := do
    let pkgDir := wsDir / relPkgDir
    let some pkgDir ← resolvePath? pkgDir
      | error s!"{manifestEntry.prettyName}: package directory not found: {pkgDir}"
    let manifest? ← id do
      if let some manifestFile := manifestEntry.manifestFile? then
        Manifest.load (pkgDir / manifestFile) |>.toBaseIO
      else
        return .error (.noFileOrDirectory "" 0 "")
    return {pkgDir, relPkgDir, remoteUrl, manifest?, manifestEntry}
