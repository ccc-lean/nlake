/-
Copyright (c) 2026 ccc-lean. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Config.Env
public import Lake.Util.Log
public import Lake.Config.Workspace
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

/-- The hash part of an artifact file name (`<hash>.<ext>`). -/
def artifactHash (path : FilePath) : String :=
  let name := path.fileName.getD ""
  match name.split '.' |>.toStringList with
  | h :: _ => h
  | [] => name

/-- The regular files under `dir` with their metadata (none if `dir` is missing). -/
def filesUnder (dir : FilePath) : IO (Array (FilePath × IO.FS.Metadata)) := do
  unless (← dir.isDir) do return #[]
  let paths ← dir.walkDir
  paths.filterMapM fun path => do
    try
      let md ← path.metadata
      return if md.type == .file then some (path, md) else none
    catch _ => return none

/-- KiB, rounded up. -/
def toKB (bytes : UInt64) : Nat := (bytes.toNat + 1023) / 1024

/-- The hash a `.hash` file next to a build output records, if any. -/
def hashFileOf? (path : FilePath) : IO (Option String) := do
  try return some (← IO.FS.readFile (path.addExtension "hash")).trimAscii.copy
  catch _ => return none

/--
Size of `dir` in KiB. With `cacheHashes`, leaves out files that are hard links of
artifacts of the cache: outputs whose `.hash` names a cached artifact and that have
more than one link. (A copy with the same content still counts; `lake cache gc`
turns such copies into links.)
-/
def dirKB (dir : FilePath) (cacheHashes : Std.HashSet String := {}) : IO Nat := do
  let mut kb := 0
  for (path, md) in ← filesUnder dir do
    unless cacheHashes.isEmpty || md.numLinks ≤ 1 do
      if let some h ← hashFileOf? path then
        if cacheHashes.contains h then continue
    kb := kb + toKB md.byteSize
  return kb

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
  let cacheHashes ← match cacheDir? with
    | some dir => do
      let arts ← filesUnder (dir / "artifacts")
      pure <| arts.foldl (init := ({} : Std.HashSet String)) fun set (p, _) =>
        set.insert (artifactHash p)
    | none => pure {}
  let mut total := 0
  if let some dir := cacheDir? then
    let kb ← dirKB dir
    total := total + kb
    IO.println s!"artifact cache   {fmtKB kb}\t{dir}"
  if let some root := mirrorRoot? then
    let sizes ← mirrors.mapM fun m => return (m, ← dirKB m)
    let kb := sizes.foldl (· + ·.2) 0
    total := total + kb
    IO.println s!"git mirrors      {fmtKB kb}\t{root}"
    for (m, mkb) in sizes do
      IO.println s!"  {fmtKB mkb}\t{m.fileName.getD m.toString}"
  IO.println s!"workspaces ({live.size}; .lake, not counting shared artifacts)"
  for ws in live do
    let kb ← dirKB (ws / ".lake") cacheHashes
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
  linked : Nat := 0
  linkedKB : Nat := 0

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

/-- Words of a mapping file that may name an artifact hash. -/
def tokens (text : String) : Array String :=
  text.split (fun c => !c.isAlphanum) |>.toStringArray |>.filter (·.utf8ByteSize ≥ 8)

/-- Maps `f` over `xs` on up to `n` dedicated threads (file I/O: many small files). -/
def parMapIO (xs : Array α) (f : α → IO β) (n := 8) : IO (Array β) := do
  if xs.size < 256 then return ← xs.mapM f
  let chunk := (xs.size + n - 1) / n
  let mut tasks := #[]
  for i in [0:n] do
    let part := xs.extract (i * chunk) ((i + 1) * chunk)
    tasks := tasks.push (← IO.asTask (part.mapM f) .dedicated)
  let mut out := Array.mkEmpty xs.size
  for t in tasks do
    match ← IO.wait t with
    | .ok bs => out := out ++ bs
    | .error e => throw e
  return out

/-- The build directories of a workspace and of its packages. -/
def buildDirs (ws : FilePath) : IO (Array FilePath) := do
  let mut dirs := #[ws / ".lake" / "build"]
  let pkgs := ws / ".lake" / "packages"
  if (← pkgs.isDir) then
    for e in ← pkgs.readDir do dirs := dirs.push (e.path / ".lake" / "build")
  return dirs

