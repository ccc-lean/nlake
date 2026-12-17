/-
Copyright (c) 2026 lake-plus contributors. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Config.Workspace
public import Lake.Load.Config
public import Lake.Util.Log
import Lake.Load.Index
import Lake.Load.Manifest
import Lake.Load.Workspace
import Init.Data.String.Basic
import Init.Data.String.TakeDrop
import Init.Data.String.Search
import Std.Data.TreeMap.Raw.Basic

/-! # Dependency commands: `lake add`, `lake outdated`, `lake tree` -/

open System Lean

namespace Lake.Deps

/-- Splits `name@range` into the name and the range (if any). -/
def splitSpec (spec : String) : String × Option String :=
  match spec.split '@' |>.toStringList with
  | [name, range] => (name, if range.isEmpty then none else some range)
  | _ => (spec, none)

/-- Whether a name needs `«»` to be a Lean identifier. -/
def needsGuillemets (name : String) : Bool :=
  name.any fun c => !(c.isAlphanum || c == '_')

/--
Adds a requirement to the root package's configuration file and resolves it
(`lake add`). Without a source, the package comes from the package index; without
a range, it gets `^` of the newest version built for this Lean.
-/
public def add (config : LoadConfig) (spec : String)
    (git? : Option String) (rev? : Option String) : LoggerIO PUnit := do
  let (name, range?) := splitSpec spec
  if name.isEmpty then error "usage: lake add <package>[@<version range>] [--git <url> [--rev <rev>]]"
  let ws ← loadWorkspace config
  if ws.root.depConfigs.any (·.name.toString (escape := false) == name) then
    error s!"{ws.root.prettyName} already requires '{name}'; \
      edit {ws.root.configFile} to change it"
  let range? ← id do
    if git?.isSome || range?.isSome then return range?
    let some url := ws.lakeEnv.indexUrl?
      | error s!"{name}: no version range or Git source given, \
        and the package index is disabled (`LAKE_INDEX_URL` is empty)"
    let index ← Index.update ws.lakeEnv url
    let some pkg ← Index.readPackage? index name
      | error s!"{name}: package not found in the package index {url}"
    let some (v, _) := Index.select pkg none Lean.versionString
      | error s!"{name}: no released version in the package index {url}"
    return some s!"^{v.version}"
  let file := ws.root.configFile
  let text ← IO.FS.readFile file
  let sep := if text.endsWith "\n" then "\n" else "\n\n"
  let addition ←
    if file.extension == some "toml" then
      let src := match git?, rev? with
        | some url, some rev => s!"git = {repr url}\nrev = {repr rev}\n"
        | some url, none => s!"git = {repr url}\n"
        | none, _ => ""
      let ver := match range? with
        | some r => if git?.isSome then "" else s!"version = {repr r}\n"
        | none => ""
      pure s!"{sep}[[require]]\nname = {repr name}\n{src}{ver}"
    else if file.extension == some "lean" then
      let ident := if needsGuillemets name then s!"«{name}»" else name
      let src := match git?, rev? with
        | some url, some rev => s!" from git {repr url} @ {repr rev}"
        | some url, none => s!" from git {repr url}"
        | none, _ => match range? with
          | some r => s!" @ {repr r}"
          | none => ""
      pure s!"{sep}require {ident}{src}\n"
    else
      error s!"cannot edit configuration file {file}"
  IO.FS.writeFile file (text ++ addition)
  let what : String := match git?, range? with
    | some url, _ => url
    | none, some r => r
    | none, none => ""
  logInfo s!"added '{name}' ({what}) to {file}"
  updateManifest config (NameSet.empty.insert (stringToLegalOrSimpleName name))

/-- Left-aligns `s` in a column of `width` characters. -/
def pad (s : String) (width : Nat) : String :=
  s ++ String.ofList (List.replicate (width - s.utf8ByteSize) ' ')

/-- The version range with which some package of the workspace requires `name`. -/
def requiredRange? (ws : Workspace) (name : Name) : Option VerRange :=
  ws.packages.findSome? fun pkg =>
    pkg.depConfigs.findSome? fun dep =>
      if dep.name == name then
        match dep.version with
        | .ver r => some r
        | _ => none
      else none

