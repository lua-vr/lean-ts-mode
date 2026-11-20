import Lean.Server.FileWorker.RequestHandling
import ToolPlugin.Upstream

/-!
# `$/lean-ts/tryTactics`

Runs several tactic scripts or commands at one position of a document, in parallel, without editing
the document or touching its elaboration.

Each attempt is elaborated as if the document's text ended with the attempt at the position, on a
thread of its own and in its own copy of a state that the document's elaboration saved before the
position.  Which state depends on the position:
* In the tactic block of a declaration, after its first step, the attempt starts from the last
  tactic state that the document's incremental elaboration saved before the position (see
  `findTacticResumePoint?`).  The text from that state to the position, usually none, is parsed and
  elaborated again, followed by the attempt.  The request waits until the document has elaborated
  the steps before the position.
* Elsewhere, the commands of the text are elaborated one by one from the start of the command
  containing the position; at column 0 after the command, from its end, so that attempts are
  commands.

Nothing after the attempt is elaborated: neither the rest of an enclosing tactic block, nor linters
or the kernel check in a tactic block.

`Elab.async` is off for the attempts, so that each runs entirely on its thread, whose heartbeats
are then those of the attempt.

With additional imports, the request runs in a child file worker, started with the worker's own
command line, on the document with the imports added to its header.  A process can import only
once, so the child elaborates the document up to the position again before the attempts.
-/

open Lean Elab Server Lsp RequestM Language Lean.Language.Lean LeanTs.Upstream

namespace LeanTs.TryTactics

def method := "$/lean-ts/tryTactics"

structure Params where
  textDocument   : TextDocumentIdentifier
  position       : Lsp.Position
  /-- Tactic scripts or commands; each may span several lines, indented relative to its first
  line. -/
  tactics        : Array String
  /-- In thousands, as in `set_option maxHeartbeats`; defaults to the option in effect at the
  position.  In a tactic block it limits each attempt, together with the text elaborated again
  before it; elsewhere the elaboration of the command. -/
  maxHeartbeats? : Option Nat := none
  /-- Modules to add to the header, such as `Mathlib.Topology.Basic`, or whole header commands
  such as `public import Foo`; Lake builds them if needed.  The position must be after the
  header. -/
  imports?       : Option (Array String) := none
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
  tactic     : String
  /-- The messages from the position on, linter warnings and `#check` output included, and at `0:0`
  those on syntax that starts before the position and extends into the attempt, such as a timeout
  of the enclosing `by`; not `unsolved goals` there, nor silent ones. -/
  messages   : Array AttemptMessage
  /-- The goals the goal view shows at the end of the attempt, so after a failing tactic those
  before it; absent if there are none, as outside a tactic block, and if the attempt does not parse
  in a tactic block. -/
  goals?     : Option (Array String)
  /-- The heartbeats used to parse and elaborate the attempt, together with the text elaborated
  again before it; not in thousands, unlike `maxHeartbeats`.  Printing the messages and goals is
  not counted. -/
  heartbeats : Nat
  deriving FromJson, ToJson

structure Result where
  /-- Where the elaboration of the attempts started: the position itself, an earlier step of its
  tactic block, or the start of the command containing it. -/
  elaboratedFrom : Lsp.Position
  attempts       : Array Attempt
  deriving FromJson, ToJson

-- todo: add benchmarks to test improvements

private def severityName : MessageSeverity → String
  | .error => "error" | .warning => "warning" | .information => "information"

/-- The goals of the results of `goalsAt?`, printed as `$/lean/plainGoal` prints them. -/
private def ppGoalsAt (rs : List GoalsAtResult) : IO (Array String) := do
  let mut out := #[]
  for { ctxInfo := ci, tacticInfo := ti, useAfter, .. } in rs do
    let ci := { ci with mctx := if useAfter then ti.mctxAfter else ti.mctxBefore }
    let goals := if useAfter then ti.goalsAfter else ti.goalsBefore
    out := out ++ (← ci.runMetaM {} <| goals.toArray.mapM fun g => return toString (← Meta.ppGoal g))
  return out