/--
The `.hash` and `.trace` files under a build directory. Descends only into entries
without a `.` in their name (directories there are named after module name parts,
while outputs have extensions), so no other file is stat-ed. With `since?`, takes
`.hash` files only from directories modified since then: creating or replacing a
file updates its directory's modification time.
-/
partial def scanBuildDir (dir : FilePath) (since? : Option Int := none)
    (acc : Array FilePath × Array FilePath := (#[], #[])) : IO (Array FilePath × Array FilePath) := do
  let .ok entries ← dir.readDir.toBaseIO | return acc
  let fresh ← match since? with
    | none => pure true
    | some t => do
      match ← dir.metadata.toBaseIO with
      | .ok md => pure (md.modified.sec ≥ t)
      | .error _ => pure true
  let mut (hashes, traces) := acc
  for e in entries do
    let name := e.fileName
    if name.endsWith ".hash" then
      if fresh then hashes := hashes.push e.path
    else if name.endsWith ".trace" then
      traces := traces.push e.path
    else if !name.contains '.' then
      (hashes, traces) ← scanBuildDir e.path since? (hashes, traces)
  return (hashes, traces)

/-- The `.hash` and `.trace` files of the build directories of `live` workspaces. -/
def scanWorkspaces (live : Array FilePath) : IO (Array FilePath × Array FilePath) := do
  let mut acc := (#[], #[])
  for ws in live do
    for dir in ← buildDirs ws do
      acc ← scanBuildDir dir none acc
  return acc

/--
Artifact hashes that live workspaces (and their packages) use: those their build
traces name, and those their outputs' `.hash` files record (hard-linked or
restored artifacts). A workspace may use an artifact straight from the cache.
-/
def usedHashes (hashes traces : Array FilePath) : IO (Std.HashSet String) := do
  let read (f : FilePath) : IO String := do
    match ← (IO.FS.readFile f).toBaseIO with
    | .ok t => return t
    | .error _ => return ""
  let mut used : Std.HashSet String := {}
  for text in ← parMapIO traces read do
    for t in tokens text do used := used.insert t
  for text in ← parMapIO hashes read do
    used := used.insert text.trimAscii.copy
  return used

/-- The current time in seconds, as the file system sees it. -/
public def fsNow (dir : FilePath) : IO Int := do
  let tmp := dir / s!".lake-gc-now-{← IO.Process.getPID}"
  IO.FS.writeFile tmp ""
  let t ← getMTime tmp
  IO.FS.removeFile tmp
  return t.sec

/-- The artifacts of the cache (a flat directory) with their metadata, stat-ed in parallel. -/
def listArtifacts (artDir : FilePath) : IO (Array (FilePath × IO.FS.Metadata)) := do
  let .ok entries ← artDir.readDir.toBaseIO | return #[]
  let mds ← parMapIO entries fun e => do
    match ← e.path.metadata.toBaseIO with
    | .ok md => return if md.type == .file then some (e.path, md) else none
    | .error _ => return none
  return mds.filterMap id

/--
Collects artifacts that no live workspace uses (see `usedHashes`), that are older
than `days` days, and that no mapping newer than `days` days names; then drops the
mappings that name a removed artifact.
-/
def gcArtifacts (cacheDir : FilePath) (used : Std.HashSet String) (days : Nat) (dryRun : Bool)
    (r : Report) : LoggerIO Report := do
  let artDir := cacheDir / "artifacts"
  let outDir := cacheDir / "outputs"
  let arts ← listArtifacts artDir
  if arts.isEmpty then return r
  let now ← fsNow cacheDir
  let minAge : Int := days * 86400
  let old (md : IO.FS.Metadata) : Bool := now - md.modified.sec > minAge
  let maps := (← filesUnder outDir).filter fun (p, _) => p.extension == some "json"
  let mut keep := used
  if days != 0 then
    for (file, md) in maps do
      unless old md do
        for t in tokens (← IO.FS.readFile file) do keep := keep.insert t
  let doomed := arts.filter fun (art, md) =>
    (days == 0 || old md) && !keep.contains (artifactHash art)
  if doomed.isEmpty then return r
  let mut removed : Std.HashSet String := {}
  let mut kb := 0
  for (art, md) in doomed do
    removed := removed.insert (artifactHash art)
    kb := kb + toKB md.byteSize
    logVerbose s!"{if dryRun then "would remove" else "removing"} {art}"
    unless dryRun do removeFileIfExists art
  let mut mappings := 0
  for (file, _) in maps do
    if (tokens (← IO.FS.readFile file)).any removed.contains then
      mappings := mappings + 1
      unless dryRun do removeFileIfExists file
  return {r with
    artifacts := r.artifacts + doomed.size
    artifactKB := r.artifactKB + kb
    mappings := r.mappings + mappings}

/--
Links the output of `hashFile` (`X.olean.hash` → `X.olean`) to the cached artifact
its hash names (`<hash>.olean`), if the output is a separate file of the same size.
Returns the bytes saved, or the error.
-/
def linkOne (artDir : FilePath) (dryRun : Bool) (hashFile : FilePath) :
    IO (Option (Except String UInt64)) := do
  let out := hashFile.withExtension ""
  let .ok md ← out.metadata.toBaseIO | return none
  unless md.type == .file && md.numLinks == 1 do return none
  let .ok text ← (IO.FS.readFile hashFile).toBaseIO | return none
  let some name := out.fileName | return none
  let ext := match name.split (· == '.') |>.toStringList with
    | _ :: rest => ".".intercalate rest
    | [] => ""
  let art := artDir / s!"{text.trimAscii.copy}.{ext}"
  let .ok am ← art.metadata.toBaseIO | return none
  unless am.type == .file && am.byteSize == md.byteSize do return none
  unless dryRun do
    let tmp := out.addExtension "lake-link"
    let act : IO Unit := do
      removeFileIfExists tmp
      IO.FS.hardLink art tmp
      IO.FS.rename tmp out
    if let .error e ← act.toBaseIO then
      discard <| (removeFileIfExists tmp).toBaseIO
      return some (.error s!"could not link {out} to the cache: {e}")
  return some (.ok md.byteSize)

/--
Replaces each output named by `hashFiles` that is a copy of an artifact of the cache
(same content hash and size, but a file of its own) with a hard link to the artifact.
Copies arise when a tool other than Lake unpacks a build into each project
(Mathlib's `lake exe cache get`): Lake records their hashes, but the files stay separate.
-/
def linkCopies (cacheDir : FilePath) (hashFiles : Array FilePath) (dryRun : Bool) (r : Report) :
    LoggerIO Report := do
  let mut r := r
  for res in ← parMapIO hashFiles (linkOne (cacheDir / "artifacts") dryRun) do
    match res with
    | some (.ok size) => r := {r with linked := r.linked + 1, linkedKB := r.linkedKB + toKB size}
    | some (.error e) => logWarning e
    | none => pure ()
  return r

/--
**lake-plus.** Links copies of cached artifacts that appeared under `dirs` since `since`
(seconds, file-system clock; see `fsNow`). Run after `lake exe` and post-update hooks,
so a build a tool like Mathlib's `cache get` unpacks into a project is stored once.
-/
public def linkNewCopies (cacheDir : FilePath) (dirs : Array FilePath) (since : Int) :
    LoggerIO Unit := do
  let mut hashFiles := #[]
  for dir in dirs do
    hashFiles := (← scanBuildDir dir (some since) (hashFiles, #[])).1
  if hashFiles.isEmpty then return
  let r ← linkCopies cacheDir hashFiles false {}
  if r.linked > 0 then
    logInfo s!"linked {r.linked} new files to the artifact cache ({fmtKB r.linkedKB} saved)"

/--
**lake-plus.** When the workspace writes to the artifact cache, the file-system time
now, to pass to `linkNewCopiesIn` after running code that may unpack builds.
-/
public def newCopiesStart? (ws : Workspace) : BaseIO (Option Int) := do
  let writable := !ws.lakeEnv.artifactCacheReadOnly &&
    (ws.root.enableArtifactCache? <|> ws.enableArtifactCache?).getD true
  unless writable do return none
  match (← (fsNow ws.lakeDir).toBaseIO) with
  | .ok t => return some t
  | .error _ => return none

/-- **lake-plus.** Links copies of cached artifacts that the workspace's packages got since `start?`. -/
public def linkNewCopiesIn (ws : Workspace) (start? : Option Int) : LoggerIO Unit := do
  if let some since := start? then
    try linkNewCopies ws.lakeCache.dir (ws.packages.map (·.buildDir)) since
    catch e => logWarning s!"could not link new build outputs to the artifact cache: {e}"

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
      let (hashes, traces) ← scanWorkspaces live
      r ← gcArtifacts cache.dir (← usedHashes hashes traces) days dryRun r
      r ← linkCopies cache.dir hashes dryRun r
  let verb := if dryRun then "would remove" else "removed"
  IO.println s!"{verb}: {r.artifacts} artifacts ({fmtKB r.artifactKB}), \
    {r.mappings} mappings, {r.refs} mirror refs, {r.mirrors} mirrors, \
    {r.registry} gone workspaces"
  if r.linked > 0 then
    IO.println s!"{if dryRun then "would link" else "linked"}: {r.linked} copies of cached \
      artifacts in workspaces ({fmtKB r.linkedKB} freed)"

end Lake.CacheGc
