# ProcessingQueueManager decomposition

`ProcessingQueueManager` is ~90 declarations across three files (~1,500 lines).
Most of them are used by views, so it cannot simply be split: the public API has
to survive while the responsibilities behind it separate.

## Clusters

**A. Queue control and presentation stats** — stays in `ProcessingQueueManager`.
`pause`/`resume`/`togglePause`, `retryTask`, `cancelTask`, `removeTask`,
`clearCompleted`/`clearFailed`/`clearAll`, download pause/resume/stop,
`queue`, `overallProgress`, `activeTaskCount`, `totalTaskCount`,
`completedTasks`, `failedTasks`, `activeVideoIDs`, `isPaused`.

**B. Execution engine** — the natural first extraction.
`startProcessingIfNeeded`, `runLoop`, `execute`, the eight `execute*` methods,
`shouldSkip`, `ensureDependencies`, `shouldKeepExistingTask`,
`makeEnsureLocalAvailabilityProgressMonitor`.
Depends on the queue, the services (importer, transcription, downloader,
optimiser) and the data lookups in F.

**C. Enqueue API** — the surface every view calls.
`enqueueImport`, `enqueueRemoteImport`, `enqueueThumbnails`,
`enqueueTranscription`, `enqueueTranslation`, `enqueueSummarization`,
`enqueueFlashcards`, `enqueueEnsureLocalAvailability`, `enqueueVideoTasks`,
`enqueueThumbnailTask`.
Thin today; the only reason not to fold it into A is that it is the busiest
call surface.

**D. Thumbnail orchestration** — self-contained state machine.
`activateThumbnailWork`, `cancelThumbnailWork`, `requestThumbnailReconciliation`,
`startThumbnailReconciliationScan`, `finishThumbnailReconciliationScan`,
`enqueueValidatedThumbnailTask`/`IDs`, `thumbnailTasks`,
`closingThumbnailLibraryIDs`, plus `thumbnailReconciliation*` and
`thumbnailLibraryLifecycle`.

**E. Cloud sync status** — presentation state driven by CloudKit events.
`handleCloudKitEvent`, `bindUnscopedCloudImports`, `recomputeCloudSyncQueueStatus`,
`cloudSyncActiveDetail`, `cloudSyncOperationLabel`, `scheduleCloudSyncStatusHide`,
`cloudSyncQueueStatus`, `isCloudSyncActive`, `activeCloudSyncEvents`,
`cloudEventSourceLifecycle`.

**F. Domain policy and lookups** — mostly pure.
`hasRequiredData`, `hasTimedTranslationArtifact`, `hasFlashcardsArtifact`,
`hasSystemLanguageTranslation`, `shouldAutoTranslateToSystemLanguage`,
`preferredAutoTranslationLocale`, `resolvedTranscriptLocale`,
`enqueueAutoTranslationIfNeeded`, `fetchVideo`, `library(withID:)`,
`fetchOrLog`, `existingImportRecords`, `assignImportedVideo`,
`shouldSaveImportedVideos`, `hasPendingImportTasks`, `resolveImportSourceURL`,
`refreshStaleBookmark`, `videoPagePreferences`.

## Suggested order

1. **F, pure parts** — extract decisions that take values, not the manager.
   Already started: `LanguageCode` replaced five duplicate normalisers.
2. **D, thumbnail orchestration** — move the reconciliation gate calls and scan
   bookkeeping into a `ThumbnailWorkController` that owns its own state and
   takes the queue as a parameter. The policies it uses are already separate
   (`ThumbnailPolicies.swift`) and tested.
3. **E, cloud sync status** — becomes an `@Observable` object the manager owns;
   views read `manager.cloudSync` instead of forwarding properties.
4. **B, execution engine** — a `ProcessingQueueRunner` with the queue and
   services injected. This is the largest move and the one most likely to
   surface hidden coupling.
5. **C** folds into A once B and D have left.

## Constraints

- Views call the manager through the environment; keep the facade stable and
  delegate, rather than renaming public methods.
- `ProcessingTask` is `@MainActor`; any new type must not break that isolation.
- `MainView`, `ProcessingPopoverView` and `BulkProcessingView` are the main
  consumers. Check them after each step.
