# Pangolin — Follow-up & Audit Backlog

> Living log of outstanding work from the Aug 2025 code audit, the `@Observable`
> migration, and the projects-grid keyboard work. Updated as items land.
> Tracked alongside `docs/superpowers/plans/2026-08-05-folder-store-observable-migration.md`.

## Priority: High (correctness / reliability)

- [x] **Test isolation (audit Critical #2) — partially, with a revert on record:** suites
      `.serialized` (`94a29b0`). The teardown-into-defer attempt (`2ce237d`) was REVERTED
      (`da898d4`): the fire-and-forget defer Task ran the close AFTER the synchronous
      temp-root deletion, so save() hit a deleted SQLite file — a repeating
      "LIBRARY: Save failed" loop in the test host (18+/run) plus CloudKit recovery churn.
      The correct non-racy teardown is an awaited wrapper (withLibraryContext { body }) that
      closes before removing — logged as TODO below. Also fixed: frame-update wait flake
      (`2494173`, main-actor starvation).
- [ ] **Awaited teardown wrapper (replaces the reverted defer approach):** wrap library-touching
      tests in `withLibraryContext { }` so closeCurrentLibrary runs in-body (before temp-root
      removal) on every path including throws, with no post-test async task. Note: the
      consolidation test still logs one transient "Save failed" under full-suite load
      (pre-existing, present with both merge policies — test-host CloudKit mirroring noise).
- [x] **CI entitlements gate (audit G3):** fixed in `94a29b0` — now checks
      `Pangolin-macOS.entitlements` + `Pangolin-iOS.entitlements` + the legacy file; negative-tested.
- [x] **UI tests vacuous (audit H6):** closed in `9a3c1a4` — real smoke tests launch the app,
      assert the library sidebar renders, measure real launch performance, and confirm
      `.runningForeground`. 4/4 pass locally.
- [x] **Rename affordance (user-reported):** double-click on the project title to rename added
      in `ea56e4b` (macOS-gated). **Pending runtime verification** that the double-click
      gesture arbitrates against single-click open. Context-menu rename refreshed correctly
      since `e5ec72b`.

## Priority: Medium (modernization / platform-native)

- [ ] **Subtitles are imported but never displayed.** `SubtitleMatcher` and
      `VideoImporter.importSubtitle` store them on `Video.subtitles`, and
      `VideoPlayerViewModel` has a complete composition path (SRT→VTT conversion,
      legible-track insertion, forced/selected subtitle handling), but nothing ever
      sets `selectedSubtitle` — there is no picker — so that path never runs. Kept
      deliberately on 2026-12-01 instead of being deleted as dead code, pending a
      task to display them. When wiring it: the VTT cache in `legibleAsset(for:)` is
      keyed on the subtitle file's basename, so two videos with same-named subtitle
      files share one cached conversion, and a corrected SRT is never regenerated.

- [x] **`os.Logger` sweep:** done in `a216af3` — all 193 `print()` calls replaced with
      per-subsystem `Logger`s (`Utilities/Logging.swift`); error/warning/info levels from
      the diagnostic prefix; print-only error paths now visible in Console.app.
- [ ] **Shared-component extraction (audit §3) — remaining:** error banner done (`426a1f8`,
      `InlineErrorBanner`); cloud-status resolver deduped in `73c0e7f` (shared
      `VideoFileManager.resolvedSnapshot` + `transferNotification`, key constant).
      Status/task colors were deduped by the dead-code pass. Still open: toolbar search field
      duplicated (DetailView macOS vs iOS).
- [ ] **Structural decomposition (flagged in pi-lens, pre-existing):**
      `SpeechTranscriptionService` (2.2k lines — split into audio-prep/recognition/translation/
      summarization/flashcards), `FolderNavigationStore` (1.7k), `ProcessingQueueManager` (1.5k),
      `VideoFileManager` (1.2k), `ProjectsView` (1.5k), `DetailView` (1.4k),
      `PangolinTests.swift` (2k). God-class + large-file/type/function-length items.
      Progress: ProjectsView (`77c1a06`), PangolinTests (`f185c24`), DetailView (`fb0ced4`) split.
      Remaining: none — all six god-files split. SpeechTranscriptionService (2261) -> 550 + six extension
      files (Types/Translation/Flashcards/Audio/LanguageDetection/Transcription/Summarization) via
      subagent-driven split (`docs/superpowers/plans/2026-08-05-speech-transcription-service-split.md`).
      PENDING: manual smoke of transcription/translation/summarization flows in the app.
- [x] **Merge policy (audit M2):** editing viewContext now uses
      `NSMergeByPropertyObjectTrump` (`577720e`) so CloudKit merges can no longer silently
      overwrite unsaved user edits.
- [ ] **Singleton → environment composition (audit M9):** 10 `static let shared` singletons with
      init-time cross-references (`LibraryManager.shared` touches `VideoFileManager.shared`).
      Inject from a composition root; `VideoFileStatusView` re-injecting the singleton via
      `.environmentObject` is the smell to eliminate first.
- [x] **Deprecated `Task.sleep(nanoseconds:)`:** all 14 sites → `Task.sleep(for:)` (`fad31f6`).

## Priority: Low / polish

- [ ] **Search scalability, if it matters later:** `CONTAINS[cd]` cannot use a B-tree
      index, so the model's existing fetch indexes do not help the text search — it
      is off the main actor now, but still a full scan. A real fix needs FTS5 or
      Spotlight. Two traps: adding an index to the model would not help, and adding a
      unique constraint on `id` would break CloudKit sync (the container rejects
      unique constraints).
- [ ] **Hover affordance on project cards (macOS):** `.plain` button gives no hover feedback.
- [ ] **iPadOS multi-select / edit mode for the projects grid** (Files-style) — optional.
- [x] **`quality_gates.sh` doesn't run the test suite:** closed 2026-11-30 — the
      workflow now also builds macOS + iOS Simulator and runs `PangolinTests`
      (`only-testing`, UI tests excluded: they need a signed foreground app).
      If the runner's Xcode predates the macOS 26 SDK, pin the toolchain there.
- [ ] **`ImportProgressView`/`VideoDropDelegate` were deleted as dead code** — if bulk import
      progress UI is desired, rebuild it on the live `enqueueImport` path.

## Done (record)

- 2026-12-01 — two build products instead of one. `Pangolin` is the App Store
      target: sandboxed, no `Tools/`, and the remote-download UI is compiled out
      (`REMOTE_DOWNLOAD` undefined), so it can never reach a downloader or the
      Homebrew fallbacks. `PangolinDirect` is the direct-download target:
      macOS-only, unsandboxed, `REMOTE_DOWNLOAD` defined, bundle id
      `com.newindustries.pangolin.direct`, and the only target that runs the
      Copy/Sign Downloader Runtime scripts. Previously the two products differed
      only by whether a gitignored `.vendor` directory happened to exist, and the
      scripts ran on iOS too (they would have copied macOS tooling into the iOS
      bundle). CI now builds both schemes. **Deployment to verify:** the `.direct`
      App ID must be associated with the `iCloud.com.newindustries.pangolin`
      container in the developer portal, or the direct build opens an empty
      library. The two builds also have separate local Application Support
      containers (sandboxed vs not), so switching builds re-downloads the library
      from iCloud rather than sharing a local copy.

- 2026-12-01 — `SpeechTranscriptionService` is now `@MainActor`. The class owns
      observable UI state (`progress`, `statusMessage`, `errorMessage`, `isTranscribing`,
      `activeFlow`) and previously mutated it from arbitrary contexts through
      `await MainActor.run` shims and two `NSLock`s. Those shims and locks are gone;
      the pure helpers (audio conversion/transcode, chunking, sentence splitting,
      JSON parsing, language probes, translation and model calls) are `nonisolated`
      so they still run off the main actor. Strict-concurrency warnings across the
      project: 94 → 41, none left in this service. **Needs a manual smoke of
      transcribe/translate/summarise/flashcards before release** — the unit tests
      cover the pure helpers only.
- 2026-12-01 — search off the main actor: the `CONTAINS[cd]` scan runs on a
      private-queue context, and evidence building (timed-transcript file reads,
      chunking, matching) runs detached over value snapshots. `SearchEvidenceBuilder`
      no longer touches `Video` or the main-actor `TextArtifactStore`; rows are
      assembled on main from a primary-key lookup. Published rows are dropped when the
      library changes instead of retaining managed objects across a stack teardown.
      Tests: `SearchEvidenceBuilderTests` plus a pipeline test in `LibraryManagerTests`
      (351 total).
- 2026-11-30 — correctness pass:
      playback position, play count and last-played now commit at their boundaries
      (pause, seek, video change, end of playback, app resign/terminate) instead of
      only if an unrelated save happened; cloud file paths commit right after the
      move, so a crash mid-import batch cannot orphan a record; `addTask` returns an
      `EnqueueResult` and a duplicate import is reported instead of silently dropped;
      removing an active task cancels its work; the four AI flows throw instead of
      signalling through `errorMessage`, so a refused claim can no longer be scored as
      completed; `runProcess` has a timeout and honours task cancellation.
      New tests: `ProcessingQueueTests`, `RemoteVideoDownloadProcessTests`, and a
      playback flush test in `LibraryManagerTests` (343 total).
- 2026-08-05 `4181744` — race-safe AI flows/downloads/imports + dead-code removal (audit C1/H1/H2/H4, §2).
- 2026-08-05 `8add32c` — FolderNavigationStore → `@Observable` (atomic, per plan deviation).
- 2026-08-05 `e5ec72b` — `contentRevision` refresh fix for method-driven views (rename-in-place bug).
- 2026-08-05 `01b07c2` — projects-grid keyboard navigation (arrows/Return), accessibility hint,
  `ProjectGridFocusPolicy` + tests.
