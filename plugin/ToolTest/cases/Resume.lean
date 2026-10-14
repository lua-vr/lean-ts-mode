-- After the first step of a tactic block, attempts start from the state saved after the step
-- before the position.  `elaboratedFrom` shows where elaboration started.

-- The saved state has the declaration's universe names.
theorem t {α : Type u} (a : α) : a = a := by
  skip
  rfl
--^ $/lean-ts/tryTactics: {"tactics": ["have h : (α : Type u) = α := rfl\nrfl"]}

-- RESET
-- Section variables that the theorem includes are in its goal; the others are unknown, as in the
-- file.
section
variable (n : Nat) (h : n = 1) (k : Nat)
include h
theorem s : n = 1 := by
  skip
  exact h
--^ $/lean-ts/tryTactics: {"tactics": ["exact h", "have : k = k := rfl\nexact h"]}
end

-- RESET
-- The options of `set_option … in` apply.
set_option pp.all true in
example : 1 + 1 = 2 := by
  skip
  rfl
--^ $/lean-ts/tryTactics: {"tactics": ["skip"]}

-- RESET
-- In a nested block, from the state after the nested step before the position: here after
-- `intro h`, so `h` is in the goal.
example (p q : Prop) (hp : p) (hq : q) : (q → p) ∧ q := by
  constructor
  · skip
    intro h
    exact hp
  --^ $/lean-ts/tryTactics: {"tactics": ["exact hp", "skip"]}
  · exact hq

-- RESET
-- In an alternative of `induction`, from the state saved in it.
example (n : Nat) : n + 0 = n := by
  induction n with
  | zero => rfl
  | succ n ih =>
    skip
    omega
  --^ $/lean-ts/tryTactics: {"tactics": ["rfl", "skip"]}

-- RESET
-- In a block without saved states, from the start of the step containing it.
example (p q : Prop) (hp : p) (hq : q) : p ∧ q := by
  skip
  have h : p ∧ q := by
    constructor
    exact hp
  --^ $/lean-ts/tryTactics: {"tactics": ["exact hq", "exact hp"]}
    exact hq
  exact h

-- RESET
-- Within a line, the attempt replaces the rest of it, and the step is elaborated from its start.
-- The attempt's later lines are indented to its column.
example (p q : Prop) (hp : p) (hq : q) : p ∧ q := by
  skip
  constructor <;> skip
                --^ $/lean-ts/tryTactics: {"tactics": ["first\n| exact hp\n| exact hq", "exact hq"]}
  all_goals assumption

-- RESET
-- In the whitespace after a step, the attempt is a new step at the column of its block, and a
-- continuation of the step further right.
example (p q : Prop) (hp : p) (hq : q) : p ∧ q := by
  constructor
  · skip
    -- continues the `·` block
  --^ $/lean-ts/tryTactics: {"tactics": ["exact hp", "exact hq"]}
  -- a new step of the outer block
--^ $/lean-ts/tryTactics: {"tactics": ["exact hp", "exact hq"]}
  exact hq
