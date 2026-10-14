import Lean.Elab.DefView
import Lean.Language.Lean
import Lean.Server.FileWorker.RequestHandling

/-!
# API missing from Lean

Functions that the tools in `ToolPlugin` need and that Lean does not provide.  They are written as
they could appear in Lean; the docstring of each public function ends with a *Missing upstream*
note saying where it would belong.
-/

open Lean Elab Language Lean.Language.Lean

namespace LeanTs.Upstream

/-- A command together with the states in which it was parsed and elaborated. -/
structure CommandWithState where
  /-- Parser state before the command. -/
  parserState : Parser.ModuleParserState
  /-- Command state before the command. -/
  cmdState    : Command.State
  cmd         : CommandParsedSnapshot

/-- Whether `hoverPos` lies in `cmd` or its trailing whitespace, as in `findCmdParsedSnap`. -/
private def containsHoverPos (text : FileMap) (hoverPos : String.Pos.Raw)
    (cmd : CommandParsedSnapshot) : Bool := Id.run do
  let some range := cmd.stx.getRangeWithTrailing? (canonicalOnly := true)
    | return false
  return text.rangeContainsHoverPos range hoverPos (includeStop := false)

private def isAfterHoverPos (hoverPos : String.Pos.Raw) (cmd : CommandParsedSnapshot) : Bool :=
  cmd.stx.getPos? (canonicalOnly := true) |>.any (hoverPos < ·)

/--
Finds the first command containing `hoverPos` among `cmd` and the commands after it,
asynchronously.

*Missing upstream:* `findCmdParsedSnap` searches from the header of an `InitialSnapshot` only, so
it cannot search the commands that a tool processed with `processCommands`.  Its helper
`findCmdParsedSnap.go` does this but is not API.
-/
partial def findCmdParsedSnapFrom? (text : FileMap) (hoverPos : String.Pos.Raw)
    (cmd : CommandParsedSnapshot) : Task (Option CommandParsedSnapshot) :=
  if containsHoverPos text hoverPos cmd then .pure (some cmd)
  else if isAfterHoverPos hoverPos cmd then .pure none
  else match cmd.nextCmdSnap? with
    | some next => next.task.bind (sync := true) (findCmdParsedSnapFrom? text hoverPos)
    | none => .pure none

/--
Finds the first command containing `hoverPos`, as `findCmdParsedSnap` does, together with the parser
and command states in which it was processed.  Waits for the elaboration of the commands before it.

*Missing upstream:* would belong in `Lean/Language/Lean/Util.lean`.  Only the language processor
sees the states before a command, so a tool cannot otherwise start `processCommands` at a command.
-/
partial def findCmdWithState? (initSnap : InitialSnapshot) (text : FileMap)
    (hoverPos : String.Pos.Raw) : Task (Option CommandWithState) := Id.run do
  let some headerParsed := initSnap.result?
    | .pure none
  headerParsed.processedSnap.task.bind (sync := true) fun headerProcessed => Id.run do
    let some headerSuccess := headerProcessed.result?
      | return .pure none
    headerSuccess.firstCmdSnap.task.bind (sync := true)
      (go headerParsed.parserState headerSuccess.cmdState)
where
  go (parserState : Parser.ModuleParserState) (cmdState : Command.State)
      (cmd : CommandParsedSnapshot) : Task (Option CommandWithState) := Id.run do
    if containsHoverPos text hoverPos cmd then
      return .pure (some { parserState, cmdState, cmd })
    if isAfterHoverPos hoverPos cmd then
      return .pure none
    let some next := cmd.nextCmdSnap?
      | return .pure none
    -- The next command is parsed after this one and elaborated in the state it leaves.
    cmd.elabSnap.resultSnap.task.bind (sync := true) fun result =>
      next.task.bind (sync := true) (go cmd.parserState result.cmdState)

/--
Finds the goals at `hoverPos` in `tree`, asynchronously, as `$/lean/plainGoal` does; `tree` is
usually `toSnapshotTree cmd.elabSnap` for the command `cmd` containing `hoverPos`.  Waits only for
the snapshots whose range contains `hoverPos`.

