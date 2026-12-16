/-
Copyright (c) 2026 lake-plus contributors. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Load.Index
import Init.Data.String.Basic
import Init.Data.String.TakeDrop
import Init.Data.String.Search

/-! # Version solving

Chooses one version of every package required from the package index so that all
requirements hold at once: those of the root package, and those that the chosen
versions themselves list in the index (`deps`, as `lake publish` records them).
A backtracking search: it takes the packages in the order they are required,
tries the best version first (built for this Lean, then newest), and backs up to an
earlier choice when no version of a package satisfies everything required of it.
When nothing works, it explains the conflict it ran into: which package (or the
root) requires which range, and which versions there are.

Requirements that only a dependency's configuration file states (because the index
does not list them) are not seen here; Lake still checks them after the update.
-/

open Lean

namespace Lake.Solve

/-- A requirement: package `name` in `range?`, required by `source` (`app`, `bar 2.0.0`). -/
public structure Req where
  name : String
  range? : Option VerRange := none
  source : String
  deriving Inhabited

/-- Why the search failed. -/
public structure Conflict where
  /-- The package no version of which fits. -/
  name : String
  /-- The requirements on it that could not all hold. -/
  reqs : Array Req
  /-- Its versions (not yanked). -/
  versions : Array StdVer
  /-- A version already chosen that a requirement rules out, if that is the conflict. -/
  chosen? : Option StdVer := none
  /-- Earlier choices that were also tried (`bar 1.0.0`). -/
  alsoTried : Array String := #[]
  deriving Inhabited

public def Conflict.explain (c : Conflict) : String := Id.run do
  let vs := ", ".intercalate (c.versions.map toString).toList
  let vs := if vs.isEmpty then "none" else vs
  if let some r := c.reqs[0]? then
    if c.reqs.size == 1 && c.chosen?.isNone && c.alsoTried.isEmpty then
      let range := r.range?.map (s!"`{·}`") |>.getD "(any release)"
      return s!"{c.name}: no version matching {range} (required by {r.source}) \
        in the package index; versions of {c.name}: {vs}"
  let mut s := s!"no versions of the required packages fit together; for '{c.name}':"
  for r in c.reqs do
    let range := r.range?.map (s!"`{·}`") |>.getD "(any version)"
    s := s ++ s!"\n  {r.source} requires {c.name} {range}"
  if let some v := c.chosen? then
    s := s ++ s!"\n  but version {v} of {c.name} is already chosen"
  s := s ++ s!"\n  versions of {c.name} in the index: {vs}"
  unless c.alsoTried.isEmpty do
    s := s ++ s!"\n  also tried: {", ".intercalate c.alsoTried.toList}"
  return s

/-- A solution: the chosen version of each package, and who required it first. -/
public abbrev Solution := Std.HashMap String Index.Version

structure State where
  chosen : Solution := {}
  /-- Every requirement seen so far on each package (for explanations). -/
  reqsOn : Std.HashMap String (Array Req) := {}

/-- Reads every package reachable from `todo` through `deps`, each once. -/
partial def readAll (lookup : String → LoggerIO (Option Index.Package))
    (todo : List String) (pkgs : Std.HashMap String Index.Package) :
    LoggerIO (Std.HashMap String Index.Package) := do
  match todo with
  | [] => return pkgs
  | name :: rest =>
    if pkgs.contains name then return ← readAll lookup rest pkgs
    match ← lookup name with
    | none => readAll lookup rest pkgs -- not in the index: not ours to solve
    | some pkg =>
      let deps := pkg.versions.foldl (init := []) fun acc v => acc ++ v.deps.toList.map (·.name)
      readAll lookup (deps ++ rest) (pkgs.insert name pkg)

/--
Solves `roots` with packages read through `lookup`. `fixed` are versions that must
stay (locked by the manifest in a partial update). Returns the chosen version of
every package required (directly or through `deps`), or the conflict.
-/
public partial def solve
  (lookup : String → LoggerIO (Option Index.Package)) (leanVer : String)
  (roots : Array Req) (fixed : Std.HashMap String Index.Version := {})
: LoggerIO (Except Conflict Solution) := do
  let pkgs ← readAll lookup (roots.map (·.name)).toList {}
  let versionsOf (name : String) : Array StdVer :=
    (pkgs.get? name).map (·.versions.filter (!·.yanked) |>.map (·.version)) |>.getD #[]
  let rec go (st : State) : List Req → Except Conflict State
    | [] => .ok st
    | r :: rest =>
      match pkgs.get? r.name with
      | none => go st rest -- not in the index
      | some pkg =>
      let reqsOn := st.reqsOn.alter r.name fun rs? => some ((rs?.getD #[]).push r)
      let st := {st with reqsOn}
      let reqs := reqsOn.getD r.name #[]
      if let some v := st.chosen.get? r.name then
        if r.range?.all (·.test v.version) then go st rest
        else .error {name := r.name, reqs, versions := versionsOf r.name, chosen? := some v.version}
      else
        let ranges := reqs.filterMap (·.range?)
        let cands := Index.candidates pkg ranges leanVer
        if cands.isEmpty then
          .error {name := r.name, reqs, versions := versionsOf r.name}
        else
          let rec tryEach (i : Nat) (first? : Option Conflict) (tried : Array String) :
              Except Conflict State :=
            if h : i < cands.size then
              let v := cands[i]
              let source := s!"{r.name} {v.version}"
              let deps := v.deps.toList.map fun d => {name := d.name, range? := d.range?, source}
              match go {st with chosen := st.chosen.insert r.name v} (rest ++ deps) with
              | .ok st => .ok st
              | .error c =>
                tryEach (i+1) (first?.getD c) (tried.push source)
            else
              let c := first?.get!
              .error {c with alsoTried := c.alsoTried ++ tried.extract 1 tried.size}
          tryEach 0 none #[]
  let st : State := {chosen := fixed}
  return (go st roots.toList).map (·.chosen)

end Lake.Solve
