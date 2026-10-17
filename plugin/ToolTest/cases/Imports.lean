-- With `imports`, a child worker elaborates the document with the imports added to its header.
-- `elaboratedFrom` is a position in the document.
def foo := 1

--⬑ $/lean-ts/tryTactics: {"tactics": ["#check Std.HashMap.emptyWithCapacity", "#check foo"], "imports": ["Std.Data.HashMap.Basic"]}

theorem t (n : Nat) : n = n := by
  skip
  rfl
--^ $/lean-ts/tryTactics: {"tactics": ["have : Std.HashMap Nat Nat := ∅\nrfl", "exact foo"], "imports": ["Std.Data.HashMap.Basic"]}

-- A failed import.
--⬑ $/lean-ts/tryTactics: {"tactics": ["#check foo"], "imports": ["Does.Not.Exist"]}

-- RESET
import Std.Data.HashMap.Basic
-- After an existing header, also as a whole header command.
#check Std.HashMap.emptyWithCapacity
--⬑ $/lean-ts/tryTactics: {"tactics": ["#check Std.HashSet.emptyWithCapacity"], "imports": ["import Std.Data.HashSet.Basic"]}

-- RESET
import Std.Data.HashMap.Basic
--⬑ $/lean-ts/tryTactics: {"tactics": ["#check Std.HashSet.emptyWithCapacity"], "imports": ["Std.Data.HashSet.Basic"]}