*Missing upstream:* `Lean.Server.FileWorker.findGoalsAt?` does this for the command of an
`EditableDocument`, and could be defined as `findCmdParsedSnap` followed by this function.  As it
is, the goals in snapshots that are not a document's cannot be looked up.
-/
def SnapshotTree.findGoalsAt? (text : FileMap) (tree : SnapshotTree) (hoverPos : String.Pos.Raw) :
    Task (List GoalsAtResult) :=
  tree.foldSnaps [] fun snap oldGoals => Id.run do
    let some stx := snap.stx?
      | return .pure (oldGoals, .proceed (foldChildren := false))
    let some (pos, tailPos, trailingPos) := getPositions stx
      | return .pure (oldGoals, .proceed (foldChildren := true))
    let snapRange : Syntax.Range := ⟨pos, trailingPos⟩
    -- When there is no trailing whitespace, snapshots directly before the position count as well.
    let hasNoTrailingWhitespace := tailPos == trailingPos
    if !text.rangeContainsHoverPos snapRange hoverPos (includeStop := hasNoTrailingWhitespace) then
      return .pure (oldGoals, .proceed (foldChildren := false))
    return snap.task.map (sync := true) fun tree => Id.run do
      let some infoTree := tree.element.infoTree?
        | return (oldGoals, .proceed (foldChildren := true))
      let goals := infoTree.goalsAt? text hoverPos
      let optimalSnapRange : Syntax.Range := ⟨pos, tailPos⟩
      let isOptimalGoalSet :=
        text.rangeContainsHoverPos optimalSnapRange hoverPos
            (includeStop := hasNoTrailingWhitespace)
          || goals.any fun goal => !goal.indented
      if isOptimalGoalSet then
        return (goals, .done)
      return (goals, .proceed (foldChildren := true))
where
  getPositions (stx : Syntax) : Option (String.Pos.Raw × String.Pos.Raw × String.Pos.Raw) := do
    let pos ← stx.getPos? (canonicalOnly := true)
    let tailPos ← stx.getTailPos? (canonicalOnly := true)
    let trailingPos ← stx.getTrailingTailPos? (canonicalOnly := true)
    return (pos, tailPos, trailingPos)

/--
Runs parser `p` on `ictx` from `pos` to the end of the input, after skipping whitespace, as
`runParserCategory` does for a category from the start.  Returns the syntax, or the errors with
their positions.

*Missing upstream:* would belong in `Lean/Parser/Extension.lean`, next to `runParserCategory`.  That
function parses only a syntax category, only from the start of its input, and without the namespace
and `open`s of a module context.  A tactic sequence is not a category, and text inserted into a
document has to be parsed at its offset there.
-/
def runParserAt (p : Parser.Parser) (ictx : Parser.InputContext)
    (pmctx : Parser.ParserModuleContext) (pos : String.Pos.Raw) :
    Except (Array (String.Pos.Raw × String)) Syntax :=
  let s := (Parser.andthenFn Parser.whitespace p.fn).run ictx pmctx
    (Parser.getTokenTable pmctx.env) { Parser.mkParserState ictx.inputString with pos }
  let s := if s.allErrors.isEmpty && !ictx.atEnd s.pos then s.mkError "end of input" else s
  if s.allErrors.isEmpty then .ok s.stxStack.back
  else .error <| s.allErrors.map fun (pos, _, e) => (pos, toString e)

/-! ## Resuming a tactic block -/

/--
A tactic state that incremental elaboration saved after a step of a tactic block, from which text
at a later position can be elaborated without elaborating the block again.
-/
structure TacticResumePoint where
  /-- The state after the step. -/
  state     : Tactic.SavedState
  /-- The elaboration context of the step: options, namespace, `open`s, and the declaration. -/
  ctxInfo   : ContextInfo
  /-- Where elaboration resumes: the start of the next step if it starts before the position, which
  then has to be elaborated again up to the position; `none` for the position itself. -/
  resumeAt? : Option String.Pos.Raw := none

namespace TacticResumePoint