/--
Lists the dependencies resolved from the package index that have newer versions
(`lake outdated`): the newest one in the required range, and the newest overall.
-/
public def outdated (ws : Workspace) : LoggerIO PUnit := do
  let some manifest ← Manifest.load? ws.manifestFile
    | error "missing manifest; use `lake update` to generate one"
  let entries := manifest.packages.filter (·.version?.isSome)
  if entries.isEmpty then
    IO.println "no dependencies from the package index"
    return
  let mut rows : Array (Array String) := #[#["package", "locked", "in range", "newest"]]
  for entry in entries do
    let some url := entry.index? <|> ws.lakeEnv.indexUrl? | continue
    let index ← Index.update ws.lakeEnv url
    let some pkg ← Index.readPackage? index entry.prettyName
      | logWarning s!"{entry.prettyName}: no longer in the package index {url}"; continue
    let range? := requiredRange? ws entry.name
    let inRange := (Index.select pkg range? Lean.versionString).map (toString ·.1.version)
    let newest := (Index.newest? pkg).map (toString ·.version)
    rows := rows.push #[entry.prettyName, entry.version?.getD "?", inRange.getD "-", newest.getD "-"]
  let widths := (List.range 4).map fun i =>
    rows.foldl (init := 0) fun w row => max w (row[i]!).utf8ByteSize
  for row in rows do
    let cells := (List.range 4).map fun i => pad row[i]! (widths[i]! + 2)
    IO.println (String.join cells).trimAsciiEnd.copy
  if rows.size > 1 then
    IO.println "\n`lake update` upgrades within the ranges; edit the ranges in the \
      configuration file to go beyond them."

/-- How a manifest entry was resolved, for `lake tree`. -/
def describe (entry : PackageEntry) : String :=
  match entry.version?, entry.src with
  | some v, _ => s!"v{v}"
  | none, .git (rev := rev) (inputRev? := inputRev?) .. =>
    let short := (rev.take 7).copy
    match inputRev? with
    | some r => if r == rev then short else s!"{r} ({short})"
    | none => short
  | none, .path dir .. => dir.toString

/-- Prints the dependency tree of the workspace (`lake tree`). -/
public partial def tree (ws : Workspace) : LoggerIO PUnit := do
  let mut entries : NameMap PackageEntry := {}
  if let some m ← Manifest.load? ws.manifestFile then
    for e in m.packages do
      entries := entries.insert e.name e
  IO.println ws.root.prettyName
  let shownRef ← IO.mkRef ({} : NameSet)
  let rec go (pkg : Package) (pre : String) : IO PUnit := do
    let deps := pkg.depConfigs
    for h : i in [0:deps.size] do
      let dep := deps[i]
      let last := i + 1 == deps.size
      let entry? := entries.find? dep.name
      let what := entry?.map describe |>.getD ""
      -- the version used does not satisfy this package's range
      let conflict := match dep.version, entry?.bind (·.version?) with
        | .ver range, some ver =>
          match StdVer.parse ver with
          | .ok v => if range.test v then "" else s!" (wants {range})"
          | .error _ => ""
        | _, _ => ""
      let shown := (← shownRef.get).contains dep.name
      IO.println s!"{pre}{if last then "└── " else "├── "}{dep.prettyName} {what}\
        {conflict}{if shown then " (*)" else ""}".trimAsciiEnd.copy
      unless shown do
        shownRef.modify (·.insert dep.name)
        if let some depPkg := ws.findPackageByName? dep.name then
          go depPkg (pre ++ if last then "    " else "│   ")
  go ws.root ""

/-! ## `lake remove` -/

/-- Removes the `[[require]]` table of `name` from TOML text. -/
def removeTomlRequire (text : String) (name : String) : Option String := Id.run do
  let lines := text.split '\n' |>.toStringArray
  let mut out : Array String := #[]
  let mut block : Array String := #[]
  let mut inBlock := false
  let mut removed := false
  let isHeader (l : String) := l.trimAscii.copy.startsWith "["
  let names (b : Array String) := b.any fun l =>
    let t := (l.trimAscii.copy.replace " " "")
    t == s!"name=\"{name}\"" || t == s!"name='{name}'"
  for l in lines do
    if isHeader l then
      if inBlock then
        if names block && !removed then removed := true else out := out ++ block
        block := #[]
      inBlock := l.trimAscii.copy == "[[require]]"
      if inBlock then block := #[l] else out := out.push l
    else if inBlock then
      block := block.push l
    else
      out := out.push l
  if inBlock then
    if names block && !removed then removed := true else out := out ++ block
  if !removed then return none
  -- drop blank lines left at the end of the removed table
  let mut res := "\n".intercalate out.toList
  while res.endsWith "\n\n" do res := (res.dropEnd 1).copy
  return some res

