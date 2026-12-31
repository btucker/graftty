# Graftty — Agent Instructions

Unless the user explicitly specifies Mac or GrafttyMobile, assume requests apply to both. If applying a request to both would not make sense, clarify with the user.

## Keeping SPECS.md current

`SPECS.md` is auto-generated from `@spec` annotations in code. Never edit it manually.

### Writing requirements

Requirements use EARS (Easy Approach to Requirements Syntax) phrasing:

- **State-scoped:** "While `<state>`, the application shall `<behavior>`."
- **Event-scoped:** "When `<trigger>`, the application shall `<behavior>`."
- **Conditional:** "If `<condition>`, then the application shall `<behavior>`."

Each requirement gets a scoped identifier (e.g., `GIT-4.3`, `LAYOUT-2.12`) so it can be cited in PRs, commit messages, and source comments. Place new requirements under the feature section they concern (context-menu items go under their feature's section, not in a central "context menu" cluster) and extend the existing numbering rather than renumbering siblings.

### The `@spec` convention

Every requirement uses the `@spec` keyword with a spec ID and EARS text.

**In Swift Testing test titles** (behavioral specs):
```swift
@Test("@spec LAYOUT-2.14: When PaneTitle.display renders a whitespace-only stored title, the application shall fall through to the PWD basename rather than render visible blank space.")
func whitespaceOnlyTitleFallsThrough() async throws { /* … */ }
```

**In `@Suite` titles** (one spec, multiple assertions):
```swift
@Suite("@spec LAYOUT-2.13: The application shall reject OSC 2 command-echo titles produced by ghostty's preexec hook.")
struct CommandEchoTitleRejectionTests {
    @Test func rejectsNakedEnvAssignment() { /* … */ }
    @Test func rejectsZdotdirMarker() { /* … */ }
    @Test func preservesPriorTitle() { /* … */ }
}
```

**In doc comments on types** (structural / state-machine specs):
```swift
/// @spec GIT-3.0
/// Each worktree shall expose a state of one of: missing, idle, running, stale.
public enum WorktreeState: String, Codable {
    case missing, idle, running, stale
}
```

**XCTest tests** carry the `@spec` in the `///` doc comment above the test method (XCTest method names can't hold the EARS text directly):
```swift
/// @spec ATTN-1.11: `graftty pane list` shall format each line as `<focus> <id> <title>` with a single-space separator at every id width.
func testFormattedLineLayout() { /* … */ }
```

Prefer Swift Testing for new spec tests — the title-as-spec-text mapping is cleaner.

**For unimplemented specs**, add a `@Test(…, .disabled("not yet implemented"))` entry to the matching `Tests/GrafttyTests/Specs/<Prefix>Todo.swift` inventory file (one file per ID prefix — `LayoutTodo.swift`, `GitTodo.swift`, etc.):
```swift
@Test("""
@spec SEARCH-5: If no results match the query, the application shall display a 'No matches' hint with refinement suggestions.
""", .disabled("not yet implemented"))
func search_5() async throws { }
```

`*Todo.swift` files are requirement inventory only — Swift Testing compiles them but `.disabled` short-circuits execution, so backlog requirements stay grep-able and appear in `SPECS.md` without polluting the test-run report.

### Rules
- A spec ID appears in at most one behavioral location (real test OR inventory entry) and one type location.
- The same ID in both a test and a type is encouraged (dual enforcement: behavioral + structural).
- `grep -rn "@spec"` finds every requirement in the codebase.
- `*Todo.swift` files are inventory only; promote a `.disabled` test to a real `@Test` (in a `*Tests.swift` file) before implementing the behavior, and delete the inventory entry in the same commit.
- `scripts/generate-specs.py` fails if the same spec ID appears as both an active test and a disabled inventory entry, or twice in either kind. CI runs `scripts/generate-specs.py --check` (`verify-specs` job in `.github/workflows/ci.yml`) and fails when `SPECS.md` is stale relative to the annotations.
- Run `scripts/generate-specs.py` to regenerate `SPECS.md`; commit the regenerated file alongside your code change.

### When adding features
1. Write the `@spec` in a `@Test(.disabled(...))` in a `*Todo.swift` file (for backlog) or directly as a real `@Test` title (when implementing now) — this IS the requirement.
2. If the spec describes a data shape or valid states, also add a `@spec` doc comment on the corresponding type.
3. Follow the TDD process below: disabled → failing test → passing implementation.
4. Run `scripts/generate-specs.py` and commit the updated `SPECS.md`.

### When changing behavior
1. Find the existing `@spec` with `grep -rn "@spec SPEC-ID"`.
2. Update the EARS text in the test title (or `///` block, for XCTest) to match the new behavior.
3. If the same spec ID has a `@spec` doc comment on a type, update that text to match exactly.
4. Update the test assertions and implementation.
5. Run `scripts/generate-specs.py` and commit the updated `SPECS.md`.

### When removing features
1. Delete the `@spec` test and any `@spec` doc comment for that spec ID.
2. Run `scripts/generate-specs.py` — the entry will disappear from `SPECS.md`.
3. Commit the updated `SPECS.md`.

## Development process

For new features and bug fixes, follow a RED/GREEN TDD process:

1. **Find or write the `@spec`** — check whether a `@Test(.disabled(...))` already exists in a `*Todo.swift` inventory file. If not, create one with the EARS requirement text. For new features, write the spec in the test title first.
2. **Promote** the `@Test(.disabled(...))` from the `*Todo.swift` inventory file to a real `@Test` in a `*Tests.swift` file with assertions that fail (RED). Move it into a dedicated test file if the topic warrants one.
3. **Implement** the minimum code to make the test pass (GREEN).
4. **Run `scripts/swiftpm test`** to confirm it passes (and that no other tests regressed).
5. **Run `scripts/generate-specs.py`** and commit the updated `SPECS.md` alongside your code.

## Comments must earn their place

Write a comment, including a `///` doc comment, only when the code cannot be
understood without it. Even then, first rewrite the code so it documents
itself: rename a symbol, extract a function, or use a clearer type. A comment
that remains states what no rewrite can show, such as a platform bug, an
external limit, or why the obvious approach fails.

`@spec` annotations are requirements and stay.

## Shared SwiftPM builds for local agents

Local agents shall run SwiftPM builds through `scripts/swiftpm`:

```bash
scripts/swiftpm build
scripts/swiftpm test
scripts/swiftpm run graftty-cli -- --help
```

The wrapper stores one shared build tree at
`~/Library/Caches/Graftty/SwiftPM/build`, serializes complete SwiftPM commands
across worktrees, and disables the index store on macOS. Linux test commands
keep index records because SwiftPM requires them for XCTest discovery. This avoids a multi-gigabyte
`.build` directory in every agent worktree while ensuring that another
worktree cannot replace test or run artifacts while a command is executing.

- When `Package.resolved` differs from the previous wrapper command's, the
  wrapper drops the shared precompiled-module cache, so a binary dependency
  whose headers changed (such as Sparkle) cannot fail with "has been modified
  since the module file ... was built".
- Do not pass `--skip-build`; artifacts in the shared directory may currently
  belong to another worktree. The wrapper rejects it.
- Waiting for another `scripts/swiftpm` command is expected. The global lock
  deliberately favors correctness and bounded disk use over concurrent builds.
- Set `GRAFTTY_SWIFTPM_SHARED_DIR` to an absolute path to override the cache
  location for an isolated experiment.
- CI, release automation, Xcode, and `scripts/bundle.sh` intentionally continue
  to use their own build directories. The wrapper is for local agent CLI
  builds and tests.
- Existing worktree-local `.build` directories are not migrated or removed
  automatically. Remove them only after confirming no local build is running.

For local Graftty CLI builds, `scripts/swiftpm` locks the shared build directory
and calls `scripts/deps prepare` to reuse cached dependency checkouts and builds.
Avoid large copies, fresh clones, and full builds in temporary agent scratchpads.
Use separate directories when a clean build or concurrent work requires
isolation. For the Ghostty and SwiftNIO SSH patch series, follow the checkout
and export steps below. Keep files you need later outside the scratchpad.
Remove only your own disposable build output once nothing is using it.

## Updating dependencies

Dependency updates are routine: about every two weeks, an agent updates
everything in one PR. The layout and cache are described in `deps/README.md`.

1. **Swift packages:** `swift package update`, then read each changed
   package's release notes for behavior changes. SwiftNIO SSH is pinned in
   `deps/ssh/UPSTREAM_COMMIT`. Rebase its patch series with `scripts/deps
   checkout ssh DIR` and `scripts/deps export ssh DIR`, then run the OpenSSH
   interoperability tests in both directions.
2. **Ghostty:** `scripts/deps checkout ghostty /tmp/ghostty`; fetch the new
   upstream commit there and rebase the patch commits onto it, resolving
   conflicts as ordinary git commits; write the new SHA to
   `deps/ghostty/UPSTREAM_COMMIT`; run
   `scripts/deps export ghostty /tmp/ghostty`. Review the patch diffs.
3. **zmx:** move `scripts/zmx/UPSTREAM_COMMIT`, refresh `scripts/zmx/*.patch`,
   bump `scripts/zmx/GRAFTTY_REVISION` when daemon or client behavior changes,
   and run `scripts/zmx/verify.sh` (upstream tests, the 0.5 floor, and the
   previous release's zmx).
4. **Zig:** when Ghostty or zmx requires a new Zig, update `deps/zig/VERSION`
   and every host in `deps/zig/checksums` from
   `https://ziglang.org/download/index.json`, and port
   `deps/zig/patches/` if the iOS std patch still applies.
5. **Gate:** `scripts/deps prepare --platforms macos,ios`,
   `scripts/deps test ghostty`, and `scripts/swiftpm test`. Adapt Swift to
   C API changes in `ghostty.h` in the same PR.
6. Open one PR listing each upstream range (old..new), every changed patch,
   and the gate results.

## Linux test membership

`GrafttyKitTests` compiles every file on Linux except those under
`Tests/GrafttyKitTests/Apple/` and the files in `linuxPendingKitTests` in
Package.swift (tests not yet ported; each entry names what blocks it). Put a
test that needs AppKit or a macOS-only API under `Apple/` (keeping its topic
subdirectory), or wrap it after its imports in a whole-file `#if os(macOS)` /
`#if canImport(AppKit)`. Never add to `linuxPendingKitTests`; shrink it.
`scripts/check-linux-test-allowlist.py` (CI `verify-specs`) fails on a stale or
redundant exclude entry.

## Always run /code-review xhigh --fix before opening a PR

Before opening a PR, run `/code-review xhigh --fix` to review the changed code for correctness bugs plus reuse, quality, and efficiency cleanups, and apply the findings to the working tree. This catches bugs, dead code, duplicated helpers, and over-complicated branches that are easier to clean up before review than after.

## Fix flaky CI tests as soon as they flake

Fix the root cause right away, even if your change didn't cause it. Don't settle for a rerun, retry, longer timeout, or skip.

## Commit, push, and open a draft PR at stopping places

Whenever you reach a natural stopping place with changes on a branch, commit and push; if no PR exists for the branch yet, open a draft PR (`gh pr create --draft`).

## Cutting a release

Releases are tag-driven. No source changes are needed to bump the version.

```bash
git tag vX.Y.Z
git push origin vX.Y.Z
```

Use a SemVer suffix such as `vX.Y.Z-beta.1` for a prerelease. The release
workflow publishes it to Sparkle's `prerelease` channel, marks the GitHub
release as a prerelease, and skips the Homebrew cask update. Users subscribe
in **Settings → General → Receive pre-release updates**. Publish every
release in increasing SemVer order, including across stable and prerelease
channels, because internal build versions follow publication order.

`.github/workflows/release.yml` builds the bundle, using the tag for
`GRAFTTY_VERSION` and the GitHub run number plus run attempt for
`GRAFTTY_BUILD_VERSION`. It signs with the Developer ID Application identity,
notarizes with `xcrun notarytool`, staples the ticket, zips with `ditto`, and
attaches the zip to a GitHub release. For a stable tag, it also pushes a
`version` and `sha256` bump to the `btucker/homebrew-graftty` cask tap. Secret
setup and certificate renewal notes live in `docs/release/README.md`.

The release workflow does not run tests — it only runs `swift build`. A flaky `ci.yml` failure on the head commit does not block a release, but confirm the failure is unrelated to the shipped changes before tagging.
