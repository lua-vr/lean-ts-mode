-- Between commands, attempts are commands, elaborated from the end of the command before.
def foo := 1

--⬑ $/lean-ts/tryTactics: {"tactics": ["#check foo", "example : foo = 1 := by\n  rfl", "example : foo = 2 := by\n  skip", "#check ("]}

-- At the start of a command, an attempt replaces it.
def bar := 2
--⬑ $/lean-ts/tryTactics: {"tactics": ["#check bar", "#check foo"]}

-- RESET
-- At column 0 after a proof, attempts are commands after it.
theorem u : True := by
  trivial
-- a comment at column 0
--⬑ $/lean-ts/tryTactics: {"tactics": ["#check u"]}

-- RESET
-- At the first step of a proof, no tactic state has been saved before it, and the declaration is
-- elaborated from its start.
theorem t {α : Type u} (a : α) : a = a := by
  rfl
--^ $/lean-ts/tryTactics: {"tactics": ["have h : (α : Type u) = α := rfl\nrfl"]}
