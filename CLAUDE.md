@AGENTS.md

## Claude only

- In-repo skills: UI work loads `yuedu-ios-design`; Swift code loads `yuedu-swift`; module ownership and cross-module flow questions load `yuedu-tour`; Legado source-pack work uses `legado-compat`; feedback and crashes use `triage`.
- Codex workers never run simulator tests; Claude runs them after reading the worker's diff (following `AGENTS.md`, Build and test).
