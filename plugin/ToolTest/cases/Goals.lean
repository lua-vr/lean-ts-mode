-- The goal at the position is the one each attempt starts from.
example (p q : Prop) (hp : p) (hq : q) : p ∧ q := by
  constructor
--^ $/lean-ts/tryTactics: {"tactics": ["constructor", "exact ⟨hp, hq⟩", "exact hq"]}
  exact hp
--^ $/lean-ts/tryTactics: {"tactics": ["exact hp", "exact hq", "all_goals assumption"]}
  exact hq

-- RESET
-- No tactic block at the position.
def foo : Nat := 1
--^ $/lean-ts/tryTactics: {"tactics": ["rfl"]}
