# RTX 0.8 combined material prototype

Start commit: 67ad3be152d7158bea297dba558d281bae88f457. The isolated clone was clean at start. This is a bounded uncommitted prototype, not full 0.8 integration or visual/device acceptance.

Combine only the independently tested blocks15 height/normal, pitted_rust2 height/range, and iron01_c2 metallic map candidates. Preserve all unrelated fields, calibrated blocks15 displacement, and iron fallback. Copy verified candidate DDS and ignored build dependencies into this isolated clone only; do not alter originals, replace same-path assets, or enable the BC probe.

Validate patch composition, JSON semantics, lookup/fallback, package identity and combined Catalyst execution. Refer to staging/blocks15-diagnostic-report.md, pitted-diagnostic-report.md and iron-diagnostic-report.md for limitations. iOS device performance, GPU sampling, RTX reference, other assets, lights and models remain open. No promotion or parity claim without broader evidence.
