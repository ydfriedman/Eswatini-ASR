# Chunks v4

`chunks_v3` with superseded guidance removed. It is generated: do not edit it by hand. Rebuild it with
`python3 ../supersession/apply_supersession.py`; the decisions and the reasons for each are in `../supersession/`.

- **Passages:** 3,165 (3,200 in v3). 35 superseded passages are omitted and 95 have specific superseded sentences or
  table rows removed.
- **Fields:** the same as v3.
  - For edited passages, `embed_text` is updated to match.
  - `html` is cleared on edited tables (the app does not use it).
  - Neighbour links skip omitted passages.
- **Index:** use this file instead of `chunks_v3/chunks.jsonl` and let the app rebuild its index
  (see `../supersession/README.md`).
