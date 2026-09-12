import Lean.Server.FileWorker.RequestHandling

/-!
# `$/lean-ts/tryTactics`

Runs several tactic scripts at one position of a document, in parallel, without editing it.

Each attempt starts from the goals that `$/lean/plainGoal` would show at the position, taken
from the info tree of the elaborated snapshot.  Attempts run on dedicated threads, each in
its own copy of the elaboration state, and the request answers once all of them are done.

Differences from elaborating the text in place:
* the goal is chosen by `findGoalsAt?`, not by where the parser would put the text;
* elaborator state that the info tree does not record (pending synthetic metavariables,
  the next macro scope) starts fresh;
* linters do not run.
-/

open Lean Elab Server Lsp RequestM

namespace LeanTs.TryTactics

-- todo: add a list of additional imports

structure Params where
  textDocument   : TextDocumentIdentifier
  position       : Lsp.Position
  /-- Tactic scripts; each may span several lines, indented relative to its first line. -/
  tactics        : Array String
  /-- Per attempt, in thousands as in `set_option maxHeartbeats`; defaults to the option in
  effect at the position. -/
  maxHeartbeats? : Option Nat := none
  deriving FromJson, ToJson

instance : FileSource Params := ⟨fun p => fileSource p.textDocument⟩

structure AttemptMessage where
  severity  : String
  /-- 0-based line and codepoint column, relative to the attempt's text. -/
  line      : Nat
  character : Nat
  message   : String
  deriving FromJson, ToJson

structure Attempt where
  tactic   : String
  messages : Array AttemptMessage
  /-- Remaining goals; `none` if the attempt failed with an error. -/
  goals?   : Option (Array String)
  deriving FromJson, ToJson

structure Result where
  goalsBefore : Array String
  attempts    : Array Attempt
  deriving FromJson, ToJson

-- todo: add benchmarks to test improvements

-- todo: how it plays with incremental elaboration? could a elaboration state saved just before the insertion point, inside the tactic, be used?

-- todo: instead of doing this, parse and append the syntax itself?

/-- `by` followed by `tac`, indented so that its lines form one tactic sequence. -/
private def wrap (tac : String) : String :=
  "by\n" ++ "\n".intercalate (tac.trimAscii.copy.splitOn "\n" |>.map ("  " ++ ·))

private def severityName : MessageSeverity → String
  | .error => "error" | .warning => "warning" | .information => "information"

-- todo: instead of this, save position info in the parsed syntax, relative to the string the model sent, and perhaps report it in a pretty way, with the line itself and a marker for the column

/-- Line 1 of the wrapped text is `by`; the attempt's lines are indented by two. -/
private def unwrapPos (line column : Nat) : Nat × Nat := (line - 2, column - 2)

private def toAttemptMessage (m : Message) : IO AttemptMessage := do
  let (line, character) := unwrapPos m.pos.line m.pos.column
  return { severity := severityName m.severity, line, character,
           message := (← m.data.toString).trimAscii.copy }

/-- A parse error from `runParserCategory`, of the form `<file>:<line>:<column>: <message>`. -/
private def parseErrorMessage (e : String) : AttemptMessage :=
  match e.splitOn ":" with
  | _ :: l :: c :: rest@(_ :: _) =>
    let (line, character) := unwrapPos l.toNat! c.toNat!
    { severity := "error", line, character, message := (":".intercalate rest).trimAscii.copy }
  | _ => { severity := "error", line := 0, character := 0, message := e }

/-- Elaborate `tac` against `goals`, starting from `ci` with metavariable context `mctx`. -/
def runAttempt (ci : ContextInfo) (mctx : MetavarContext) (goals : List MVarId)
    (maxHeartbeats : Nat) (cancelTk? : Option IO.CancelToken) (tac : String) :
    IO Attempt := do
  let src := wrap tac
  let env := ci.env.setExporting false
  let stx ← match Parser.runParserCategory env `term src "<attempt>" with
    | .ok stx => pure stx
    | .error e => return { tactic := tac, goals? := none, messages := #[parseErrorMessage e] }
  let opts := Elab.async.set ci.options false
  -- `tryCatchRuntimeEx`, since `try` lets runtime exceptions such as heartbeat timeouts escape.
  let run : Tactic.TacticM (Option (List MVarId)) :=
    tryCatchRuntimeEx
      (do
        Tactic.evalTactic stx[1]
        Term.synthesizeSyntheticMVarsNoPostponing
        return some (← Tactic.getUnsolvedGoals))
      fun ex => do
        if isAbortTacticException ex then
          return some (← Tactic.getUnsolvedGoals)
        logException ex
        return none
  let x : MetaM Attempt := do
    let goals? ← Term.TermElabM.run' (ctx := { declName? := ci.parentDecl? }) <|
      run.run { elaborator := .anonymous } |>.run' { goals }
    let goals? ← goals?.mapM fun gs => gs.toArray.mapM fun g => return toString (← Meta.ppGoal g)
    let messages ← (← Core.getMessageLog).toList.toArray.mapM (toAttemptMessage ·)
    return { tactic := tac, goals?, messages }
  let ctx : Core.Context := {
    fileName := "<attempt>", fileMap := FileMap.ofString src, options := opts
    currNamespace := ci.currNamespace, openDecls := ci.openDecls
    maxRecDepth := maxRecDepth.get opts, maxHeartbeats, cancelTk? }
  -- The info tree does not record the frontend's next macro scope; start far above any the
  -- file has used, so hygienic names introduced here cannot coincide with ones in the goal.
  let s : Core.State := { env, ngen := ci.ngen, nextMacroScope := firstFrontendMacroScope + 2^40 }
  (·.1.1) <$> (x.run {} { mctx }).toIO ctx s

def handle (p : Params) : RequestM (RequestTask Result) := do
  let doc ← readDoc
  let rc ← read
  let pos := doc.meta.text.lspPosToUtf8Pos p.position
  bindTaskCostly (FileWorker.findGoalsAt? doc pos) fun
    | none | some [] => throw <| .invalidParams "no tactic goals at this position"
    | some ({ ctxInfo := ci, tacticInfo := ti, useAfter, .. } :: _) => do
      let (mctx, goals) := if useAfter then (ti.mctxAfter, ti.goalsAfter)
        else (ti.mctxBefore, ti.goalsBefore)
      let maxHeartbeats := p.maxHeartbeats?.map (· * 1000) |>.getD (Core.getMaxHeartbeats ci.options)
      let cancelTk? := some rc.cancelTk.cancelledByCancelRequest
      let goalsBefore ← { ci with mctx }.runMetaM {} do
        goals.toArray.mapM fun g => return toString (← Meta.ppGoal g)
      let tasks ← p.tactics.toList.mapM fun tac =>
        IO.asTask (prio := .dedicated) (runAttempt ci mctx goals maxHeartbeats cancelTk? tac)
      let t ← BaseIO.mapTasks (tasks := tasks) fun rs => pure <| Except.ok {
        goalsBefore
        attempts := (p.tactics.toList.zip rs).toArray.map fun
          | (_, .ok a) => a
          | (tac, .error e) => { tactic := tac, goals? := none,
                                 messages := #[{ severity := "error", line := 0, character := 0,
                                                 message := toString e }] } }
      return ⟨t⟩

builtin_initialize
  registerLspRequestHandler "$/lean-ts/tryTactics" Params Result handle

end LeanTs.TryTactics
