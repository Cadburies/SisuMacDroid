---
name: task-lifecycle
description: Use for any code change in SisuMacDroid — pick work, plan, test-first, run the gate, verify visible device behavior, and close out.
---

# Task lifecycle

1. **Orient.** Read `.ai_context/INDEX.md`. Open the one routed section and the
   source it names. Do not load the whole backlog or extra designs.
2. **Claim.** Take the lowest-numbered open GitHub issue (the one backlog), or the
   user's task. Write one line: goal, Touches (real paths), and what it does not
   touch. One agent owns the daemon transport layer or the FS extension at a
   time; do not parallelize those two.
3. **Plan.** Name the invariant and the failure mode. Check the matching row in
   `risks.md`; the order in an issue's `Depends on` is not optional.
4. **Test first** for a behavior change. Write the smallest failing test, run it,
   and confirm it fails for the missing behavior — not a typo or setup error.
5. **Implement.** Smallest change that satisfies the invariant. Keep layering:
   UI/CLI/FS → daemon API only. No transport call outside the daemon.
6. **Verify visible behavior.** For Finder/phone-visible changes, run the device
   checklist in `skills/verification/SKILL.md`. No phone attached → record it as
   unverified, not passed.
7. **Gate.** Run `./scripts/gate.sh` after the last edit. Green means exit 0 after
   that edit. On red: read, fix the cause, rerun the full gate. Never weaken a
   test. An edit after green invalidates it.
8. **Close.** Update only touched Tier A/B context and INDEX `NEXT` (≤6 lines).
   Delete resolved risk rows. Comment the gate receipt and manual evidence on
   the issue, then close it. Do not call done while red.
