/-
Copyright (c) 2022 Mac Malone. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Mac Malone, Gabriel Ebner
-/
module

prelude
public import Lake.Config.Workspace
public import Lake.Load.Manifest
import Lake.Util.IO
import Lake.Util.Lock
import Lake.Util.StoreInsts
import Lake.Config.Monad
import Lake.Load.Materialize
import Lake.Load.Solve
import Lake.Load.Lean.Eval
import Lake.Load.Package
import Lake.CLI.CacheGc
import Init.Data.Vector.Lemmas
import Init.Data.Range.Polymorphic.Iterators
import Init.Data.Range.Polymorphic.Lemmas
import Init.TacticsExtra
import Lean.Runtime

open System Lean

/-! # Dependency Resolution

This module contains definitions for resolving the dependencies of a package.
-/

namespace Lake

/-- Returns the load configuration of a materialized dependency. -/
@[inline] def mkDepLoadConfig
  (ws : Workspace) (dep : MaterializedDep)
  (lakeOpts : NameMap String) (leanOpts : Options) (reconfigure : Bool)
: LoadConfig where
  lakeEnv := ws.lakeEnv
  wsDir := ws.dir
  pkgIdx := ws.packages.size
  pkgName := dep.name
  pkgDir := dep.pkgDir
  relPkgDir := dep.relPkgDir
  relConfigFile := dep.relConfigFile
  relManifestFile := dep.relManifestFile
  lakeOpts; leanOpts; reconfigure
  scope := dep.scope
  remoteUrl := dep.remoteUrl
  indexBuildUrl? := dep.manifestEntry.buildUrl?

def Workspace.addFacetDecls (decls : Array FacetDecl) (self : Workspace) : Workspace :=
  decls.foldl (·.addFacetConfig ·.config) self

theorem Workspace.packages_addFacetDecls :
  (addFacetDecls decls ws).packages = ws.packages
:= by
  simp only [addFacetDecls]
  apply Array.foldl_induction (fun _ (s : Workspace) => s.packages = ws.packages) rfl
  intro i s h
  simp only [packages_addFacetConfig, h]

/--
Loads the package configuration of a materialized dependency.
Adds the package and the facets defined within it to the `Workspace`.
-/
def Workspace.addDepPackage'
  (ws : Workspace) (dep : MaterializedDep)
  (lakeOpts : NameMap String) (leanOpts : Options) (reconfigure : Bool)
