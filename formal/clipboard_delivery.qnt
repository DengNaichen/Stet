// Formal protocol specification: Clipboard Ownership & Delayed Restoration
// Models PasteboardRestoreCoordinator + MacDictationCaptureCoordinator:
//   - Capturing the temporary write version AT write time (not at scheduleRestore time)
//   - Relinquishing restore ownership whenever an external user copy intervenes
//   - Clearing prepared snapshot if the initial temporary write fails

module clipboard_delivery {

  type ClipContent =
    | Orig
    | TempA
    | TempB
    | UserNew

  type DeliveryPhase =
    | Ready
    | Prepared
    | PastingA
    | PastingB

  var clip: ClipContent
  var changeCount: int
  var phase: DeliveryPhase

  // Restore coordinator state
  var hasOriginalSnapshot: bool
  var originalSnapshot: ClipContent
  var preparedVersion: int
  var hasExpectedTempVersion: bool
  var expectedTempVersion: int
  var restoreScheduled: bool
  var userCopiedEver: bool
  var userCopyOverwritten: bool

  pure val MAX_CHANGES = 10

  action init = all {
    clip' = Orig,
    changeCount' = 1,
    phase' = Ready,
    hasOriginalSnapshot' = false,
    originalSnapshot' = Orig,
    preparedVersion' = 0,
    hasExpectedTempVersion' = false,
    expectedTempVersion' = 0,
    restoreScheduled' = false,
    userCopiedEver' = false,
    userCopyOverwritten' = false
  }

  // Prepare for temporary dictation write:
  // Reuses existing originalSnapshot ONLY if Stet still owns the current clipboard version.
  // If an external write happened since the previous temporary write, takes a fresh snapshot.
  action prepareWrite: bool = all {
    phase == Ready,
    val stillOwnsClipboard = hasOriginalSnapshot and hasExpectedTempVersion and (changeCount == expectedTempVersion)
    all {
      phase' = Prepared,
      hasOriginalSnapshot' = true,
      originalSnapshot' = if (stillOwnsClipboard) originalSnapshot else clip,
      preparedVersion' = changeCount,
      // Cancel any pending restore timer while preparing next write
      restoreScheduled' = false,
      hasExpectedTempVersion' = stillOwnsClipboard,
      expectedTempVersion' = if (stillOwnsClipboard) expectedTempVersion else 0,
      clip' = clip,
      changeCount' = changeCount,
      userCopiedEver' = userCopiedEver,
      userCopyOverwritten' = userCopyOverwritten
    }
  }

  // Write temporary dictation text succeeds: records expectedTempVersion AT WRITE TIME.
  // If an external write raced between prepare and write, refresh originalSnapshot before overwriting.
  action writeTempSucceeds(content: ClipContent, nextPhase: DeliveryPhase): bool = all {
    phase == Prepared,
    changeCount < MAX_CHANGES,
    val nextVer = changeCount + 1
    val racedBeforeWrite = changeCount != preparedVersion
    all {
      clip' = content,
      changeCount' = nextVer,
      phase' = nextPhase,
      originalSnapshot' = if (racedBeforeWrite) clip else originalSnapshot,
      preparedVersion' = preparedVersion,
      hasExpectedTempVersion' = true,
      expectedTempVersion' = nextVer,
      hasOriginalSnapshot' = hasOriginalSnapshot,
      restoreScheduled' = restoreScheduled,
      userCopiedEver' = userCopiedEver,
      userCopyOverwritten' = userCopyOverwritten
    }
  }

  // Write temporary dictation text fails: must clear prepared snapshot immediately.
  action writeTempFails: bool = all {
    phase == Prepared,
    phase' = Ready,
    hasOriginalSnapshot' = false,
    preparedVersion' = 0,
    hasExpectedTempVersion' = false,
    expectedTempVersion' = 0,
    restoreScheduled' = false,
    clip' = clip,
    changeCount' = changeCount,
    originalSnapshot' = originalSnapshot,
    userCopiedEver' = userCopiedEver,
    userCopyOverwritten' = userCopyOverwritten
  }

  // External user copies new content onto the clipboard at any time.
  action userCopiesExternally: bool = all {
    changeCount < MAX_CHANGES,
    clip' = UserNew,
    changeCount' = changeCount + 1,
    userCopiedEver' = true,
    phase' = phase,
    hasOriginalSnapshot' = hasOriginalSnapshot,
    originalSnapshot' = originalSnapshot,
    preparedVersion' = preparedVersion,
    hasExpectedTempVersion' = hasExpectedTempVersion,
    expectedTempVersion' = expectedTempVersion,
    restoreScheduled' = restoreScheduled,
    userCopyOverwritten' = userCopyOverwritten
  }

  // Paste finishes -> scheduleRestore checks ownership against the version captured AT WRITE TIME.
  // If user modified the clipboard during paste/verification, relinquish restore ownership.
  action finishPasteAndScheduleRestore: bool = all {
    phase == PastingA or phase == PastingB,
    val stillOwns = hasOriginalSnapshot and hasExpectedTempVersion and (changeCount == expectedTempVersion)
    all {
      phase' = Ready,
      restoreScheduled' = stillOwns,
      hasOriginalSnapshot' = stillOwns,
      preparedVersion' = if (stillOwns) preparedVersion else 0,
      hasExpectedTempVersion' = stillOwns,
      expectedTempVersion' = if (stillOwns) expectedTempVersion else 0,
      clip' = clip,
      changeCount' = changeCount,
      originalSnapshot' = originalSnapshot,
      userCopiedEver' = userCopiedEver,
      userCopyOverwritten' = userCopyOverwritten
    }
  }

  // Delayed restore fires: re-checks changeCount == expectedTempVersion before restoring.
  action executeDelayedRestore: bool = all {
    restoreScheduled,
    changeCount < MAX_CHANGES,
    val stillOwns = hasOriginalSnapshot and hasExpectedTempVersion and (changeCount == expectedTempVersion)
    all {
      restoreScheduled' = false,
      hasOriginalSnapshot' = false,
      preparedVersion' = 0,
      hasExpectedTempVersion' = false,
      expectedTempVersion' = 0,
      clip' = if (stillOwns) originalSnapshot else clip,
      changeCount' = if (stillOwns) changeCount + 1 else changeCount,
      userCopyOverwritten' =
        if (stillOwns and clip == UserNew) true
        else if (stillOwns and userCopiedEver and originalSnapshot == Orig) true
        else userCopyOverwritten,
      phase' = phase,
      originalSnapshot' = originalSnapshot,
      userCopiedEver' = userCopiedEver
    }
  }

  action step = any {
    prepareWrite,
    writeTempSucceeds(TempA, PastingA),
    writeTempSucceeds(TempB, PastingB),
    writeTempFails,
    userCopiesExternally,
    finishPasteAndScheduleRestore,
    executeDelayedRestore,
  }

  // =========================================================================
  // SAFETY INVARIANTS
  // =========================================================================

  // INV-1: Delayed restore must NEVER overwrite a user's newer clipboard copy with an older snapshot.
  val invNeverOverwriteUserCopy =
    not(userCopyOverwritten)

  // INV-2: After a failed temporary write returns to Ready without restoreScheduled,
  // no stale original snapshot may remain.
  val invNoStaleSnapshotOnReady =
    (phase == Ready and not(restoreScheduled)) implies not(hasOriginalSnapshot)
}
