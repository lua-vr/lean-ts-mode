example (p q : Prop) (hp : p) (hq : q) : p ∧ q := by
  constructor
--^ $/lean-ts/tryTactics: {"tactics": ["constructor\n· exact hp\n· exact hq", "have h : p ∧ q := by\n  constructor\n  · exact hp\n  · exact hq\nexact h", "exact (", "constructor\n· exact hp\n· exact hp"]}
  exact hp
  exact hq