private def errorAttempt (tac message : String) : Attempt :=
  { tactic := tac, goals? := none, heartbeats := 0,
    messages := #[{ severity := "error", line := 0, character := 0, message }] }

/--
The text of attempt `tac` to insert at `pos` of `text`.  Its lines after the first are indented
like the text before `pos` on its line if that is blank, and to the column of `pos` otherwise; so
the column of a position in the attempt is relative to `pos` on every line.
-/
private def indentAttempt (text : FileMap) (pos : String.Pos.Raw) (tac : String) : String :=
  let column := (text.toPosition pos).column
  let linePrefix := String.Pos.Raw.extract text.source (text.lineStart (text.toPosition pos).line) pos
  let indent := if linePrefix.all Char.isWhitespace then linePrefix else "".pushn ' ' column
  match tac.trimAscii.copy.splitOn "\n" with
  | [] => ""
  | line :: lines => "\n".intercalate (line :: lines.map (indent ++ ·))

/--
Document `doc` with its text after `pos` replaced by attempt `tac`, and the end of the attempt.  A
newline follows the attempt; it puts the end of the attempt into the trailing whitespace of its
last token, where `goalsAt?` shows the goals after it.
-/
private def insertAttempt (doc : DocumentMeta) (pos : String.Pos.Raw) (tac : String) :
    DocumentMeta × String.Pos.Raw :=
  let src := String.Pos.Raw.extract doc.text.source 0 pos ++ indentAttempt doc.text pos tac
  ({ doc with text := .ofString (src ++ "\n") }, src.rawEndPos)

-- todo: report positions in a pretty way, with the line itself and a marker for the column

/--
The messages of an attempt inserted at `ins` of `text` and ending at `endPos`, from `msgs`, with
positions relative to `ins`.
-/
private def attemptMessages (msgs : List Message) (text : FileMap) (ins : Lean.Position)
    (endPos : String.Pos.Raw) : IO (Array AttemptMessage) := do
  let before (a b : Lean.Position) := a.line < b.line || (a.line == b.line && a.column < b.column)
  -- Messages at the end of the input, after the newline that follows the attempt, are placed at
  -- the end of the attempt.
  let endPosition := text.toPosition endPos
  let mut messages := #[]
  -- Silent messages, such as "Goals accomplished!", only repeat the goals reported with them.
  for m in msgs.filter (!·.isSilent) do
    let message := (← m.data.toString).trimAscii.copy
    let severity := severityName m.severity
    if !before m.pos ins then
      let pos := if before endPosition m.pos then endPosition else m.pos
      messages := messages.push
        { severity, line := pos.line - ins.line, character := pos.column - ins.column, message }
    -- A message on syntax that starts before the attempt and extends into it, such as a timeout
    -- reported for the enclosing `by`, is placed at the start of the attempt.  Not `unsolved
    -- goals`, which only repeats the goals reported with them.
    else if m.endPos.any (before ins ·) && !message.startsWith "unsolved goals" then
      messages := messages.push { severity, line := 0, character := 0, message }
  return messages

/-- `s` with `f` applied to the options of its innermost scope. -/
private def modifyOptions (s : Command.State) (f : Options → Options) : Command.State :=
  match s.scopes with
  | scope :: scopes => { s with scopes := { scope with opts := f scope.opts } :: scopes }
  | [] => s

/-! ## In a tactic block -/

/--
Elaborates attempt `tac` inserted at `pos` of document `doc` from the saved tactic state of `rp`:
parses the text from where `rp` resumes as a tactic sequence and runs it on the state's goals.
-/
def resumeAttempt (doc : DocumentMeta) (rp : TacticResumePoint) (pos : String.Pos.Raw)
    (maxHeartbeats? : Option Nat) (cancelTk : IO.CancelToken) (tac : String) : IO Attempt := do
  let start ← IO.getNumHeartbeats
  let (newDoc, endPos) := insertAttempt doc pos tac
  let text := newDoc.text
  let ins := doc.text.toPosition pos
  let ci := rp.ctxInfo
  let s := rp.state
  let ictx := newDoc.mkInputContext
  let pmctx := {
    env := s.term.«meta».core.env, options := ci.options
    currNamespace := ci.currNamespace, openDecls := ci.openDecls }
  let stx ← match runParserAt Parser.Tactic.tacticSeq ictx pmctx (rp.resumeAt?.getD pos) with
    | .ok stx => pure stx
    | .error errs =>
      let messages ← attemptMessages (errs.toList.map fun (p, data) =>
        { fileName := ictx.fileName, pos := text.toPosition p, data }) text ins endPos
      return { tactic := tac, goals? := none, messages,
               heartbeats := (← IO.getNumHeartbeats) - start }
  let opts := Elab.async.set ci.options false
  -- `tryCatchRuntimeEx`, since `try` lets runtime exceptions such as heartbeat timeouts escape.
  let run : Tactic.TacticM Unit :=
    tryCatchRuntimeEx
      (do
        if (← Tactic.getUnsolvedGoals).isEmpty then Tactic.evalTactic stx
        else Tactic.withMainContext (Tactic.evalTactic stx))
      fun ex => unless isAbortTacticException ex do logException ex
  let x : MetaM Unit :=
    discard <| Term.TermElabM.run (ctx := { declName? := ci.parentDecl? }) (s := s.term.«elab») <|
      run.run { elaborator := .anonymous } |>.run' s.tactic
  let ctx : Core.Context := {
    fileName := ictx.fileName, fileMap := text, options := opts
    currNamespace := ci.currNamespace, openDecls := ci.openDecls
    maxRecDepth := maxRecDepth.get opts, cancelTk? := some cancelTk
    maxHeartbeats := maxHeartbeats?.map (· * 1000) |>.getD (Core.getMaxHeartbeats opts) }
  -- The saved state, without the messages, info trees and traces of the step that saved it.
  let st : Core.State := { s.term.«meta».core.toState with
    messages := {}, infoState := {}, traceState := {}, snapshotTasks := #[] }
  let (_, st) ← (x.run {} s.term.«meta».«meta»).toIO ctx st
  let heartbeats := (← IO.getNumHeartbeats) - start
  let messages ← attemptMessages st.messages.toList text ins endPos
  let cci : CommandContextInfo := {
    env := st.env, fileMap := text, options := opts, ngen := st.ngen
    currNamespace := ci.currNamespace, openDecls := ci.openDecls }
  let rs := st.infoState.trees.toList.flatMap fun t =>
    (InfoTree.context (.commandCtx cci) (t.substitute st.infoState.assignment)).goalsAt? text endPos
  let goals? ← if rs.isEmpty then pure none else some <$> ppGoalsAt rs
  return { tactic := tac, messages, goals?, heartbeats }

/-! ## Elsewhere -/

/--
Elaborates attempt `tac` inserted at `pos` of document `doc` command by command, as the language
processor does, starting in the parser and command states `parserState` and `cmdState`; but on the
current thread, and without reporting anything before the end.
-/
def elabCommandsAttempt (doc : DocumentMeta) (parserState : Parser.ModuleParserState)
    (cmdState : Command.State) (pos : String.Pos.Raw) (cancelTk : IO.CancelToken) (tac : String) :
    IO Attempt := do
  let start ← IO.getNumHeartbeats
  let (newDoc, endPos) := insertAttempt doc pos tac
  let text := newDoc.text
  let ictx := newDoc.mkInputContext
  -- Without the per-command state of the command before, as in `doElab` of the language processor.
  let stateRef ← IO.mkRef <| modifyOptions (f := (Elab.async.set · false)) { cmdState with
    messages := {}, traceState := {}, snapshotTasks := #[], codeQualityEntryTasks := #[]
    infoState := { enabled := true } }
  let mut parserState := parserState
  let mut msgs : MessageLog := {}
  let mut trees : Array InfoTree := #[]
  let mut cmds : Array Syntax := #[]
  repeat
    if ← cancelTk.isSet then break
    let scope := (← stateRef.get).scopes.head!
    let beginPos := parserState.pos
    let (stx, ps, parseMsgs) := Parser.parseCommand ictx
      { env := (← stateRef.get).env, options := scope.opts
        currNamespace := scope.currNamespace, openDecls := scope.openDecls }
      parserState {}
    parserState := ps
    cmds := cmds.push stx
    let cmdCtx : Command.Context := {
      fileName := ictx.fileName, fileMap := text, cmdPos := beginPos
      snap? := none, cancelTk? := some cancelTk }
    let act : Command.CommandElabM Unit := do
      Command.elabCommandTopLevel stx
      if Parser.isTerminalCommand stx then
        Command.runModuleLintersAsync cmds
    let (output, _) ←
      IO.FS.withIsolatedStreams (isolateStderr := Core.stderrAsMessages.get scope.opts) do
        EIO.toBaseIO (Command.withLoggingExceptions act cmdCtx stateRef)
    -- `elabCommandTopLevel` clears the messages and info trees of the command before.
    let s ← stateRef.get
    msgs := msgs ++ parseMsgs ++ s.messages
    unless output.isEmpty do
      msgs := msgs.add {
        fileName := ictx.fileName, severity := .information
        pos := text.toPosition beginPos, data := output }
    trees := trees ++ (← IO.wait s.infoState.substituteLazy).trees.toArray
    if Parser.isTerminalCommand stx then break
  -- With `Elab.async` off, the snapshot tasks left only wrap finished work, such as the silent
  -- "Goals accomplished!" messages.
  let tree := SnapshotTree.mk { diagnostics := .empty } (← stateRef.get).snapshotTasks
  discard <| IO.wait (← tree.waitAll)
  let heartbeats := (← IO.getNumHeartbeats) - start
  let snaps := tree.getAll
  msgs := snaps.foldl (· ++ ·.diagnostics.msgLog) msgs
  trees := trees ++ snaps.filterMap (·.infoTree?)
  let messages ← attemptMessages msgs.toList text (doc.text.toPosition pos) endPos
  let rs := trees.toList.flatMap (·.goalsAt? text endPos)
  let goals? ← if rs.isEmpty then pure none else some <$> ppGoalsAt rs
  return { tactic := tac, messages, goals?, heartbeats }

/-! ## With additional imports -/

/-- The header line for `imp`, a module name or a whole header command. -/
private def importLine (imp : String) : String :=
  let imp := imp.trimAscii.copy
  if ["import ", "public ", "meta ", "private "].any (imp.startsWith ·) then imp else "import " ++ imp

/--
The source of `text` with the header lines for `imports` added at the start of the line after
header `header`, or at the start of the file, and the 0-based line where they start.
-/
private def addImports (text : FileMap) (header : Syntax) (imports : Array String) :
    String × Nat :=
  let lines := String.join (imports.toList.map (importLine · ++ "\n"))
  match header.getTailPos? with
  | none => (lines ++ text.source, 0)
  | some tail =>
    let line := (text.toPosition tail).line
    let next := text.lineStart (line + 1)
    -- A header on the last line, without a newline after it.
    let sep := if tail < next then "" else "\n"
    (String.Pos.Raw.extract text.source 0 next ++ sep ++ lines ++
      String.Pos.Raw.extract text.source next text.source.rawEndPos, line)

/-- The arguments of the running file worker, `--worker … <uri>`, from `/proc/self/cmdline`. -/
private def workerArgs : IO (Array String) := do
  let args := (← IO.FS.readFile "/proc/self/cmdline").splitOn "\x00" |>.toArray
  -- Without the program, and the empty string after the final NUL.
  let args := args.extract 1 (args.size - 1)
  unless args[0]? == some "--worker" do
    throw <| IO.userError "additional imports need a file worker started as `lean --worker`"
  return args

/-- The result of request `id` from `h`, skipping other messages. -/
private partial def readResult (h : IO.FS.Stream) (id : JsonRpc.RequestID) :
    IO (Except RequestError Json) := do
  match ← h.readLspMessage with
  | .response id' r => if id' == id then return .ok r else readResult h id
  | .responseError id' code message _ =>
    if id' == id then return .error { code, message } else readResult h id
  | _ => readResult h id

/--
Sends request `p` for document `doc`, with source `src`, to a child file worker, with the position
moved down by `shift` lines; moves the result back up.  Kills the child when done or when
`cancelTk` is set.
-/
private def runInChild (initParams : InitializeParams) (doc : DocumentMeta) (src : String)
    (shift : Nat) (cancelTk : IO.CancelToken) (p : Params) : IO (Except RequestError Result) := do
  let child ← IO.Process.spawn {
    cmd := (← IO.appPath).toString, args := ← workerArgs
    stdin := .piped, stdout := .piped, stderr := .null }
  let done ← IO.mkRef false
  cancelTk.onSet do
    -- `onSet` also runs its action when the token is dropped.
    if (← cancelTk.isSet) && !(← done.get) then discard <| child.kill.toBaseIO
  try
    let stdin := IO.FS.Stream.ofHandle child.stdin
    let stdout := IO.FS.Stream.ofHandle child.stdout
    stdin.writeLspRequest ⟨0, "initialize", initParams⟩
    stdin.writeLspNotification ⟨"textDocument/didOpen", {
      textDocument := { uri := doc.uri, languageId := "lean", version := doc.version, text := src }
      dependencyBuildMode? := some .once : LeanDidOpenTextDocumentParams }⟩
    let position := { p.position with line := p.position.line + shift }
    stdin.writeLspRequest ⟨1, method, { p with position, imports? := none }⟩
    match ← readResult stdout 1 with
    | .error e => return .error e
    | .ok r => match fromJson? (α := Result) r with
      | .error e => return .error <| .internalError s!"invalid result from the child worker: {e}"
      | .ok r =>
        let start := r.elaboratedFrom
        return .ok { r with elaboratedFrom := { start with line := start.line - shift } }
  finally
    -- Killing an exited child is harmless until it has been waited for.
    done.set true
    discard <| child.kill.toBaseIO
    discard <| child.wait.toBaseIO

/-- The error messages of the header of `initSnap` if it failed, after waiting for its processing. -/
private def headerErrors? (initSnap : InitialSnapshot) : IO (Option (List String)) := do
  let failed := match initSnap.result? with
    | none => true
    | some h => h.processedSnap.task.get.result?.isNone
  unless failed do return none
  -- With a failed header, the tree has no commands to wait for.
  let msgs := (toSnapshotTree initSnap).getAll.toList.flatMap (·.diagnostics.msgLog.toList)
  some <$> (msgs.filter (·.severity matches .error)).mapM fun m =>
    return (← m.data.toString).trimAscii.copy

/-! ## Request -/

def handle (p : Params) : RequestM (RequestTask Result) := do
  let doc ← readDoc
  let cancelTk := (← read).cancelTk.cancelledByCancelRequest
  let text := doc.meta.text
  if let some imports := p.imports?.filter (!·.isEmpty) then
    let (src, line) := addImports text doc.initSnap.stx imports
    if p.position.line < line then
      throw <| .invalidParams "additional imports need a position after the header"
    let t ← IO.asTask (prio := .dedicated) <|
      runInChild (← read).initParams doc.meta src imports.size cancelTk p
    return ⟨t.map fun | .ok r => r | .error e => .error (.ofIoError e)⟩
  let pos := text.lspPosToUtf8Pos p.position
  let collect (start : String.Pos.Raw) (tasks : List (Task (Except IO.Error Attempt))) :
      RequestM (RequestTask Result) := do
    let t ← BaseIO.mapTasks (tasks := tasks) fun (rs : List (Except IO.Error Attempt)) =>
      pure <| Except.ok {
        elaboratedFrom := text.utf8PosToLspPos start
        attempts := (p.tactics.toList.zip rs).toArray.map fun
          | (_, .ok a) => a
          | (tac, .error e) => errorAttempt tac (toString e) : Result }
    return ⟨t⟩
  let process (parserState : Parser.ModuleParserState) (cmdState : Command.State) :
      RequestM (RequestTask Result) := do
    let cmdState := p.maxHeartbeats?.elim cmdState fun n =>
      modifyOptions cmdState (maxHeartbeats.set · n)
    collect parserState.pos <| ← p.tactics.toList.mapM fun tac =>
      IO.asTask (prio := .dedicated)
        (elabCommandsAttempt doc.meta parserState cmdState pos cancelTk tac)
  bindTaskCostly (findCmdWithState? doc.initSnap text pos).asServerTask fun
    | none => do
      if let some errs ← headerErrors? doc.initSnap then
        throw <| .invalidParams <| "\n".intercalate ("the header failed" :: errs)
      throw <| .invalidParams "no command at this position"
    | some cmd =>
      bindTaskCostly (findTacticResumePoint? text cmd.cmd pos).asServerTask fun
        | some rp => do
          collect (rp.resumeAt?.getD pos) <| ← p.tactics.toList.mapM fun tac =>
            IO.asTask (prio := .dedicated) (resumeAttempt doc.meta rp pos p.maxHeartbeats? cancelTk tac)
        | none =>
          -- At column 0 after the command, attempts are commands after it.
          if (text.toPosition pos).column == 0 &&
              (cmd.cmd.stx.getTailPos? (canonicalOnly := true)).any (· < pos) then
            bindTaskCostly cmd.cmd.elabSnap.resultSnap.task.asServerTask fun result =>
              process { cmd.cmd.parserState with pos } result.cmdState
          else process cmd.parserState cmd.cmdState

builtin_initialize
  registerLspRequestHandler method Params Result handle

end LeanTs.TryTactics
