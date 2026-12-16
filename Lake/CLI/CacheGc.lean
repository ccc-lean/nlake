/-
Copyright (c) 2026 ccc-lean. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Config.Env
public import Lake.Util.Log
import Lake.Util.Git
import Lake.Util.GitMirror
import Lake.Util.IO
import Lake.Util.Proc
import Lake.Load.Manifest
import Lake.Load.Registry
import Lake.Config.Defaults
import Std.Data.HashSet
import Init.Data.String.Basic
import Init.Data.String.TakeDrop
import Init.Data.String.Search

/-! # `lake cache du` and `lake cache gc`

Space reporting and garbage collection for Lake's shared caches:
the artifact cache, the Git mirrors, and the workspace registry.

Sizes come from `du`, run once over all paths so that hard-linked files
(the artifact cache hard-links artifacts into workspaces) count once,
in the first place listed. Old, unreferenced artifacts are found with `find`.
-/

open System Lean
namespace Lake.CacheGc

/-- Formats a size in KiB. -/
def fmtKB (kb : Nat) : String :=
  if kb < 1024 then s!"{kb} KB"
  else
    let tenths := kb * 10 / 1024
    if tenths < 10240 then s!"{tenths / 10}.{tenths % 10} MB"
    else
      let tenths := kb * 10 / (1024 * 1024)
      s!"{tenths / 10}.{tenths % 10} GB"

