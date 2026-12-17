# Agent Chat M1: Dense, Fast Chat & Activity Cleanup

Date: 2026-12-11. Applies to: **Mac** (`Graftty`, `GrafttyCommandUI`, `GrafttyKit`) and **GrafttyMobile** (`GrafttyMobileKit`, `GrafttyCommandUI`).
Related performance issue: `#1028` (Remote Perf R7 — coordinate so remote token coalescing / CoW / idle polling work stays complementary).
Current spec IDs are **`AGENT-6.288`–`AGENT-6.294`**.

## Intent

Agent Chat currently wastes most of the viewport on vertical tool-call lists, leaks internal Graftty harness boilerplate into user bubbles, displays raw `file://` absolute paths with duplicate chunked reads, and feels sluggish while typing or streaming.

**Success:** on Mac, iPhone, and iPad across Codex, Antigravity, and Claude:

1. A 14–25 step tool turn (including Antigravity turns where the provider omits `turnID` and turns with interleaved short agent narration) collapses into **one compact, outcome-first line** instead of a screenful of 52pt disclosure rows.
2. User prompts display **only the user's words** — Graftty's injected managed-agent lifecycle suffix is stripped/folded cleanly out of the bubble.
3. File references in collapsed/expanded work rows display **worktree-relative paths** (or `~/` for home/skill paths, stripping `file://` prefixes) and deduplicate consecutive/repeated chunked reads (`SKILL.md ×3`).
4. Expanded command output is **height-capped** (e.g., 6–8 lines tail-first inline) with Copy and a full-output viewer, never stretching the transcript by 200 lines.
5. Typing in the composer **never rebuilds the transcript** (`@Observable` isolation), presentation rows and Markdown blocks are cached/incremental, user messages no longer perform 3× hidden text layout, and Claude transcript updates arrive via filesystem events (`DispatchSource`) instead of 1-second polling.
6. The composer uses plain labels such as Send now and Stop. Follow-ups look like ordinary user messages.

## Scope & Architecture

### 1. Turn Grouping & Activity Folding (`Sources/GrafttyKit/AgentChat/Antigravity/AntigravityChatDecoder.swift`, `Sources/GrafttyCommandUI/AgentChat/AgentChatPresentation.swift`)

- **Fix Antigravity `turnID == nil` grouping bug:**
  - In `AntigravityChatDecoder.row(step:index:trajectoryID:)` (or stateful turn tracking in `AntigravityChatSession` / `AgentChatPresentation.rows(_:)`), assign synthetic turn boundaries starting at each `.user` row so all subsequent activity items belong to that turn until the next `.user` row.
  - Additionally harden `AgentChatPresentation.rows(_:)` so consecutive activity items with matching `turnID` **or** both having `turnID == nil` merge into one activity group rather than splitting into separate rows.
- **Outcome-first compact summaries (`AgentChatPresentation.Row.makeSummary`):**
  - Prefer concise human-readable summaries of what was accomplished/checked (`Checked 4 screenshots, README, and 3 commands` or `Edited 2 files, ran tests`) instead of raw `file:///...` URIs or repetitive tool names.
  - Normalize `file://` URIs and absolute paths against the active worktree path (passing `worktreePath: String?` into presentation formatting) to produce crisp relative paths (`Resources/AppIcon.png`, `Sources/GrafttyKit/...`) or `~/...` for skills outside the worktree.
  - Deduplicate repeated chunked reads of the same file within an activity group (e.g., `design-taste-frontend/SKILL.md ×3`) and group routine Graftty housekeeping (`graftty context show/update`, skill `SKILL.md` reads) quietly inside the collapsed group summary.

### 2. Strip Injected Managed-Agent Harness Suffix from User Prompts (`Sources/GrafttyCommandUI/AgentChat/AgentChatPresentation.swift` & `AgentChatTranscriptView.swift`)

- Detect Graftty's injected managed-agent footer appended to initial prompts (`Managed agent <id>, assignment <uuid>. You are the primary agent for this worktree...` and bounded-assignment variants).
- Strip that suffix from displayed user message text so a 1-line user prompt renders as 1 line (optionally showing a tiny muted metadata indicator if needed, never an 8-line boilerplate wall).
- Preserve the raw underlying `AgentChatItem.text` intact in protocol/storage; apply stripping cleanly in presentation.

### 3. Compact Transcript Density & Capped Output (`Sources/GrafttyCommandUI/AgentChat/AgentChatTranscriptView.swift`)