: LogIO {ws' : Workspace // ws'.packages.size = ws.packages.size + 1} := do
  let wsIdx := ws.packages.size
  let loadCfg := mkDepLoadConfig ws dep lakeOpts leanOpts reconfigure
  let ⟨loadCfg, h⟩ ← resolveConfigFile dep.prettyName loadCfg
  let fileCfg ← loadConfigFile loadCfg h
  let pkg := mkPackage loadCfg fileCfg wsIdx
  let ws := ws.addPackage' pkg wsIdx_mkPackage depIdxs_mkPackage |>.addFacetDecls fileCfg.facetDecls
  return ⟨ws, by simp [ws, packages_addFacetDecls, packages_addPackage']⟩


def Workspace.setDepIdxs
  (self : Workspace) (pkg : Package) (depIdxs : Array Nat)
  (h_wsIdx : pkg.wsIdx < self.packages.size) (h_depIdxs : ∀ i ∈ depIdxs, i < self.packages.size)
: Workspace :=
  let pkg := {pkg with depIdxs}
  {self with
    packages := self.packages.set pkg.wsIdx pkg h_wsIdx
    packageMap := self.packageMap.insert pkg.keyName pkg
    size_packages_pos := by simp [self.size_packages_pos]
    packages_wsIdx {i} := by
      intro hi
      rw [Array.size_set] at hi
      rw [self.packages.getElem_set]
      split
      · assumption
      · rw [self.packages_wsIdx]
    depIdxs_packages {p} p_mem {i} i_mem := by
      simp only [Array.size_set]
      cases Array.mem_or_eq_of_mem_set p_mem with
      | inl p_mem => exact self.depIdxs_packages p p_mem i i_mem
      | inr p_eq => apply h_depIdxs; simpa only [p_eq, pkg] using i_mem
  }

@[local simp] theorem Workspace.size_packages_setDepIdxs :
  (setDepIdxs ws pkg depIdxs h h').packages.size = ws.packages.size
:= by simp [setDepIdxs]

def Workspace.updateDepPkgs (self : Workspace) : Workspace :=
  let s : {pkgs : Vector Package self.packages.size //
    ∀ i, (h : i < pkgs.size) → pkgs[i].wsIdx = i ∧ ∀ j ∈ pkgs[i].depIdxs, j < pkgs.size} :=
    ⟨self.packages.toVector, fun i i_lt => ⟨self.packages_wsIdx i_lt,
      self.depIdxs_packages self.packages[i] (Array.getElem_mem ..)⟩⟩
  -- Set `depPkgs` in reverse order (starting from a leaf package).
  -- Since the workspace's packages are topologically sorted, no recursion is necessary.
  let ⟨pkgs, h⟩ := self.packages.size.foldRev (init := s) fun i i_lt ⟨pkgs, h⟩ =>
    let pkg := pkgs[i]'i_lt
    let depPkgs := pkg.depIdxs.attach.map fun ⟨j, j_mem⟩ =>
      pkgs[j]'(h i i_lt |>.2 j j_mem)
    let pkgs' := pkgs.set i {pkg with depPkgs}
    have h : ∀ j, (h : j < pkgs'.size) →
        pkgs'[j].wsIdx = j ∧ ∀ k ∈ pkgs'[j].depIdxs, k < pkgs'.size := by
      intro j j_lt
      simp only [Vector.getElem_set, Vector.size, pkgs', pkg]
      split
      · next i_eq => simpa [i_eq] using h j j_lt
      · exact h j j_lt
    ⟨pkgs', h⟩
  {self with
    packages := pkgs.toArray
    packageMap := pkgs.foldl (fun map pkg => map.insert pkg.keyName pkg) {}
    size_packages_pos := by simp [self.size_packages_pos]
    packages_wsIdx {i} i_lt := h i (pkgs.size_toArray.subst i_lt) |>.1
    depIdxs_packages p p_mem := by
      have ⟨i, i_lt, p_eq⟩ := Array.mem_iff_getElem.mp p_mem
      simpa [← p_eq] using h i (pkgs.size_toArray.subst i_lt) |>.2
  }

structure ResolveState (start : Nat) where
  ws : Workspace
  depIdxs : Array Nat
  lt_of_mem : ∀ i ∈ depIdxs, i < ws.packages.size
  start_le : start ≤ ws.packages.size

namespace ResolveState

@[inline] def init (ws : Workspace) (size : Nat) : ResolveState ws.packages.size :=
  {ws, depIdxs := Array.mkEmpty size, lt_of_mem := by simp, start_le := Nat.le_refl ..}

@[inline] def reuseDep (s : ResolveState n) (wsIdx : Fin s.ws.packages.size) : ResolveState n :=
  have lt_of_mem := by
    intro i i_mem
    cases Array.mem_push.mp i_mem with
    | inl i_mem => exact s.lt_of_mem i i_mem
    | inr i_eq => simp only [i_eq, wsIdx.isLt]
  {s with depIdxs := s.depIdxs.push wsIdx, lt_of_mem}

@[inline] def newDep
  (s : ResolveState n) (dep : MaterializedDep)
  (lakeOpts : NameMap String) (leanOpts : Options) (reconfigure : Bool)
: LogIO (ResolveState n) := do
  let {ws, depIdxs, lt_of_mem, start_le} := s
  let wsIdx := ws.packages.size
  let ⟨ws', h⟩ ← ws.addDepPackage' dep lakeOpts leanOpts reconfigure
  have lt_of_mem := by
    intro i i_mem
    cases Array.mem_push.mp i_mem with
    | inl i_mem => exact h ▸ Nat.lt_add_one_of_lt (lt_of_mem i i_mem)
    | inr i_eq => simp only [wsIdx, i_eq, h, Nat.lt_add_one]
  have start_le := Nat.le_trans start_le <| h ▸ Nat.le_add_right ..
  return ⟨ws', depIdxs.push wsIdx, lt_of_mem, start_le⟩

end ResolveState

@[inline] unsafe def guardBySizeImpl [Pure m] [MonadError m] (as : Array α) : m (PLift (as.size ≤ Lean.maxSmallNat)) :=
  pure ⟨lcProof⟩

/--
Returns a proof that the size of an `Array` is at most `Lean.maxSmallNat`.

This is modelled to fail via `MonadError` if this property does not hold. However, when compiled,
this is implemented by a no-op, because this is a fixed property of the Lean runtime.

This function can be used to prove that Array-bounded recursion terminates.
-/
@[implemented_by guardBySizeImpl]
def guardBySize! [Pure m] [MonadError m] (as : Array α) : m (PLift (as.size ≤ Lean.maxSmallNat)) :=
  if h : as.size ≤ Lean.maxSmallNat then pure ⟨h⟩ else error "Array-bounded termination"

/--
Adds the package's dependencies to the workspace and then recursively vists
each package in the dependency graph starting from `next`. Each dependency missing
from the workspace is added to the workspace using the `resolve` function.

Recursion occurs breadth-first. Each direct dependency of a package is
resolved in reverse order before recursing to the dependencies' dependencies.

See `Workspace.updateAndMaterializeCore` for more details.
-/
@[inline] def Workspace.resolveDepsCore
  [Monad m] [MonadError m] [MonadLiftT LogIO m] (ws : Workspace)
  (resolve : Package → Dependency → Workspace → m MaterializedDep)
  (root : Nat) (root_lt : root < ws.packages.size)
  (next := ws.packages.size) (next_lt : root < next)
  (leanOpts : Options := {}) (reconfigure := true)
: m Workspace := do
  (·.updateDepPkgs) <$> go ws root root_lt next next_lt
where
  @[specialize] go
    (ws : Workspace) (i : Nat) (i_lt : i < ws.packages.size) (next : Nat) (lt_next : i < next)
  : m Workspace := do
    let start := ws.packages.size
    let pkg : Package := ws.packages[i]
    have lt_start : pkg.wsIdx < start := ws.packages_wsIdx _ ▸ i_lt
    -- Materialize and load the missing direct dependencies of `pkg`
    let s := ResolveState.init ws pkg.depConfigs.size
    let ⟨ws, depIdxs, lt_of_mem, start_le⟩ ← pkg.depConfigs.foldrM (m := m) (init := s) fun dep s => do
      if let some wsIdx := s.ws.packages.findFinIdx? (·.baseName == dep.name) then
        return s.reuseDep wsIdx -- already handled in another branch
      if pkg.baseName = dep.name then
        error s!"{pkg.prettyName}: package requires itself (or a package with the same name)"
      let matDep ← resolve pkg dep s.ws
      s.newDep matDep dep.opts leanOpts reconfigure
    let ws := ws.setDepIdxs pkg depIdxs (Nat.lt_of_lt_of_le lt_start start_le) lt_of_mem
    have start_le : start ≤ ws.packages.size := Nat.le_trans start_le (by simp [ws])
    -- Recursively load the dependencies' dependencies
    if next_lt : next < ws.packages.size then
      let ⟨le_maxSmallNat⟩ ← guardBySize! ws.packages
      go ws next next_lt (next+1) (Nat.lt_add_one next)
    else
      return ws
  termination_by Lean.maxSmallNat - i
  decreasing_by
    refine Nat.sub_lt_sub_left ?_ lt_next
    exact Nat.lt_of_lt_of_le i_lt (Nat.le_trans start_le le_maxSmallNat)

/--
Adds monad state used to update the manifest.
It equips the monad with a map of locked dependencies.
-/
abbrev UpdateT := StateT (NameMap PackageEntry)

@[inline] nonrec def UpdateT.run (x : UpdateT m α) (init : NameMap PackageEntry := {}) : m (α × NameMap PackageEntry) :=
  x.run init

/--
Validates selective-update names and reuses manifest versions of root packages
that should not be updated. Also moves the packages directory if its location
has changed.

If `toUpdate` is non-empty, each name must be a current root dependency or a
package already present in the workspace manifest (matching is case-sensitive).
Accepting manifest packages preserves `lake update <pkg>` after its `require`
is removed, allowing the package to be removed from the manifest. Unknown names
produce an error before materialization.
-/
def reuseManifest
  (ws : Workspace) (toUpdate : NameSet)
: UpdateT LoggerIO PUnit := do
  let rootName := ws.root.prettyName
  let validateNames (entries : Array PackageEntry) : UpdateT LoggerIO PUnit := do
    unless toUpdate.isEmpty do
      let mut known : NameSet :=
        ws.root.depConfigs.foldl (fun s d => s.insert d.name) {}
      for entry in entries do
        known := known.insert entry.name
      for name in toUpdate do
        unless known.contains name do
          error s!"unknown package `{name.toString (escape := false)}`"
  match (← Manifest.load ws.manifestFile |>.toBaseIO) with
  | .ok manifest =>
    validateNames manifest.packages
    -- Reuse manifest versions
    unless toUpdate.isEmpty do
      manifest.packages.forM fun entry => do
        unless entry.inherited || toUpdate.contains entry.name do
          store entry.name entry
    -- Move packages directory
    if let some oldRelPkgsDir := manifest.packagesDir? then
      let oldPkgsDir := ws.dir / oldRelPkgsDir
      if oldRelPkgsDir.normalize != ws.relPkgsDir.normalize && (← oldPkgsDir.pathExists) then
        logInfo s!"workspace packages directory changed; \
          renaming '{oldPkgsDir}' to '{ws.pkgsDir}'"
        let doRename : IO Unit := do
          createParentDirs ws.pkgsDir
          IO.FS.rename oldPkgsDir ws.pkgsDir
        if let .error e ← doRename.toBaseIO then
          error s!"could not rename workspace packages directory: {e}"
  | .error (.noFileOrDirectory ..) =>
    validateNames #[]
    logInfo s!"{rootName}: no previous manifest, creating one from scratch"
  | .error e =>
    unless toUpdate.isEmpty do
      liftM (m := IO) <| throw e -- only ignore manifest on a bare `lake update`
    logWarning s!"{rootName}: ignoring previous manifest because it failed to load: {e}"

/-- Add a package dependency's manifest entries to the update state. -/
def addDependencyEntries (dep : MaterializedDep) : UpdateT LoggerIO PUnit := do
  match (← Manifest.load dep.manifestFile |>.toBaseIO) with
  | .ok manifest =>
    manifest.packages.forM fun entry => do
      unless (← getThe (NameMap PackageEntry)).contains entry.name do
        let entry := entry.setInherited.inDirectory dep.relPkgDir
        store entry.name entry
  | .error (.noFileOrDirectory ..) =>
    logWarning s!"{dep.prettyName}: ignoring missing manifest:\n  {dep.manifestFile}"
  | .error e =>
    logWarning s!"{dep.prettyName}: ignoring manifest because it failed to load: {e}"

/--
Solves the versions of the root package's requirements on the package index
(see `Lake.Solve`), keeping the versions the manifest locks for packages not being updated.
-/
def solveIndexDeps (ws : Workspace) : UpdateT LoggerIO Solve.Solution := do
  let some url := ws.lakeEnv.indexUrl? | return {}
  let source := ws.root.prettyName
  let roots : Array Solve.Req := ws.root.depConfigs.filterMap fun dep =>
    if dep.src?.isSome || !dep.scope.isEmpty then none else
    match dep.version with
    | .git _ => none
    | .ver r => some {name := dep.prettyName, range? := some r, source}
    | _ => some {name := dep.prettyName, source}
  if roots.isEmpty then return {}
  let index ← Index.update ws.lakeEnv url
  let mut fixed : Std.HashMap String Index.Version := {}
  for (_, entry) in (← get) do
    let (some ver, some entryIndex) := (entry.version?, entry.index?) | continue
    unless entryIndex == url do continue
    let some pkg ← Index.readPackage? index entry.prettyName | continue
    if let some v := pkg.versions.find? (·.version.toString == ver) then
      fixed := fixed.insert entry.prettyName v
  match ← Solve.solve (Index.readPackage? index) Lean.versionString roots fixed with
  | .ok sol => return sol
  | .error c => error c.explain

/-- Materialize a single dependency, updating it if desired. -/
def updateAndMaterializeDep
  (ws : Workspace) (pkg : Package) (dep : Dependency) (solution : Solve.Solution := {})
: UpdateT LoggerIO MaterializedDep := do
  if let some entry ← fetch? dep.name then
    let matDep ← entry.materialize ws.lakeEnv ws.dir ws.relPkgsDir
    -- lake-plus: an entry from a dependency's manifest at the commit of a version in
    -- the package index uses that version's prebuilt build (e.g., Batteries for Aesop)
    if matDep.manifestEntry.buildUrl?.isNone then
      if let .git url rev .. := matDep.manifestEntry.src then
        if let some buildUrl ← Index.buildForCommit? ws.lakeEnv dep.prettyName url rev
            Lean.versionString then
          let entry := {matDep.manifestEntry with buildUrl? := some buildUrl}
          store matDep.name entry
          return {matDep with manifestEntry := entry}
    return matDep
  else
    let inherited := !pkg.isRoot
    /-
    NOTE: A path dependency inherited from another dependency's manifest
    will always be of the form a `./<relPath>` (i.e., be relative to its
    workspace).  Thus, when relativized to this workspace, it will have the
    path  `<relPkgDir>/./<relPath>`. However, if defining dependency lacks
    a manifest, it will instead be locked as `<relPkgDir>/<relPath>`.
    Adding a `.` here eliminates this difference.
    -/
    let relPkgDir := if pkg.relDir == "." then pkg.relDir else pkg.relDir / "."
    let matDep ← dep.materialize inherited ws.lakeEnv ws.dir ws.relPkgsDir relPkgDir
      (solution.get? dep.prettyName)
    store matDep.name matDep.manifestEntry
    return matDep

/--
Exit code returned if Lake needs a manual restart.
Used, for instance, if the toolchain is updated and no Elan is detected.
-/
def restartCode : ExitCode := 4

/-- The workspace's `lake update` lock file. -/
def Workspace.updateLockFile (ws : Workspace) : FilePath :=
  ws.lakeDir / "update.lock"

/-- Set for a Lake restarted by an update that already holds the update lock. -/
def updateLockedVar : String := "LAKE_UPDATE_LOCKED"

/-- Releases the update lock (if this process holds it) and exits. -/
def exitUpdate (ws : Workspace) (code : UInt8) : IO α := do
  if (← IO.getEnv updateLockedVar).isNone then
    removeFileIfExists ws.updateLockFile
  IO.Process.exit code

/-- The toolchain information of a package. -/
structure ToolchainCandidate where
  /-- The name of the package which provided the toolchain candidate. -/
  src : Name
  /-- The version of the toolchain candidate. -/
  ver : ToolchainVer
  /-- Whether the candidate toolchain been fixed to particular version. -/
  fixed : Bool := false

structure ToolchainState where
  /-- The name of depedency which provided the current candidate toolchain. -/
  src : Name
  /-- The current candidate toolchain version (if any). -/
  tc? : Option ToolchainVer
  /-- Incompatible candidate toolchains (if any). -/
  clashes : Array ToolchainCandidate
  /--
  Whether the candidate toolchain been fixed to particular version.
  If `false`, the search will update the toolchain further where possible.
  -/
  fixed : Bool

@[inline] def ToolchainState.replace
  (src : Name) (tc? : Option ToolchainVer) (fixed : Bool) (self : ToolchainState)
: ToolchainState := {self with src, tc?, fixed}

@[inline] def ToolchainState.addClash
  (src : Name) (ver : ToolchainVer) (fixed : Bool) (self : ToolchainState)
: ToolchainState := {self with clashes := self.clashes.push {src, ver, fixed}}

/--
Update the workspace's `lean-toolchain` if necessary.

Compares the root's toolchain with that of its direct dependencies to find the
best match. If none can be found, issue warning and return normally. If an
update is found
-/
def Workspace.updateToolchain
  (ws : Workspace) (rootDeps : Array MaterializedDep)
: LoggerIO PUnit := do
  let rootToolchainFile := ws.root.dir / toolchainFileName
  let rootTc? ← ToolchainVer.ofDir? ws.dir
  let s : ToolchainState := ⟨ws.root.baseName, rootTc?, #[], ws.root.fixedToolchain⟩
  let ⟨src, tc?, tcs, fixed⟩ ← rootDeps.foldlM (init := s) fun s dep => do
    let depTc? ← ToolchainVer.ofDir? (ws.dir / dep.relPkgDir)
    let some depTc := depTc?
      | return s
    let some tc := s.tc?
      | return s.replace dep.name depTc? dep.fixedToolchain
    if dep.fixedToolchain then
      if s.fixed then
        if tc = depTc then
          return s
        else
          return s.addClash dep.name depTc dep.fixedToolchain -- true
      else
        if tc ≤ depTc then
          return s.replace dep.name depTc dep.fixedToolchain -- true
        else
          return s.addClash dep.name depTc dep.fixedToolchain -- true
    else
      if depTc ≤ tc then
        return s
      else if !s.fixed && tc < depTc then
        return s.replace dep.name depTc dep.fixedToolchain -- false
      else
        return s.addClash dep.name depTc dep.fixedToolchain -- false
  if 0 < tcs.size then
    let s := "toolchain not updated; multiple toolchain candidates:"
    let addEntry s tc src fixed :=
      let fixed := if fixed then " (fixed toolchain)" else ""
      s!"{s}\n  {tc}\n    from {src}{fixed}"
    let s := if let some tc := tc? then addEntry s tc src fixed else s
    let s := tcs.foldl (init := s) fun s ⟨src, tc, fixed⟩ => addEntry s tc src fixed
    logWarning s
  else if let some tc := tc? then
    if rootTc?.any (· == tc) then
      logInfo "toolchain not updated; already up-to-date"
      return
    logInfo s!"updating toolchain to '{tc}'"
    IO.FS.writeFile rootToolchainFile tc.toString
    let some lakeArgs := ws.lakeArgs?
      | logInfo s!"cannot auto-restart; you will need to manually restart Lake"
        exitUpdate ws restartCode.toUInt8
    let some elanInstall := ws.lakeEnv.elan?
      | logInfo s!"no Elan detected; you will need to manually restart Lake"
        exitUpdate ws restartCode.toUInt8
    logInfo s!"restarting Lake via Elan"
    let child ← IO.Process.spawn {
      cmd := elanInstall.elan.toString
      args := #["run", "--install", tc.toString, "lake"] ++ lakeArgs
      -- The restarted Lake runs within this update, which holds the update lock.
      env := ws.lakeEnv.noToolchainVars.push (updateLockedVar, some "1")
    }
    exitUpdate ws (← child.wait).toUInt8
  else
    logInfo s!"toolchain not updated; no toolchain information found"

/--
Updates the workspace, materializing and reconfiguring dependencies.

Dependencies are updated to latest specific revision matching that in `require`
(e.g., if the `require` is `@master`, update to latest commit on master) or
removed if the `require` is removed.
If `toUpdate` is empty, all direct dependencies of the workspace's root will be
updated and/or removed. Otherwise, only those specified will be updated.

If `updateToolchain := true`, the workspace's toolchain is also updated to the
latest toolchain compatible with the root and its direct dependencies.
If there are multiple incomparable toolchain versions across them,
a warning will be issued and no update performed.
If an update is performed, Lake will automatically restart the update on the new
toolchain (via `elan`). If `elan` is missing, it will instead request a manual
restart from the user and exit immediately with `restartCode`.

**Dependency Traversal Order**

All dependencies of a package are visited in reverse order before recursing
to the dependencies' dependencies. For example, given the dependency graph:

```
R
|- A
|- B
 |- X
 |- Y
|- C
```

Lake follows the order `R`, `C`, `B`, `A`, `Y`, `X`.

The reason for this is two-fold:
1. Like targets, later requires should shadow earlier definitions.
2. Requires written by a user should take priority over those inherited
from dependencies.

Were Lake to use a depth-first traversal, for example, Lake would follow
the order `R`, `A`, `B`, `X`, `Y`, `C`. If `X` and `C` are both the package
`foo`, Lake would use the configuration of `foo` found in `B` rather than in
the root `R`, which would likely confuse the user.
-/
def Workspace.updateAndMaterializeCore
  (ws : Workspace)
  (toUpdate : NameSet := {}) (leanOpts : Options := {})
  (updateToolchain := true)
: LoggerIO (Workspace × NameMap PackageEntry) := UpdateT.run do
  reuseManifest ws toUpdate
  let solution ← solveIndexDeps ws
  let numDeps := ws.root.depConfigs.size
  -- Update and materialize the top-level dependenciess
  let deps : Vector _ numDeps := Vector.mk ws.root.depConfigs.reverse (by simp [numDeps])
  let matDeps ← deps.mapM fun dep => do
    logVerbose s!"{ws.root.prettyName}: updating '{dep.name}' with {toJson dep.opts}"
    updateAndMaterializeDep ws ws.root dep solution
  -- Update the toolchain based on the top-level dependenciess
  if updateToolchain then
    ws.updateToolchain matDeps.toArray
  -- Load the top-level dependenciess
  let start := ws.packages.size
  let ⟨ws, start_le⟩ ← id do
    let mut ws' : {ws : Workspace // start ≤ ws.packages.size} := ⟨ws, Nat.le_refl _⟩
    for h : i in 0...<numDeps do
      let matDep := matDeps[i]
      addDependencyEntries matDep
      let lakeOpts := deps[i].opts
      let ⟨ws, h⟩ ← ws'.val.addDepPackage' matDep lakeOpts leanOpts true
      ws' := ⟨ws, Nat.le_trans ws'.property <| by simp [h]⟩
    return ws'
  let stop := ws.packages.size
  let ws := ws.setDepIdxs ws.root (start...<stop).toArray ws.wsIdx_root_lt <| by
    simp [Std.Rco.mem_toArray_iff_mem, Std.Rco.mem_iff, stop]
  if start_ne : start ≠ stop then
    -- Resolve the top-level dependencies' dependencies'
    have start_lt : start < ws.packages.size := by
      simpa [ws] using Nat.lt_of_le_of_ne start_le start_ne
    ws.resolveDepsCore (updateAndAddDep solution)
      start start_lt (start+1) (Nat.lt_add_one start)
      (leanOpts := leanOpts) (reconfigure := true)
  else
    return ws.updateDepPkgs
where
  @[inline] updateAndAddDep solution pkg dep ws := do
    let matDep ← updateAndMaterializeDep ws pkg dep solution
    addDependencyEntries matDep
    return matDep

/-- Write package entries to the workspace manifest. -/
def Workspace.writeManifest
  (ws : Workspace) (entries : NameMap PackageEntry)
: IO PUnit := do
  let manifestEntries := ws.packages.foldl (init := #[]) fun arr pkg =>
    match entries.find? pkg.baseName with
    | some entry => arr.push <|
      entry.setManifestFile pkg.relManifestFile |>.setConfigFile pkg.relConfigFile
    | none => arr -- should only be the case for the root
  let manifest : Manifest := {
    name := ws.root.baseName
    fixedToolchain := ws.root.fixedToolchain
    lakeDir := ws.relLakeDir
    packagesDir? := ws.relPkgsDir
    packages := manifestEntries
  }
  manifest.save ws.manifestFile

/-! ## Transactional Update -/

/--
The files a {lit}`lake update` may change, recorded before it starts
so that a failed update can be rolled back.
-/
structure UpdateSnapshot where
  /-- Contents of the manifest (if it existed). -/
  manifest? : Option ByteArray
  /-- Contents of the root's `lean-toolchain` (if it existed). -/
  toolchain? : Option ByteArray
  /-- Directories that existed in the packages directory. -/
  pkgDirs : Array FilePath
  /-- Checked-out revisions of the Git repositories among {lean}`pkgDirs`. -/
  heads : Array (GitRepo × GitRev)

def readBinFile? (path : FilePath) : IO (Option ByteArray) := do
  try some <$> IO.FS.readBinFile path catch
    | .noFileOrDirectory .. => pure none
    | e => throw e

def readDirs (dir : FilePath) : IO (Array FilePath) := do
  let ents ← try dir.readDir catch
    | .noFileOrDirectory .. => pure #[]
    | e => throw e
  ents.filterMapM fun ent => do
    return if (← ent.path.isDir) then some ent.path else none

def UpdateSnapshot.take (ws : Workspace) : IO UpdateSnapshot := do
  let pkgDirs ← readDirs ws.pkgsDir
  let heads ← pkgDirs.filterMapM fun (dir : FilePath) => do
    let repo : GitRepo := ⟨dir⟩
    unless (← repo.gitExists) do return none
    return (repo, ·) <$> (← repo.getHeadRevision?)
  return {
    manifest? := ← readBinFile? ws.manifestFile
    toolchain? := ← readBinFile? (ws.root.dir / toolchainFileName)
    pkgDirs, heads
  }

/-- Puts the workspace back into the state recorded by {lean}`snap`. -/
def UpdateSnapshot.restore (snap : UpdateSnapshot) (ws : Workspace) : LoggerIO PUnit := do
  let step (what : String) (act : LoggerIO PUnit) : LoggerIO PUnit :=
    try act catch _ => logWarning s!"rollback: failed to restore {what}"
  for dir in (← readDirs ws.pkgsDir) do
    unless snap.pkgDirs.contains dir do
      step s!"'{dir}'" do
        logInfo s!"rollback: removing '{dir}'"
        removeDirAllIfExists dir
  for (repo, head) in snap.heads do
    if (← repo.getHeadRevision?) != some head then
      step s!"'{repo}'" do
        logInfo s!"rollback: {repo}: checking out revision '{head}'"
        repo.checkoutDetach head
        repo.clean
  let restoreFile (path : FilePath) : Option ByteArray → LoggerIO PUnit
    | some content => step s!"'{path}'" (writeBinFileAtomic path content)
    | none => step s!"'{path}'" (removeFileIfExists path)
  restoreFile ws.manifestFile snap.manifest?
  restoreFile (ws.root.dir / toolchainFileName) snap.toolchain?

/-- Run a package's `post_update` hooks. -/
def Package.runPostUpdateHooks (pkg : Package) : LakeT LoggerIO PUnit := do
  unless pkg.postUpdateHooks.isEmpty do
  logInfo s!"{pkg.prettyName}: running post-update hooks"
  pkg.postUpdateHooks.forM fun hook => hook.get.fn pkg

/--
Warns about packages that require a version range of a dependency that the
version chosen from the package index (by whichever package was resolved first,
usually the root) does not satisfy. Lake uses one version of each package.
-/
def warnVersionConflicts (ws : Workspace) (entries : NameMap PackageEntry) : LogIO PUnit := do
  for pkg in ws.packages do
    for dep in pkg.depConfigs do
      let .ver range := dep.version | continue
      let some entry := entries.find? dep.name | continue
      let some ver := entry.version? | continue
      let .ok v := StdVer.parse ver | continue
      unless range.test v do
        logWarning s!"{pkg.prettyName}: requires {dep.prettyName} `{range}`, \
          but version {ver} is used (Lake uses one version of each package)"

/--
Updates the workspace, writes the new Lake manifest, and runs package
post-update hooks.

See `reuseManifest` for selective-update name validation and
`Workspace.updateAndMaterializeCore` for details on the update process.
-/
public def Workspace.updateAndMaterialize
  (ws : Workspace)
  (toUpdate : NameSet := {}) (leanOpts : Options := {})
  (updateToolchain := true)
: LoggerIO Workspace := do
  withUpdateLock do
  let snap ← UpdateSnapshot.take ws
  let ws ← try
      let (ws, entries) ← ws.updateAndMaterializeCore toUpdate leanOpts updateToolchain
      warnVersionConflicts ws entries
      ws.writeManifest entries
      pure ws
    catch e =>
      logWarning "update failed; restoring the manifest, toolchain, and dependencies \
        to their state before the update"
      snap.restore ws
      throw e
  -- lake-plus: hooks may unpack builds (Mathlib's runs `cache get`); store them once
  let start? ← CacheGc.newCopiesStart? ws
  ws.runLakeT do ws.packages.forM (·.runPostUpdateHooks)
  CacheGc.linkNewCopiesIn ws start?
  return ws
where
  withUpdateLock (act : LoggerIO Workspace) : LoggerIO Workspace := do
    if (← IO.getEnv updateLockedVar).isSome then
      ws.lakeEnv.withGcShared act
    else
      withLockFile ws.updateLockFile (ws.lakeEnv.withGcShared act) (what := "lake update")

/--
Check whether entries in the manifest are up-to-date,
reporting warnings and/or errors as appropriate.
-/
def validateManifest
  (pkgEntries : NameMap PackageEntry) (deps : Array Dependency)
: LoggerIO PUnit := do
  deps.forM fun dep => do
    let warnOutOfDate (what : String) :=
      logWarning <|
        s!"manifest out of date: {what} of dependency '{dep.name}' changed; \
        use `lake update {dep.name}` to update it"
    let some entry := pkgEntries.find? dep.name | return
    let some src := dep.src? | do
      -- resolved from the package index: the locked version must still be in range
      if let (.ver range, some ver) := (dep.version, entry.version?) then
        if let .ok ver := StdVer.parse ver then
          unless range.test ver do warnOutOfDate "version range"
    match src, entry.src with
    | .git (url := url) (rev := rev) .., .git (url := url') (inputRev? := rev')  .. =>
      if url ≠ url' then warnOutOfDate "git url"
      if rev ≠ rev' then warnOutOfDate "git revision"
    | .path .., .path .. => pure ()
    | _, _ => warnOutOfDate "source kind (git/path)"

/--
Resolving a workspace's dependencies using a manifest,
downloading and/or updating them as necessary.
-/
public def Workspace.materializeDeps
  (ws : Workspace) (manifest : Manifest)
  (leanOpts : Options := {}) (reconfigure := false)
  (overrides : Array PackageEntry := #[])
: LoggerIO Workspace := ws.lakeEnv.withGcShared do
  -- Load locked dependencies
  if !manifest.packages.isEmpty && manifest.packagesDir? != some (mkRelPathString ws.relPkgsDir) then
    logWarning <|
      "manifest out of date: packages directory changed; \
      use `lake update` to rebuild the manifest \
      (warning: this will update ALL workspace dependencies)"
  let relPkgsDir := manifest.packagesDir?.getD ws.relPkgsDir
  let mut pkgEntries := mkNameMap PackageEntry
  pkgEntries := manifest.packages.foldl (init := pkgEntries) fun map entry =>
    map.insert entry.name entry
  validateManifest pkgEntries ws.root.depConfigs
  let wsOverrides ← Manifest.tryLoadEntries ws.packageOverridesFile
  pkgEntries := wsOverrides.foldl (init := pkgEntries) fun map entry =>
    map.insert entry.name entry
  pkgEntries := overrides.foldl (init := pkgEntries) fun map entry =>
    map.insert entry.name entry
  if pkgEntries.isEmpty && !ws.root.depConfigs.isEmpty then
    error "missing manifest; use `lake update` to generate one"
  -- Materialize all dependencies
  let materialize pkg dep ws := do
    if let some entry := pkgEntries.find? dep.name then
      entry.materialize ws.lakeEnv ws.dir relPkgsDir
    else
      if pkg.isRoot then
        error <|
          s!"dependency '{dep.name}' not in manifest; \
          use `lake update {dep.name}` to add it"
      else
        error <|
          s!"dependency '{dep.name}' of '{pkg.prettyName}' not in manifest; \
          this suggests that the manifest is corrupt; \
          use `lake update` to generate a new, complete file \
          (warning: this will update ALL workspace dependencies)"
  ws.resolveDepsCore materialize
    ws.root.wsIdx ws.wsIdx_root_lt ws.packages.size ws.wsIdx_root_lt
    leanOpts reconfigure
