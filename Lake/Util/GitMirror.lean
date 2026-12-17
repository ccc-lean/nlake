/-
Copyright (c) 2026 ccc-lean. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Util.Git
import Init.Data.String.Basic
import Init.Data.String.Modify
import Init.Data.String.TakeDrop
import Init.Data.String.Search

/-! # Shared Git Mirrors

Lake keeps one bare mirror per remote repository under a shared directory
(by default `~/.cache/nlake/git`). A workspace's copy of a Git dependency
(in `.lake/packages`) borrows the mirror's objects through Git's
`objects/info/alternates` instead of fetching its own copy, so a dependency
is downloaded once per machine rather than once per workspace,
and a workspace can be materialized offline from the mirror.

Objects in a mirror are kept alive by refs:

* `refs/lake/keep/<sha>`: every commit Lake has fetched;
* `refs/lake/rev/<rev>`: the commit an input revision (branch or tag) last resolved to.
-/

open System
namespace Lake.GitMirror

/-- Replaces characters unsafe in a directory name. -/
def sanitize (s : String) : String :=
  s.map fun c =>
    if c.isAlphanum || c == '-' || c == '_' || c == '.' then c else '_'

/-- Drops a trailing `/` and `.git`, so equivalent URLs share a mirror. -/
public def normalizeUrl (url : String) : String :=
  let url := if url.endsWith "/" then url.dropEnd 1 |>.copy else url
  if url.endsWith ".git" then url.dropEnd 4 |>.copy else url

/--
The name of the mirror directory for `url`:
the repository's base name followed by a hash of the normalized URL.
-/
public def dirName (url : String) : String :=
  let url := normalizeUrl url
  let base := url.split (fun c => c == '/' || c == ':') |>.toStringList
    |>.filter (· ≠ "") |>.getLastD "repo"
  let h := String.ofList <| Nat.toDigits 16 (hash url).toNat
  s!"{sanitize base}-{h}.git"

/-- The mirror for the repository at `url` within the mirror directory `root`. -/
public def ofUrl (root : FilePath) (url : String) : GitRepo :=
  ⟨root / dirName url⟩

/-- The ref that keeps the fetched commit `sha` alive in the mirror. -/
public def keepRef (sha : GitRev) : String :=
  s!"refs/lake/keep/{sha}"

/-- The ref recording the commit the input revision `rev` last resolved to. -/
public def revRef (rev : GitRev) : String :=
  s!"refs/lake/rev/{rev}"

/-- Creates the bare mirror repository if it does not exist yet. -/
public def ensure (mirror : GitRepo) : LogIO PUnit := do
  unless (← (mirror.dir / "HEAD").pathExists) do
    IO.FS.createDirAll mirror.dir
    mirror.bareInit

/-- Whether `rev` can be stored under `refs/lake/rev/`. -/
def isValidRevRef (rev : GitRev) : BaseIO Bool :=
  testProc {cmd := "git", args := #["check-ref-format", revRef rev]}

/--
Fetches `rev` from `url` into the mirror and returns its commit hash.
Records the commit under `refs/lake/keep/` (and `rev` under `refs/lake/rev/`).
Returns `none` if the fetch fails.
-/
public def fetchRev? (mirror : GitRepo) (url : String) (rev : GitRev) : LogIO (Option GitRev) := do
  -- Only the commit itself is needed (Lake checks out exact commits), so fetch it
  -- without its history: a full clone of a large package (Mathlib) is slow and,
  -- on a poor connection, fails. Fall back to a full fetch if the server refuses.
  let fetch (args : Array String) := do
    if (← mirror.testExecGit (#["fetch", "--force", "--no-tags", "--depth=1"] ++ args)) then
      return true
    mirror.testExecGit (#["fetch", "--force", "--no-tags"] ++ args)
  if rev.isFullSha1 then
    unless (← fetch #["--no-write-fetch-head", url, s!"+{rev}:{keepRef rev}"]) do
      return none
    mirror.findCommit? rev
  else
    let sha? ← id do
      if (← isValidRevRef rev) then
        unless (← fetch #["--no-write-fetch-head", url, s!"+{rev}:{revRef rev}"]) do
          return none
        mirror.findCommit? (revRef rev)
      else
        unless (← fetch #[url, rev]) do
          return none
        mirror.findCommit? GitRev.fetchHead
    let some sha := sha? | return none
    mirror.execGit #["update-ref", keepRef sha, sha]
    return some sha

/--
Resolves `rev` using only what the mirror already holds (no network):
a full commit hash must be present, while a branch or tag resolves to
the commit it pointed to when it was last fetched.
-/
public def resolveLocal? (mirror : GitRepo) (rev : GitRev) : BaseIO (Option GitRev) := do
  unless (← (mirror.dir / "HEAD").pathExists) do
    return none
  if rev.isFullSha1 then
    mirror.findCommit? rev
  else
    mirror.findCommit? (revRef rev)

/--
Makes `repo` borrow the objects of `mirror` (which must exist)
through `.git/objects/info/alternates`.
-/
public def link (repo : GitRepo) (mirror : GitRepo) : IO PUnit := do
  let infoDir := repo.dir / ".git" / "objects" / "info"
  IO.FS.createDirAll infoDir
  let line := ((← IO.FS.realPath mirror.dir) / "objects").toString
  let file := infoDir / "alternates"
  let linked ← do
    if (← file.pathExists) then
      pure ((← IO.FS.readFile file).split '\n' |>.toStringList |>.contains line)
    else pure false
  unless linked do
    IO.FS.writeFile file s!"{line}\n"
  -- The mirror fetches without history; tell the repository where history stops,
  -- or `git log` and `rev-list` there fail on the missing parents.
  let shallow := mirror.dir / "shallow"
  if (← shallow.pathExists) then
    IO.FS.writeFile (repo.dir / ".git" / "shallow") (← IO.FS.readFile shallow)

/-- Whether `repo` can read the commit `sha` and its root tree. -/
public def hasCommitTree (repo : GitRepo) (sha : GitRev) : BaseIO Bool :=
  repo.testGit #["cat-file", "-e", sha ++ "^{tree}"]

end Lake.GitMirror
