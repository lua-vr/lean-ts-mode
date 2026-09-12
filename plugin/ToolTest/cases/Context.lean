-- Attempts see the namespaces, `open`s and options in effect at the position.
namespace A
theorem bar : 1 + 1 = 2 := rfl
end A

namespace A
example : 1 + 1 = 2 := by
  rfl
--^ $/lean-ts/tryTactics: {"tactics": ["exact bar", "exact A.bar"]}
end A

open A in
example : 1 + 1 = 2 := by
  rfl
--^ $/lean-ts/tryTactics: {"tactics": ["exact bar"]}

set_option pp.all true in
example : 1 + 1 = 2 := by
  rfl
--^ $/lean-ts/tryTactics: {"tactics": ["skip"]}

-- RESET
-- `maxHeartbeats` limits each attempt.
example : (List.range 2000).foldl (· + ·) 0 = 1999000 := by
  rfl
--^ $/lean-ts/tryTactics: {"tactics": ["decide", "skip"], "maxHeartbeats": 1}
