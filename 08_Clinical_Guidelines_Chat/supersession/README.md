# Superseded guidance removed from the chatbot's index

The ten guideline documents disagree in places because some are newer than others. The chatbot retrieved the old and
the new rule side by side, and often answered with the old one. This folder removes the superseded statements
from the passages the chatbot searches, and records each removal with the newer rule that replaces it.

- `decisions.jsonl`: the decisions, one per line. These are the source of truth.
- `apply_supersession.py`: builds `../chunks_v4/chunks.jsonl` from `../chunks_v3/chunks.jsonl` and the decisions.
  It also writes `REVIEW.md`.
- `REVIEW.md`: every decision in readable form, for the guideline team to check.

## Rules

1. **Which document wins** (agreed with the project owner on 6 Dec 2026):
   - the 2024 HIV Amendment over the 2022 HIV guidelines;
   - TB 2025 and PrEP 2025 over the 2022 HIV guidelines (and over the Amendment) on their own topics;
   - the 2026 STI/viral hepatitis guideline (still a draft, treated as in force) over the 2022 HIV guidelines on
     STIs and hepatitis;
   - the 2025 NCD/mental health guideline over the 2022 HIV guidelines on NCDs.

   The HIV programme's own rules (for example CrAg screening thresholds) follow the Amendment even where TB 2025
   reprints an older WHO table; these cases are flagged below.
2. **Only conflicts are removed.** Old text that agrees with the newer guideline, or covers something the newer one
   does not address, stays.
3. **Nothing is added or reworded.**
   - Whole passages are omitted only when all their rule content is superseded.
   - Otherwise only the exact superseded sentences or table rows are removed (`remove_text`), and the rest of the
     passage stays searchable.
4. **Every removal names a replacement passage** (`replaced_by`) that stays in the index. The build stops if a
   replacement is itself omitted.
5. **Duplicates:** a decision applies to every part of a table that shares the same text.

## Scope of the review

- **2022 HIV guidelines:** all 707 passages were read chapter by chapter, against:
  - the whole 2024 Amendment;
  - the PrEP 2025 chapters on oral PrEP, the ring, eligibility, initiation, follow-up and refills;
  - the TB 2025 chapters on screening, diagnosis, LF-LAM, DS-TB monitoring, childhood TB, TB/HIV and TPT;
  - the STI/VH 2026 hepatitis B and gonorrhoea treatment sections;
  - the NCD 2025 diabetes, hypertension and psychiatry sections.
- **2024 Amendment:** its PrEP dispensing rows were checked against PrEP 2025.
- **Not reviewed for supersession:**
  - FP 2021, ANC (undated) and the UNAIDS linkages SOP: there is no newer guideline on their topics, or no date to
    decide precedence;
  - the Mental Health Desk Guide 2022 against NCD 2025: compared at the level of depression, anxiety and suicide
    management, with no conflicting rules found.

## Result (`python3 apply_supersession.py`)

- **Decisions:** 80 in total.
  - 25 omit whole passages (35 chunk records including duplicate parts).
  - 55 remove specific sentences or rows (95 chunk records).
  - 53 are high confidence and 27 medium.
- **Chunks:** 3,200 → 3,165.

Retrieval check with the recorded planner queries for all 188 benchmark questions (same app, patches 01-08;
edited passages keep their old vectors until the index is rebuilt):
- **Before:** 74 questions (39%) had at least one passage carrying a superseded rule in the model's context (137
  passages). **After:** none.
- **Coverage:** routing is unchanged. Gold-passage coverage is unchanged within noise: any gold 134 → 132, every
  gold 57 → 59.
- **Q080 (DR-TB contact TPT):** it now receives the TB 2025 table it needs.
- **Q001/Q100 (HIVST consent):** the only "16 years" left in context is the Amendment's "reduced from 16 years to
  12 years".

## For the guideline team (inconsistencies in the newer documents themselves)

- **TB 2025 Table 58** gives 3HP for "≥12 years and ≥25 kg" in one row and "<14 years or <30 kg → 6H" in the next.
  The 2024 Amendment changed the threshold to >14 years and 30 kg.
- **TB 2025 Table 52 (AHD package)** reprints the WHO table with CrAg and fluconazole at CD4 ≤100 (≤200 "may be
  considered"). The Amendment made CD4 ≤200 the rule, so those rows were removed here.
- **STI/VH 2026 draft:** gonorrhoea is ceftriaxone 1 g in Table 4, but the MSM proctitis section prints 250 mg (text)
  and 500 mg (flowchart).
- **PrEP 2025:** Table 13 says creatinine at the one-month visit; Table 17 says once at or within three months of
  initiation.
- **The Amendment's paediatric HIV screening tool** (children 2-11) is in its annex, which is not in the chatbot's
  documents. The 2022 tool is kept with its age range removed.

## Deploying

1. Replace the app's chunk file with `chunks_v4/chunks.jsonl`. The app reads `chunks_v3/chunks.jsonl` (`CHUNKS_FILE`
   in `app.py`), so either copy the new file there or change that path.
2. Restart the app. `build_index()` sees the changed fingerprint and re-embeds all chunks: a few minutes on a GPU
   server, about 12 minutes on CPU.
3. To change a decision, edit `decisions.jsonl` and re-run `apply_supersession.py`. To undo everything, point the app
   back at `chunks_v3`.