/-- Sizes (KiB) of `paths` from one `du -sk` run; missing paths are left out. -/
def duKB (paths : Array FilePath) : LogIO (Array (FilePath × Nat)) := do
  let paths ← paths.filterM (·.pathExists)
  if paths.isEmpty then return #[]
  let out ← captureProc {cmd := "du", args := #["-sk"] ++ paths.map (·.toString)}
  return out.split '\n' |>.toStringArray |>.filterMap fun line =>
    match line.split '\t' |>.toStringList with
    | kb :: path :: _ => kb.trimAscii.copy.toNat?.map (FilePath.mk path, ·)
    | _ => none

def lookupKB (sizes : Array (FilePath × Nat)) (path : FilePath) : Nat :=
  sizes.find? (·.1 == path) |>.map (·.2) |>.getD 0

/-- Subdirectories of `dir` (empty if missing). -/
def subdirs (dir : FilePath) : IO (Array FilePath) := do
  let ents ← try dir.readDir catch
    | .noFileOrDirectory .. => pure #[]
    | e => throw e
  let dirs ← ents.filterMapM fun ent => do
    return if (← ent.path.isDir) then some ent.path else none
  return dirs.qsort (·.toString < ·.toString)

/-- The registered workspaces, split into live and gone. -/
def workspaces (env : Env) : IO (Array FilePath × Array (FilePath × FilePath)) := do
  let some dir := env.registryDir? | return (#[], #[])
  let mut live := #[]
  let mut gone := #[]
  for (file, ws) in ← Registry.list dir do
    if ← Registry.isLive ws then live := live.push ws else gone := gone.push (file, ws)
  return (live.qsort (·.toString < ·.toString), gone)

/-- The `lake cache du` command. -/
public def du (env : Env) : LoggerIO PUnit := do
  let (live, gone) ← workspaces env
  let cacheDir? := env.lakeCache?.map (·.dir)
  let mirrorRoot? := env.gitMirrorDir?
  let mirrors ← match mirrorRoot? with
    | some root => subdirs root
    | none => pure #[]
  let paths := (cacheDir?.toArray) ++ mirrors ++ live.map (· / ".lake")
  let sizes ← duKB paths
  let mut total := 0
  if let some dir := cacheDir? then
    let kb := lookupKB sizes dir
    total := total + kb
    IO.println s!"artifact cache   {fmtKB kb}\t{dir}"
  if let some root := mirrorRoot? then
    let kb := mirrors.foldl (· + lookupKB sizes ·) 0
    total := total + kb
    IO.println s!"git mirrors      {fmtKB kb}\t{root}"
    for m in mirrors do
      IO.println s!"  {fmtKB (lookupKB sizes m)}\t{m.fileName.getD m.toString}"
  IO.println s!"workspaces ({live.size}; .lake, not counting shared artifacts)"
  for ws in live do
    let kb := lookupKB sizes (ws / ".lake")
    total := total + kb
    IO.println s!"  {fmtKB kb}\t{ws}"
  for (_, ws) in gone do
    IO.println s!"  (gone)\t{ws}"
  IO.println s!"total            {fmtKB total}"
  if env.registryDir?.isNone then
    IO.println "(workspace registry disabled: LAKE_REGISTRY_DIR is empty)"

/-! ## Garbage collection -/

/-- Mirror commits that live workspaces still use: `(mirror directory name, commit)`. -/
def mirrorRefs (env : Env) (root : FilePath) (live : Array FilePath) :
    IO (Std.HashSet (String × String)) := do
  let mut used : Std.HashSet (String × String) := {}
  for ws in live do
    -- revisions locked in the manifest
    let manifest? := (← (Manifest.load (ws / defaultManifestFile)).toBaseIO).toOption
    if let some manifest := manifest? then
      for entry in manifest.packages do
        if let .git (url := url) (rev := rev) .. := entry.src then
          let url := env.pkgUrlMap.find? entry.name |>.getD url
          used := used.insert (GitMirror.dirName url, rev)
    let pkgsDir := ws / ((manifest?.bind (·.packagesDir?)).getD defaultPackagesDir)
    -- revisions checked out in the packages directory
    for pkg in ← subdirs pkgsDir do
      let alt := pkg / ".git" / "objects" / "info" / "alternates"
      let some text ← (some <$> IO.FS.readFile alt) <|> pure none | continue
      let repo : GitRepo := ⟨pkg⟩
      let some head ← repo.getHeadRevision? | continue
      for line in text.split '\n' |>.toStringArray do
        let objs := FilePath.mk line.trimAscii.copy
        if let some mirror := objs.parent then
          if mirror.parent.isSome then
            used := used.insert (mirror.fileName.getD "", head)
  return used

structure Report where
  artifacts : Nat := 0
  artifactKB : Nat := 0
  mappings : Nat := 0
  refs : Nat := 0
  mirrors : Nat := 0
  registry : Nat := 0

/-- Collects unused Git mirror refs and whole unused mirrors. -/
def gcMirrors (env : Env) (root : FilePath) (live : Array FilePath) (dryRun : Bool)
    (r : Report) : LoggerIO Report := do
  let used ← mirrorRefs env root live
  let mut r := r
  for mirror in ← subdirs root do
    let name := mirror.fileName.getD ""
    let repo : GitRepo := ⟨mirror⟩
    let out ← repo.captureGit #["for-each-ref", "--format=%(objectname) %(refname)", "refs/lake/"]
    let refs := out.split '\n' |>.toStringArray |>.filterMap fun line =>
      match line.split ' ' |>.toStringList with
      | [sha, ref] => some (sha, ref)
      | _ => none
    -- a rev ref holds the commit it resolved to; `^{}` peels annotated tags
    let mut stale := #[]
    for (sha, ref) in refs do
      let commit ← repo.findCommit? sha
      unless used.contains (name, commit.getD sha) do
        stale := stale.push ref
    if stale.size == refs.size then
      logInfo s!"{if dryRun then "would remove" else "removing"} unused mirror {name}"
      unless dryRun do removeDirAllIfExists mirror
      r := {r with mirrors := r.mirrors + 1}
    else if !stale.isEmpty then
      for ref in stale do
        logVerbose s!"{name}: {if dryRun then "would drop" else "dropping"} {ref}"
        unless dryRun do repo.execGit #["update-ref", "-d", ref]
      unless dryRun do repo.execGit #["gc", "--prune=now", "--quiet"]
      r := {r with refs := r.refs + stale.size}
  return r

/-- The hash part of an artifact file name (`<hash>.<ext>`). -/
def artifactHash (path : FilePath) : String :=
  let name := path.fileName.getD ""
  match name.split '.' |>.toStringList with
  | h :: _ => h
  | [] => name

/-- Words of a mapping file that may name an artifact hash. -/
def tokens (text : String) : Array String :=
  text.split (fun c => !c.isAlphanum) |>.toStringArray |>.filter (·.utf8ByteSize ≥ 8)

def findFiles (dir : FilePath) (args : Array String) : LogIO (Array FilePath) := do
  unless (← dir.isDir) do return #[]
  let out ← captureProc {cmd := "find", args := #[dir.toString, "-type", "f"] ++ args}
  return out.split '\n' |>.toStringArray |>.filter (!·.isEmpty) |>.map FilePath.mk

/--
Artifact hashes the build traces of live workspaces (and their packages) name.
A workspace may use an artifact straight from the cache, without a hard link.
-/
def traceRefs (live : Array FilePath) : LoggerIO (Std.HashSet String) := do
  let mut used : Std.HashSet String := {}
  for ws in live do
    for file in ← findFiles (ws / ".lake") #["-name", "*.trace"] do
      let text ← try IO.FS.readFile file catch _ => pure ""
      for t in tokens text do used := used.insert t
  return used

/--
Collects artifacts that no live workspace's build trace names, that no workspace
hard-links (link count 1), that are older than `days` days, and that no mapping
newer than `days` days names; then drops the mappings that name a removed artifact.
-/
def gcArtifacts (cacheDir : FilePath) (live : Array FilePath) (days : Nat) (dryRun : Bool)
    (r : Report) : LoggerIO Report := do
  let artDir := cacheDir / "artifacts"
  let outDir := cacheDir / "outputs"
  let age := if days == 0 then #[] else #["-mmin", s!"+{days * 1440}"]
  let candidates ← findFiles artDir (#["-links", "1"] ++ age)
  if candidates.isEmpty then return r
  let freshMaps ← if days == 0 then pure #[] else
    findFiles outDir #["-name", "*.json", "-mmin", s!"-{days * 1440}"]
  let mut keep ← traceRefs live
  for file in freshMaps do
    for t in tokens (← IO.FS.readFile file) do keep := keep.insert t
  let doomed := candidates.filter fun art => !keep.contains (artifactHash art)
  if doomed.isEmpty then return r
  let sizes ← duKB doomed
  let mut removed : Std.HashSet String := {}
  for art in doomed do
    removed := removed.insert (artifactHash art)
    logVerbose s!"{if dryRun then "would remove" else "removing"} {art}"
    unless dryRun do removeFileIfExists art
  let mut mappings := 0
  for file in ← findFiles outDir #["-name", "*.json"] do
    if (tokens (← IO.FS.readFile file)).any removed.contains then
      mappings := mappings + 1
      unless dryRun do removeFileIfExists file
  return {r with
    artifacts := r.artifacts + doomed.size
    artifactKB := r.artifactKB + sizes.foldl (· + ·.2) 0
    mappings := r.mappings + mappings}

/-- The `lake cache gc` command. -/
public def gc (env : Env) (days : Nat) (dryRun : Bool) : LoggerIO PUnit := do
  match env.gcLockFile? with
  | some lockFile =>
    withFlock lockFile (exclusive := true)
      "waiting for running Lake builds and updates to finish" (gcCore env days dryRun)
  | none => gcCore env days dryRun
where gcCore (env : Env) (days : Nat) (dryRun : Bool) : LoggerIO PUnit := do
  let (live, gone) ← workspaces env
  let mut r : Report := {}
  for (file, ws) in gone do
    logVerbose s!"{if dryRun then "would forget" else "forgetting"} workspace {ws}"
    unless dryRun do removeFileIfExists file
  r := {r with registry := gone.size}
  if let some root := env.gitMirrorDir? then
    if env.registryDir?.isNone then
      logWarning "skipping Git mirrors: the workspace registry is disabled"
    else
      r ← gcMirrors env root live dryRun r
  if let some cache := env.lakeCache? then
    if env.registryDir?.isNone then
      logWarning "skipping artifacts: the workspace registry is disabled"
    else
      r ← gcArtifacts cache.dir live days dryRun r
  let verb := if dryRun then "would remove" else "removed"
  IO.println s!"{verb}: {r.artifacts} artifacts ({fmtKB r.artifactKB}), \
    {r.mappings} mappings, {r.refs} mirror refs, {r.mirrors} mirrors, \
    {r.registry} gone workspaces"

end Lake.CacheGc
