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

end Lake.Deps