/-- The start and end of `stx`, if its positions are canonical. -/
private def range? (stx : Syntax) : Option (String.Pos.Raw × String.Pos.Raw) := do
  return (← stx.getPos? (canonicalOnly := true), ← stx.getTailPos? (canonicalOnly := true))

/-- Where text goes that follows a step of a tactic sequence and precedes the next step. -/
private inductive Gap where
  /-- A new step of the sequence. -/
  | newStep
  /-- A continuation of the step. -/
  | continues
  /-- After the sequence, which it ends. -/
  | outside

/--
Classifies text at `pos`, after a step ending at `tail` of a sequence whose steps start at column
`col`, by the layout rules of `sepByIndent`.  On a later line, the text is a new step at column
`col`, a continuation of the step further right, and outside the sequence further left.  On the
step's own line, it is a new step after `;`, and otherwise a continuation.
-/
private def classifyGap (text : FileMap) (col : Nat) (tail pos : String.Pos.Raw) : Gap :=
  let p := text.toPosition pos
  let lineStart := text.lineStart p.line
  if tail < lineStart && (String.Pos.Raw.extract text.source lineStart pos).all (·.isWhitespace) then
    if p.column == col then .newStep else if col < p.column then .continues else .outside
  else if (String.Pos.Raw.extract text.source tail pos).contains ';' then .newStep
  else .continues

/-- The text and the position to look for. -/
private structure Target where
  text : FileMap
  pos  : String.Pos.Raw

/-- A step before the position, with the resume point before it. -/
private structure Prev where
  start   : String.Pos.Raw
  tail    : String.Pos.Raw
  snap    : Tactic.TacticParsedSnapshot
  before? : Option TacticResumePoint

/-- `rp?`, resuming at `start` unless it already resumes earlier. -/
private def resumingAt (rp? : Option TacticResumePoint) (start : String.Pos.Raw) :
    Option TacticResumePoint :=
  rp?.map fun rp => { rp with resumeAt? := rp.resumeAt? <|> some start }

/--
The resume point after a step starting at `start` that has finished with `fin`.  Without a saved
state and an info tree to take the context from, it is `before?`, which then elaborates the step
again.
-/
private def after (fin : Tactic.TacticFinishedSnapshot) (before? : Option TacticResumePoint)
    (start : String.Pos.Raw) : Option TacticResumePoint :=
  let ctxInfo? := fin.infoTree?.bind (·.foldInfo (fun ci _ acc => acc <|> some ci) none)
  match fin.state?, ctxInfo? with
  | some state, some ctxInfo => some { state, ctxInfo }
  | _, _ => resumingAt before? start

mutual

/--
Visits step `snap` of a sequence whose steps start at column `col`.  `best?` is the resume point
before the step, and `prev?` the step before, if it precedes the position.
-/
private partial def visitStep (t : Target) (col : Nat) (best? : Option TacticResumePoint)
    (prev? : Option Prev) (snap : Tactic.TacticParsedSnapshot) : Task (Option TacticResumePoint) :=
  let node := snap.transformed.raw
  -- The sequence ends with a snapshot without syntax.
  if node.stx.isMissing then visitGap t col best? prev? else
  match range? node.stx with
  | none => .pure none
  | some (start, tail) =>
    if t.pos < start then visitGap t col best? prev?
    -- The alternatives of `induction` and `cases`, each a sequence of its own.
    else if node.stx.isOfKind nullKind then
      let alts := snap.next.filter (·.stx?.bind (·.getPos? (canonicalOnly := true)) |>.any (· ≤ t.pos))
      match alts.back? with
      | some alt => alt.task.bind (sync := true) (visitSeq t)
      | none => .pure none
    else if t.pos ≤ tail then enterStep t best? start snap
    else node.finished.task.bind (sync := true) fun fin =>
      let prev := some { start, tail, snap, before? := best? : Prev }
      match snap.next[0]? with
      | some next => next.task.bind (sync := true) (visitStep t col (after fin best? start) prev)
      | none => visitGap t col (after fin best? start) prev

