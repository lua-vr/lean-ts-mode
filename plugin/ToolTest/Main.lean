import Lean.Server.Test.Runner

/-!
# Server tests for the plugin

Runs each `ToolTest/cases/<name>.lean` against `lean --server` with the plugin loaded, and
compares the output with `<name>.lean.expected.out`.

Cases use the directives of Lean's own interactive tests (`Lean.Server.Test.Runner`), plus
`--^ $/lean-ts/tryTactics: <params>`, which sends the request at the position of `^` (or of `--`,
with `⬑` instead of `^`) and prints its result, or `{"error": <message>}` if it fails.  The heartbeats
of each attempt are printed as whether they are positive.

While waiting for its response, the request reads and drops the server's notifications, among them
diagnostics; so a `collectDiagnostics` for the same version may miss some.  `Safety.lean` collects
them after an edit instead.

Usage: `lake test [-- [--update] [<name>...]]`.  `--update` overwrites the expected outputs.
Produced outputs are kept in `.lake/tooltest/`.
-/

open Lean Lsp JsonRpc Server.Test.Runner

namespace LeanTs.ToolTest

def tryTacticsMethod := "$/lean-ts/tryTactics"

/-- The result of request `id`, or its error message. -/
partial def readResult (id : RequestID) : Ipc.IpcM (Except String Json) := do
  match ← (← Ipc.stdout).readLspMessage with
  | .response id' r => if id' == id then return .ok r else readResult id
  | .responseError id' _ msg _ => if id' == id then return .error msg else readResult id
  | _ => readResult id

/-- `r` with the heartbeats of each attempt, which vary between runs, replaced by whether they are
positive. -/
def maskHeartbeats (r : Json) : Json :=
  match r.getObjValAs? (Array Json) "attempts" with
  | .error _ => r
  | .ok attempts => r.setObjVal! "attempts" <| toJson <| attempts.map fun a =>
    match a.getObjValAs? Nat "heartbeats" with
    | .ok n => a.setObjVal! "heartbeats" (toJson (n != 0))
    | .error _ => a

def processTryTactics : RunnerM Unit := do
  let s ← get
  let .ok params := Json.parse s.params
    | throw <| IO.userError s!"failed to parse {s.params}"
  let params := params
    |>.setObjVal! "textDocument" (toJson { uri := s.uri : TextDocumentIdentifier })
    |>.setObjVal! "position" (toJson s.pos)
  Ipc.writeRequest ⟨s.requestNo, s.method, params⟩
  advanceRequestNo
  let out := match ← readResult s.requestNo with
    | .ok r => maskHeartbeats r
    | .error msg => Json.mkObj [("error", msg)]
  IO.eprintln out.pretty

/-- `processLine`, handling `--^ $/lean-ts/tryTactics` directives itself.  As in
`Lean.Server.Test.Runner`, `--⬑` targets the column of `--` instead of `^`. -/
def processLine' (line : String) : RunnerM Unit := do
  let [ws, directive] := line.split "--" |>.toStringList
    | processLine line
  unless directive.front == '^' || directive.front == '⬑' do
    return ← processLine line
  let body := directive.drop 1
  let colon := body.find ':'
  let method := body.sliceTo colon |>.trimAscii |>.copy
  unless method == tryTacticsMethod do
    return ← processLine line
  let params := if h : ¬colon.IsAtEnd then body.sliceFrom (colon.next h) |>.trimAscii.copy else "{}"
  let character := if directive.front == '⬑' then ws.rawEndPos.byteIdx else (ws.rawEndPos + "--").byteIdx
  let pos : Lsp.Position := { line := (← get).lastActualLineNo, character }
  modify fun s => { s with pos, method, params }
  processTryTactics
  skipLineWithDirective

/-- Run the case `dir / name` with a server started as `lean --server --plugin=plugin`;
return what it printed.  Mirrors `Lean.Server.Test.Runner.main`. -/
def runCase (lean plugin dir : System.FilePath) (name : String) : IO String := do
  let text ← IO.FS.readFile (dir / name)
  -- A URI without the directory, so the output does not depend on where the tests live.
  let uri := s!"file:///{name}"
  let (out, _) ← IO.FS.withIsolatedStreams do
    let proc ← IO.Process.spawn {
      toStdioConfig := Ipc.ipcStdioConfig
      cmd := lean.toString
      args := #["--server", s!"--plugin={plugin}", "-DstderrAsMessages=false"]
      -- No lakefile here, so the worker does not run `lake setup-file` on the case.
      cwd := dir }
    ReaderT.run (r := proc) do
      Ipc.writeRequest ⟨0, "initialize", { capabilities := {} : InitializeParams }⟩
      let _ ← Ipc.readResponseAs 0 InitializeResult
      Ipc.writeNotification ⟨"initialized", InitializedParams.mk⟩
      let init : RunnerState := {
        uri, synced := true, versionNo := 2, rpcSessionId := none, lineNo := 0
        lastActualLineNo := 0, pos := ⟨0, 0⟩, method := "", params := "", requestNo := 1 }
      RunnerM.run (init := init) do
        for text in text.split "-- RESET" do
          Ipc.writeNotification ⟨"textDocument/didOpen", {
            textDocument := { uri, languageId := "lean", version := 1, text := text.copy }
            : DidOpenTextDocumentParams }⟩
          reset
          for line in text.split '\n' do
            processLine' line.copy
          let _ ← Ipc.collectDiagnostics (← get).requestNo uri ((← get).versionNo - 1)
          advanceRequestNo
          Ipc.writeNotification ⟨"textDocument/didClose",
            { textDocument := { uri } : DidCloseTextDocumentParams }⟩
        Ipc.shutdown (← get).requestNo
        discard <| Ipc.waitForExit
  return out

def main (args : List String) : IO UInt32 := do
  let update := args.contains "--update"
  let names := args.filter (· != "--update")
  -- The executable is `<package>/.lake/build/bin/<exe>`.
  let some pkg := (← IO.appPath).parent >>= (·.parent) >>= (·.parent) >>= (·.parent)
    | throw <| IO.userError "cannot locate the package"
  let plugin := pkg / ".lake" / "build" / "lib" /
    s!"libplugin_ServerPlugin.{if System.Platform.isOSX then "dylib" else "so"}"
  let lean := (← findSysroot) / "bin" / "lean"
  let dir := pkg / "ToolTest" / "cases"
  let producedDir := pkg / ".lake" / "tooltest"
  IO.FS.createDirAll producedDir
  let names ← if names.isEmpty then
      pure <| ((← dir.readDir).map (·.fileName) |>.filter (·.endsWith ".lean")).qsort (· < ·)
    else pure names.toArray
  let mut failed := #[]
  for name in names do
    let out ← runCase lean plugin dir name
    let expected := dir / s!"{name}.expected.out"
    let produced := producedDir / s!"{name}.produced.out"
    IO.FS.writeFile produced out
    let expectedOut ← if ← expected.pathExists then some <$> IO.FS.readFile expected else pure none
    if update then
      IO.FS.writeFile expected out
      IO.println s!"updated {name}"
    else if expectedOut == some out then
      IO.println s!"passed  {name}"
    else
      IO.println s!"FAILED  {name}"
      let diff ← IO.Process.output
        { cmd := "diff", args := #["-u", "--label", "expected", "--label", "produced",
                                   expected.toString, produced.toString] }
      IO.print diff.stdout
      failed := failed.push name
  if failed.isEmpty then return 0
  IO.println s!"{failed.size} of {names.size} cases failed"
  return 1

end LeanTs.ToolTest

def main (args : List String) : IO UInt32 := LeanTs.ToolTest.main args