/-- Removes the `require` of `name` (and its indented continuation lines) from Lean text. -/
def removeLeanRequire (text : String) (name : String) : Option String := Id.run do
  let lines := text.split '\n' |>.toStringArray
  let mut out : Array String := #[]
  let mut skipping := false
  let mut removed := false
  for l in lines do
    if skipping then
      if l.startsWith " " || l.startsWith "\t" then continue
      skipping := false
    let t := l.trimAscii.copy
    let isReq := t == s!"require {name}" || t == s!"require «{name}»" ||
      t.startsWith s!"require {name} " || t.startsWith s!"require «{name}» "
    if isReq && !removed then
      removed := true; skipping := true
    else
      out := out.push l
  if removed then some ("\n".intercalate out.toList) else none

/-- Removes a requirement from the root package's configuration and updates (`lake remove`). -/
public def remove (config : LoadConfig) (name : String) : LoggerIO PUnit := do
  let ws ← loadWorkspace config
  let file := ws.root.configFile
  let text ← IO.FS.readFile file
  let new? :=
    if file.extension == some "toml" then removeTomlRequire text name
    else if file.extension == some "lean" then removeLeanRequire text name
    else none
  let some new := new?
    | error s!"{ws.root.prettyName} has no `require` of '{name}' in {file}"
  IO.FS.writeFile file new
  logInfo s!"removed '{name}' from {file}"
  updateManifest config (NameSet.empty.insert (stringToLegalOrSimpleName name))

/-! ## `lake publish` -/

/-- JSON with two-space indentation and one entry per line (as `jq` writes it), for index files. -/
partial def jsonText (j : Json) (ind : String := "") : String :=
  let ind' := ind ++ "  "
  match j with
  | .arr xs =>
    if xs.isEmpty then "[]" else
      "[\n" ++ ",\n".intercalate (xs.toList.map fun x => ind' ++ jsonText x ind') ++ "\n" ++ ind ++ "]"
  | .obj kvs =>
    let entries := kvs.toList
    if entries.isEmpty then "{}" else
      "{\n" ++ ",\n".intercalate (entries.map fun (k, v) =>
        ind' ++ (Json.str k).compress ++ ": " ++ jsonText v ind') ++ "\n" ++ ind ++ "}"
  | other => other.compress

/-- An HTTPS URL for a Git remote URL (`git@github.com:o/r.git` → `https://github.com/o/r`). -/
def httpsUrl (url : String) : String :=
  let url := url.trimAscii.copy
  let url := if url.startsWith "git@" then
      match (url.drop 4).copy.split ':' |>.toStringList with
      | [host, path] => s!"https://{host}/{path}"
      | _ => url
    else url
  if url.endsWith ".git" then (url.dropEnd 4).copy else url