/-- Decides where the position goes if it follows `prev?` and precedes the next step. -/
private partial def visitGap (t : Target) (col : Nat) (best? : Option TacticResumePoint)
    (prev? : Option Prev) : Task (Option TacticResumePoint) :=
  match prev? with
  | none => .pure none
  | some prev => match classifyGap t.text col prev.tail t.pos with
    | .newStep => .pure best?
    | .continues => enterStep t prev.before? prev.start prev.snap
    | .outside => .pure none

/--
Looks inside step `snap`, starting at `start`, which contains the position or is continued by it,
for a later resume point than `before?`, the one before the step.
-/
private partial def enterStep (t : Target) (before? : Option TacticResumePoint)
    (start : String.Pos.Raw) (snap : Tactic.TacticParsedSnapshot) : Task (Option TacticResumePoint) :=
  let fallback := resumingAt before? start
  -- Nothing inside the step precedes a position at its start.
  if t.pos ≤ start then .pure fallback else
  match snap.transformed.raw.inner? with
  | none => .pure fallback
  | some inner => inner.task.bind (sync := true) fun first =>
    (visitSeq t first).map (sync := true) (·.orElse fun _ => fallback)

/-- Visits the sequence starting with step `first`. -/
private partial def visitSeq (t : Target) (first : Tactic.TacticParsedSnapshot) :
    Task (Option TacticResumePoint) :=
  match first.transformed.raw.stx.getPos? (canonicalOnly := true) with
  | some start => visitStep t (t.text.toPosition start).column none none first
  | none => .pure none

end

end TacticResumePoint

open TacticResumePoint in
/--
Finds the resume point for `pos` in command `cmd`: the last tactic state that the document's
incremental elaboration saved before `pos` in the tactic block containing it, asynchronously.  Waits
for the steps before `pos`, and for the inner snapshots of the step containing `pos` if `pos` is not
at its start; it reads the snapshots and cancels nothing.  Returns `none` outside the tactic block of
a `def`, `theorem`, `example` or `instance`, and before its first step.

The search follows the snapshots that `evalSepTactics` creates: from step to step through `next`,
and into the blocks nested in a step (`·`, `case`, `focus`, the alternatives of `induction`, ...)
through `inner?`.  Where text in the whitespace between two steps belongs follows the layout rules
of tactic sequences (`classifyGap`).  It reads the snapshots without their transformation
(`transformed.raw`), which only adds trailing whitespace: `TacticParsedSnapshot.applyTransform`
drops the `next` steps of the snapshot in `inner?`.

*Missing upstream:* would belong in `Lean/Elab/Tactic/BuiltinTactic.lean`, next to
`evalSepTactics`, whose snapshots it reads.  Only the elaborators know how these snapshots are
nested, and tools could use the saved states to elaborate text at a position without elaborating
the declaration again.
-/
partial def findTacticResumePoint? (text : FileMap) (cmd : CommandParsedSnapshot)
    (pos : String.Pos.Raw) : Task (Option TacticResumePoint) :=
  cmd.elabSnap.elabSnap.task.bind (sync := true) go
where
  /-- The last of `tasks` whose syntax starts at or before `pos`. -/
  lastBefore? {α} (tasks : Array (SnapshotTask α)) : Option (SnapshotTask α) :=
    tasks.filter (·.stx?.bind (·.getPos? (canonicalOnly := true)) |>.any (· ≤ pos)) |>.back?
  go (snap : DynamicSnapshot) : Task (Option TacticResumePoint) :=
    if let some defs := snap.toTyped? DefsParsedSnapshot then
      match lastBefore? (defs.defs.map (·.headerProcessedSnap)) with
      | none => .pure none
      | some header => header.task.bind (sync := true) fun
        | some { tacSnap? := some tacSnap, view, .. } =>
          tacSnap.task.bind (sync := true) fun first =>
            (visitSeq { text, pos } first).map (sync := true) (·.map fun rp =>
              { rp with ctxInfo := { rp.ctxInfo with parentDecl? := view.declName } })
        | _ => .pure none
    -- For example `set_option … in theorem …`.
    else if let some expanded := snap.toTyped? Command.MacroExpandedSnapshot then
      match lastBefore? expanded.next with
      | some next => next.task.bind (sync := true) go
      | none => .pure none
    else .pure none

end LeanTs.Upstream