- Tighten vertical rhythm (`LazyVStack` spacing `12pt` between turns, `6pt` within a turn, compact 24–28pt Mac / 36pt Mobile disclosure hit rows for collapsed work lines — preserving accessible tap targets on iOS).
- When a work group is expanded, render each step as a tight single-line row (status glyph + semantic verb + relative target + optional inline `+N -M` or duration) rather than tall multi-line stacks.
- Cap inline expanded command/tool output to a bounded scroll box (`maxHeight: 160` pt, tail-first) with **Copy** and **Full output** sheet/popover action so large 8 KB logs never hijack transcript scrolling.
- Remove the 3-copy hidden `measuredText` layout hack in `AgentChatUserMessage`: replace with single-pass line-overflow detection (or deterministic line/character measurement without triple view rendering).

### 4. Typing & Streaming Responsiveness (`Sources/GrafttyCommandUI/AgentChat/`, `Sources/GrafttyKit/AgentChat/Claude/`)

- **Isolate composer draft state from transcript rendering:**
  - Move `draft`, `isDraftExpanded`, `isBrowsingCommands`, `slashMatches`, and focus state into a dedicated `@Observable` composer state (or child `AgentChatComposerView`) so mutating `draft` on every keystroke never invalidates `AgentChatTranscriptView` or recomputes `AgentChatPresentation.rows`.
- **Incremental presentation cache & Markdown block cache:**
  - Cache `[AgentChatPresentation.Row]` keyed by `(snapshot.sequence, worktreePath)` inside `AgentChatModel` (rather than calling `AgentChatPresentation.rows(snapshot.items)` inside `View.body` on every render).
  - Cache parsed `[AgentChatMarkdown.Block]` for completed messages by `(item.id, item.text.utf8.count)` and for streaming messages split completed prefix blocks from the active tail paragraph so 10 Hz streaming updates do O(1) tail parsing instead of O(N) full-message reparsing.
- **Event-driven Claude transcript & status watching:**
  - Replace `ClaudeChatSession`'s fixed 1-second polling loop with `DispatchSource.makeFileSystemObjectSource` watching the JSONL transcript file and session status file (keeping a low-frequency fallback timer for file rotation/unlinked-recreated files) so Claude Chat updates arrive in <50ms instead of up to 1,000ms.
  - Keep compatibility with Linux (`GrafttyKitTests` Linux test membership).

## EARS `@spec` Requirements (TDD)

The original M1 requirements AGENT-6.255 through AGENT-6.261 moved in order to AGENT-6.288 through AGENT-6.294. The original numbers now cover provider questions (#1080) and cloud agents (#1086).

- **AGENT-6.288** When Antigravity Chat decodes steps without explicit turn IDs, or when consecutive activity items share a nil turn ID, the application shall group consecutive work steps between user prompts into a single collapsible activity row rather than rendering one disclosure row per step.
- **AGENT-6.289** When Agent Chat formats file paths and tool calls in activity summaries and details, the application shall strip `file://` prefixes, shorten worktree paths to worktree-relative paths, deduplicate repeated reads of the same file with a count, and fold routine Graftty context housekeeping into the group.
- **AGENT-6.290** When Agent Chat renders a user prompt containing Graftty's injected managed-agent lifecycle suffix, the application shall strip the boilerplate suffix from the displayed message while preserving the user's own prompt text.
- **AGENT-6.291** When the user expands command or tool output inside Agent Chat, the application shall cap the inline output height and provide copy and full-output inspection controls so long output does not expand the transcript unboundedly.
- **AGENT-6.292** While the user types in the Agent Chat composer, draft edits shall update composer state without re-evaluating transcript presentation row computation or Markdown block parsing.
- **AGENT-6.293** When Agent Chat renders completed and streaming Markdown replies, the application shall reuse cached parsed blocks for unchanged completed items and parse only the active streaming tail rather than reparsing the entire transcript on every delta.
- **AGENT-6.294** While `ClaudeChatSession` follows a live transcript file on macOS, the session shall react to file-write events via `DispatchSource` rather than waiting for a 1-second poll interval, while preserving rotation recovery and fallback polling.

## Verification Plan

1. RED/GREEN TDD for `AGENT-6.288`–`AGENT-6.294` across `AgentChatPresentationTests`, `AntigravityChatDecoderTests`, `AgentChatModelTests`, `AgentChatRenderingTests`, and `ClaudeChatSessionTests`.
2. Run `scripts/swiftpm test` (focused suites + full non-flaky verification) and iOS simulator build.
3. Run `scripts/generate-specs.py`, `scripts/generate-specs.py --check`, and `scripts/check-linux-test-allowlist.py`.
4. Run `/code-review xhigh --fix` before opening the PR.
5. Maintain a live visual progress HTML via `graftty preview` as milestones land, showing how the architecture/plan evolved.
