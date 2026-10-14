import Lean

-- Attempts neither wait for nor cancel the document's own elaboration.
--
-- The request is sent while `wait_for` runs in the document.  The attempt replaces `wait_for` and
-- creates the file it waits for, so the document says "found" only if the attempt ran without
-- waiting for `wait_for` to finish.  The edit at the end reuses the document's snapshots, which say
-- "found" and "slow 300 done" only if nothing was cancelled.

open Lean Elab Tactic

/-- Waits up to 10 s for the file `f` to exist, then removes it. -/
elab "wait_for " f:str : tactic => do
  for _ in [0:1000] do
    if ← System.FilePath.pathExists f.getString then
      IO.FS.removeFile f.getString
      logInfo m!"found {f.getString}"
      return
    IO.sleep 10
    Core.checkInterrupted
  logInfo m!"did not find {f.getString}"

/-- Creates the file `f`. -/
elab "create " f:str : tactic => IO.FS.writeFile f.getString ""

/-- Sleeps for `n` times 10 ms, checking for cancellation in between, then says it is done. -/
elab "slow " n:num : tactic => do
  for _ in [0:n.getNat] do
    IO.sleep 10
    Core.checkInterrupted
  logInfo m!"slow {n.getNat} done"

-- A file left over by an earlier run would let `wait_for` succeed without the attempt.
#eval show IO Unit from do
  if ← System.FilePath.pathExists ".safety" then IO.FS.removeFile ".safety"

theorem t : True := by
  skip
  wait_for ".safety"
--^ $/lean-ts/tryTactics: {"tactics": ["create \".safety\"\ntrivial"]}
  trivial

theorem s : True := by
  slow 300
  trivial

#print axioms t
#print axioms s
--⬑ insert: "#check t\n"
--^ collectDiagnostics
