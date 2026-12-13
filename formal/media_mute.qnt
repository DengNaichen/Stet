// Formal protocol specification: System Mute & Media Pause Restoration
// Models the closed-loop contract across:
//   - MacDictationWorkflowController (synchronous mute/pause acquisition, idempotent resume scheduling)
//   - MacAppSessionController.bindState (async DispatchQueue.main delivery with sessionID filtering)

module media_mute {

  type DictationState =
    | Idle
    | Starting
    | Listening
    | Processing
    | Result
    | Error

  type QueuedEvent = {
    state: DictationState,
    sessionID: int
  }

  var state: DictationState
  var sessionID: int
  var muteHeld: bool
  var mediaResumeScheduled: bool
  var resumeTaskToken: int
  var observedPrev: DictationState
  var bindQueue: List[QueuedEvent]

  pure val MAX_SESSIONS = 5
  pure val MAX_QUEUE = 12

  pure def isCaptureInFlight(s: DictationState): bool =
    s == Starting or s == Listening

  action init = all {
    state' = Idle,
    sessionID' = 0,
    muteHeld' = false,
    mediaResumeScheduled' = false,
    resumeTaskToken' = 0,
    observedPrev' = Idle,
    bindQueue' = []
  }

  // Synchronously acquires mute/pause and starts capture.
  // Cancels any pending media resume task immediately.
  action startCapture: bool = all {
    sessionID < MAX_SESSIONS,
    length(bindQueue) < MAX_QUEUE,
    not(isCaptureInFlight(state)),
    state != Processing,
    val nextSid = sessionID + 1
    all {
      sessionID' = nextSid,
      state' = Starting,
      muteHeld' = true,
      mediaResumeScheduled' = false,
      resumeTaskToken' = resumeTaskToken + 1,
      bindQueue' = append(bindQueue, { state: Starting, sessionID: nextSid }),
      observedPrev' = observedPrev
    }
  }

  // Starting -> Listening.
  action enterListening: bool = all {
    state == Starting,
    length(bindQueue) < MAX_QUEUE,
    state' = Listening,
    bindQueue' = append(bindQueue, { state: Listening, sessionID: sessionID }),
    sessionID' = sessionID,
    muteHeld' = muteHeld,
    mediaResumeScheduled' = mediaResumeScheduled,
    resumeTaskToken' = resumeTaskToken,
    observedPrev' = observedPrev
  }

  // Stop capture -> Processing (same sessionID).
  action stopCapture: bool = all {
    isCaptureInFlight(state),
    length(bindQueue) < MAX_QUEUE,
    state' = Processing,
    bindQueue' = append(bindQueue, { state: Processing, sessionID: sessionID }),
    sessionID' = sessionID,
    muteHeld' = muteHeld,
    mediaResumeScheduled' = mediaResumeScheduled,
    resumeTaskToken' = resumeTaskToken,
    observedPrev' = observedPrev
  }

  // Processing -> Result (same sessionID).
  action finishProcessing: bool = all {
    state == Processing,
    length(bindQueue) < MAX_QUEUE,
    state' = Result,
    bindQueue' = append(bindQueue, { state: Result, sessionID: sessionID }),
    sessionID' = sessionID,
    muteHeld' = muteHeld,
    mediaResumeScheduled' = mediaResumeScheduled,
    resumeTaskToken' = resumeTaskToken,
    observedPrev' = observedPrev
  }

  // Starting fails -> Error (same sessionID).
  action startFails: bool = all {
    state == Starting,
    length(bindQueue) < MAX_QUEUE,
    state' = Error,
    bindQueue' = append(bindQueue, { state: Error, sessionID: sessionID }),
    sessionID' = sessionID,
    muteHeld' = muteHeld,
    mediaResumeScheduled' = mediaResumeScheduled,
    resumeTaskToken' = resumeTaskToken,
    observedPrev' = observedPrev
  }

  // Explicit cancel: increments sessionID AND idempotently schedules resume if muteHeld.
  // This closes the INV-2 bug where Starting@sid=1 is dropped by bindState filtering.
  action cancelCapture: bool = all {
    sessionID < MAX_SESSIONS,
    length(bindQueue) < MAX_QUEUE,
    state != Idle,
    val nextSid = sessionID + 1
    val shouldSchedule = muteHeld and not(mediaResumeScheduled)
    all {
      sessionID' = nextSid,
      state' = Idle,
      bindQueue' = append(bindQueue, { state: Idle, sessionID: nextSid }),
      mediaResumeScheduled' = if (shouldSchedule) true else mediaResumeScheduled,
      resumeTaskToken' = if (shouldSchedule) resumeTaskToken + 1 else resumeTaskToken,
      muteHeld' = muteHeld,
      observedPrev' = observedPrev
    }
  }

  // Async Combine bindState delivers one event on DispatchQueue.main.
  // Stale sessionIDs are dropped. Current non-capture states idempotently ensure a resume
  // task exists whenever muteHeld is true (without delaying an already-scheduled task).
  action deliverBindEvent: bool = all {
    length(bindQueue) > 0,
    val ev = head(bindQueue)
    val rest = tail(bindQueue)
    if (ev.sessionID != sessionID) all {
      bindQueue' = rest,
      observedPrev' = observedPrev,
      mediaResumeScheduled' = mediaResumeScheduled,
      resumeTaskToken' = resumeTaskToken,
      state' = state,
      sessionID' = sessionID,
      muteHeld' = muteHeld
    } else all {
      bindQueue' = rest,
      observedPrev' = ev.state,
      val enteringCapture = isCaptureInFlight(ev.state) and not(isCaptureInFlight(observedPrev))
      val needsResume = not(isCaptureInFlight(ev.state)) and muteHeld and not(mediaResumeScheduled)
      all {
        mediaResumeScheduled' =
          if (enteringCapture) false
          else if (needsResume) true
          else mediaResumeScheduled,
        resumeTaskToken' =
          if (enteringCapture or needsResume) resumeTaskToken + 1
          else resumeTaskToken,
        state' = state,
        sessionID' = sessionID,
        muteHeld' = muteHeld
      }
    }
  }

  // Delayed mediaResumeTask fires: checks current live state is not in capture before restoring.
  action executeMediaResume: bool = all {
    mediaResumeScheduled,
    not(isCaptureInFlight(state)),
    muteHeld' = false,
    mediaResumeScheduled' = false,
    state' = state,
    sessionID' = sessionID,
    resumeTaskToken' = resumeTaskToken,
    observedPrev' = observedPrev,
    bindQueue' = bindQueue
  }

  action step = any {
    startCapture,
    enterListening,
    stopCapture,
    finishProcessing,
    startFails,
    cancelCapture,
    deliverBindEvent,
    executeMediaResume,
  }

  // =========================================================================
  // SAFETY INVARIANTS
  // =========================================================================

  // INV-1: Once outside capture and bindQueue is drained, if mute is still held,
  // a resume task MUST be scheduled to release it (no orphaned mute).
  val invNoOrphanedMute =
    (not(isCaptureInFlight(state)) and length(bindQueue) == 0 and muteHeld)
      implies mediaResumeScheduled

  // INV-2: Never hold a scheduled resume task while actively capturing.
  val invNoResumeScheduledDuringCapture =
    isCaptureInFlight(state) implies not(mediaResumeScheduled)
}