/--
Checks that the root package is ready to publish the version at a tag and prints
its entry for the package index (`lake publish`); with `index? := some dir`, adds the
entry to `dir/packages/<name>.json` in a checkout of the index.
-/
public def publish (ws : Workspace) (tag? : Option String) (index? : Option FilePath)
    (buildUrl? : Option String := none) : LoggerIO PUnit := do
  let pkg := ws.root
  let repo : GitRepo := ⟨pkg.dir⟩
  unless (← repo.dirExists) && (← repo.insideWorkTree) do
    error s!"{pkg.prettyName}: not a Git repository"
  let status ← repo.captureGit #["status", "--porcelain", "--untracked-files=no"]
  unless status.trimAscii.isEmpty do
    error s!"{pkg.prettyName}: the working tree has uncommitted changes; commit them first"
  let head ← repo.getHeadRevision
  let tag ← id do
    if let some tag := tag? then return tag
    let tags ← repo.captureGit #["tag", "--points-at", "HEAD"]
    let tags := tags.split '\n' |>.toStringArray |>.filter fun t =>
      (StdVer.parse ((if t.startsWith "v" then (t.drop 1).copy else t))).isOk
    match tags[0]? with
    | some t => return t
    | none => error s!"{pkg.prettyName}: no version tag at HEAD; tag the release first, \
        e.g. `git tag v1.0.0 && git push origin v1.0.0`"
  let verStr := if tag.startsWith "v" then (tag.drop 1).copy else tag
  let ver ← match StdVer.parse verStr with
    | .ok v => pure v
    | .error e => error s!"tag '{tag}' is not a version: {e}"
  let some tagRev ← repo.resolveRevision? s!"{tag}^\{commit}"
    | error s!"tag '{tag}' not found"
  unless tagRev == head do
    error s!"tag '{tag}' points to {tagRev}, not HEAD ({head}); check out the tag first"
  -- Checked when adding a new version; a build may be added to a version the index
  -- already lists at this commit even if the package configuration says otherwise.
  let checkVersion : LoggerIO Unit := do
    if pkg.version != {} && pkg.version != ver then
      error s!"the package version is {pkg.version}, but the tag says {ver}"
  if buildUrl?.isNone then checkVersion -- always a new version: report it early
  let some remote ← repo.captureGit? #["remote", "get-url", Git.defaultRemote]
    | error s!"{pkg.prettyName}: no `{Git.defaultRemote}` remote to publish from"
  let url := httpsUrl remote
  -- The index records the commit; it must be fetchable from the remote under the tag.
  if ws.lakeEnv.offline then
    logWarning "offline: not checking that the tag is pushed"
  else
    let out ← repo.captureGit #["ls-remote", "--tags", Git.defaultRemote, s!"refs/tags/{tag}", s!"refs/tags/{tag}^\{}"]
    let shas := out.split '\n' |>.toStringArray |>.filterMap fun l =>
      (l.split '\t' |>.toStringList).head?
    unless shas.contains head do
      error s!"tag '{tag}' is not on the remote {url} (or points elsewhere there); \
        push it first: `git push {Git.defaultRemote} {tag}`"
  let toolchain := (← IO.FS.readFile (pkg.dir / "lean-toolchain") |>.toBaseIO).toOption
    |>.map (·.trimAscii.copy) |>.getD ""
  let deps : Array Json := pkg.depConfigs.map fun dep =>
    match dep.src?, dep.version with
    | some (.git url _ _), _ => Json.mkObj [("name", dep.prettyName), ("git", url)]
    | some (.path ..), _ => Json.mkObj [("name", dep.prettyName), ("path", true)]
    | none, .ver r => Json.mkObj [("name", dep.prettyName), ("version", toString r)]
    | none, _ => Json.mkObj [("name", dep.prettyName)]
  let build? := buildUrl?.map fun url => Json.mkObj [("toolchain", toolchain),
    ("platform", if pkg.isPlatformIndependent then "any" else Index.platform),
    ("url", url)]
  let entry := Json.mkObj [
    ("version", toString ver), ("tag", tag), ("rev", head), ("toolchain", toolchain),
    ("deps", Json.arr deps), ("yanked", false), ("builds", Json.arr build?.toArray)]
  let some dir := index?
    | checkVersion; IO.println (jsonText entry)
  let file := dir / "packages" / s!"{pkg.prettyName}.json"
  let pkgJson ← id do
    if (← file.pathExists) then
      let json ← match Json.parse (← IO.FS.readFile file) with
        | .ok j => pure j
        | .error e => error s!"{file}: {e}"
      let known ← match Index.Package.fromJson? json with
        | .ok p => pure p
        | .error e => error s!"{file}: {e}"
      if httpsUrl known.repo != url then
        error s!"'{pkg.prettyName}' is published from {known.repo}, not {url}"
      let vs := (json.getObjValD "versions").getArr?.toOption.getD #[]
      if let some i := known.versions.findIdx? (·.version == ver) then
        -- A published version never changes, but builds of it can be added.
        let some build := build?
          | error s!"version {ver} of '{pkg.prettyName}' is already in the index \
              (published versions never change; tag a new version)"
        let known := known.versions[i]!
        unless known.rev == head do
          error s!"version {ver} of '{pkg.prettyName}' is in the index at {known.rev}, not {head}"
        let platform := (build.getObjValAs? String "platform").toOption.getD ""
        if known.builds.any (fun b => b.toolchain == toolchain && b.platform == platform) then
          error s!"the index already lists a build of {ver} for {toolchain} on {platform}"
        let v := vs[i]!
        let bs := (v.getObjValD "builds").getArr?.toOption.getD #[]
        let v := v.setObjVal! "builds" (Json.arr (bs.push build))
        pure <| json.setObjVal! "versions" (Json.arr (vs.set! i v))
      else
        checkVersion
        pure <| json.setObjVal! "versions" (Json.arr (vs.push entry))
    else
      checkVersion
      pure <| Json.mkObj [("name", pkg.prettyName), ("repo", url),
        ("description", pkg.description), ("versions", Json.arr #[entry])]
  IO.FS.createDirAll (dir / "packages")
  IO.FS.writeFile file (jsonText pkgJson ++ "\n")
  let what := if buildUrl?.isSome then s!"{pkg.prettyName} {ver} (with a build for \
    {toolchain} on {if pkg.isPlatformIndependent then "any platform" else Index.platform})"
    else s!"{pkg.prettyName} {ver}"
  logInfo s!"added {what} to {file}; commit and push the index to publish it"

end Lake.Deps
