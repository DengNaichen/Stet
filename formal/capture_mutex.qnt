// Formal protocol specification: Dictation & Meeting Capture Mutex
// Models the closed-loop ownership contract across:
//   - DictationSession + ConfigurableSpeechService / DictationCaptureLifecycle
//   - MacMeetingWorkflowController (including async preflight/preparing phase)
//   - Unified admission gating across hotkey, menu bar, settings, and scheduled triggers

module capture_mutex {

  type DictationPhase =
    | DIdle
    | DStarting
    | DPrepared
    | DListening
    | DProcessing
    | DTerminal

  type MeetingPhase =
    | MIdle
    | MPreparing
    | MRecording

  type HardwareOwner =
    | NoOwner
    | OwnedByDictation
    | OwnedByMeeting

  var dictationPhase: DictationPhase
  var meetingPhase: MeetingPhase
  var hwOwner: HardwareOwner
  var uiSessionID: int
  var pendingDictationCancel: bool

  pure val MAX_SESSIONS = 6

  pure def dictationActive(p: DictationPhase): bool =
    p == DStarting or p == DPrepared or p == DListening

  pure def meetingBusy(p: MeetingPhase): bool =
    p == MPreparing or p == MRecording

  action init = all {
    dictationPhase' = DIdle,
    meetingPhase' = MIdle,
    hwOwner' = NoOwner,
    uiSessionID' = 0,
    pendingDictationCancel' = false
  }

  // --- Dictation lifecycle ---

  // Admitted only when meeting is completely idle (not preparing, not recording)
  // and dictation is not already holding a capture session (prevents internal re-entry leak).
  action startDictation: bool = all {
    uiSessionID < MAX_SESSIONS,
    not(meetingBusy(meetingPhase)),
    not(dictationActive(dictationPhase)),
    dictationPhase != DProcessing,
    not(pendingDictationCancel),
    hwOwner == NoOwner,
    uiSessionID' = uiSessionID + 1,
    dictationPhase' = DStarting,
    hwOwner' = OwnedByDictation,
    meetingPhase' = meetingPhase,
    pendingDictationCancel' = pendingDictationCancel
  }

  // Start recording finishes preparation (waiting for prompt or immediate activation).
  action dictationPrepared: bool = all {
    dictationPhase == DStarting,
    hwOwner == OwnedByDictation,
    dictationPhase' = DPrepared,
    meetingPhase' = meetingPhase,
    hwOwner' = hwOwner,
    uiSessionID' = uiSessionID,
    pendingDictationCancel' = pendingDictationCancel
  }

  // Recording window activates -> Listening.
  action dictationActivateSucceeds: bool = all {
    dictationPhase == DPrepared,
    hwOwner == OwnedByDictation,
    dictationPhase' = DListening,
    meetingPhase' = meetingPhase,
    hwOwner' = hwOwner,
    uiSessionID' = uiSessionID,
    pendingDictationCancel' = pendingDictationCancel
  }

  // Recording window activation fails -> underlying DictationCaptureLifecycle rolls back hardware before throwing.
  action dictationActivateFails: bool = all {
    dictationPhase == DPrepared,
    hwOwner == OwnedByDictation,
    dictationPhase' = DTerminal,
    hwOwner' = NoOwner,
    meetingPhase' = meetingPhase,
    uiSessionID' = uiSessionID,
    pendingDictationCancel' = pendingDictationCancel
  }

  // Stop capture -> hardware stops and enters Processing.
  action stopDictation: bool = all {
    dictationPhase == DPrepared or dictationPhase == DListening,
    hwOwner == OwnedByDictation,
    dictationPhase' = DProcessing,
    hwOwner' = NoOwner,
    meetingPhase' = meetingPhase,
    uiSessionID' = uiSessionID,
    pendingDictationCancel' = pendingDictationCancel
  }

  // Processing completes -> Terminal (Result / Error / Idle).
  action dictationProcessingCompletes: bool = all {
    dictationPhase == DProcessing,
    dictationPhase' = DTerminal,
    meetingPhase' = meetingPhase,
    hwOwner' = hwOwner,
    uiSessionID' = uiSessionID,
    pendingDictationCancel' = pendingDictationCancel
  }

  // Cancel dictation: increments UI session ID and schedules serialized hardware cancellation if needed.
  action cancelDictation: bool = all {
    uiSessionID < MAX_SESSIONS,
    dictationPhase != DIdle,
    uiSessionID' = uiSessionID + 1,
    dictationPhase' = DIdle,
    pendingDictationCancel' = ((hwOwner == OwnedByDictation) or pendingDictationCancel),
    meetingPhase' = meetingPhase,
    hwOwner' = hwOwner
  }

  // Background cancellation chain drains and releases dictation hardware.
  action drainDictationCancel: bool = all {
    pendingDictationCancel,
    pendingDictationCancel' = false,
    hwOwner' = if (hwOwner == OwnedByDictation) NoOwner else hwOwner,
    dictationPhase' = dictationPhase,
    meetingPhase' = meetingPhase,
    uiSessionID' = uiSessionID
  }

  // Reset terminal dictation state back to Idle.
  action resetDictationTerminal: bool = all {
    dictationPhase == DTerminal,
    dictationPhase' = DIdle,
    meetingPhase' = meetingPhase,
    hwOwner' = hwOwner,
    uiSessionID' = uiSessionID,
    pendingDictationCancel' = pendingDictationCancel
  }

  // --- Meeting lifecycle (unified across hotkey, menu bar, settings, scheduled trigger) ---

  // Meeting enters Preparing (speaker preflight / calendar lookup) only when dictation is not capturing
  // and no dictation hardware cleanup is still in flight.
  action beginMeetingPreparing: bool = all {
    meetingPhase == MIdle,
    not(dictationActive(dictationPhase)),
    not(pendingDictationCancel),
    hwOwner == NoOwner,
    meetingPhase' = MPreparing,
    dictationPhase' = dictationPhase,
    hwOwner' = hwOwner,
    uiSessionID' = uiSessionID,
    pendingDictationCancel' = pendingDictationCancel
  }

  // Meeting preflight finishes -> re-checks dictation before acquiring hardware.
  action meetingPreflightSucceeds: bool = all {
    meetingPhase == MPreparing,
    not(dictationActive(dictationPhase)),
    not(pendingDictationCancel),
    hwOwner == NoOwner,
    meetingPhase' = MRecording,
    hwOwner' = OwnedByMeeting,
    dictationPhase' = dictationPhase,
    uiSessionID' = uiSessionID,
    pendingDictationCancel' = pendingDictationCancel
  }

  // Meeting preflight aborts or is blocked -> back to MIdle without touching hardware.
  action meetingPreflightAborts: bool = all {
    meetingPhase == MPreparing,
    meetingPhase' = MIdle,
    dictationPhase' = dictationPhase,
    hwOwner' = hwOwner,
    uiSessionID' = uiSessionID,
    pendingDictationCancel' = pendingDictationCancel
  }

  // Stop meeting recording -> releases meeting hardware.
  action stopMeeting: bool = all {
    meetingPhase == MRecording,
    hwOwner == OwnedByMeeting,
    meetingPhase' = MIdle,
    hwOwner' = NoOwner,
    dictationPhase' = dictationPhase,
    uiSessionID' = uiSessionID,
    pendingDictationCancel' = pendingDictationCancel
  }

  action step = any {
    startDictation,
    dictationPrepared,
    dictationActivateSucceeds,
    dictationActivateFails,
    stopDictation,
    dictationProcessingCompletes,
    cancelDictation,
    drainDictationCancel,
    resetDictationTerminal,
    beginMeetingPreparing,
    meetingPreflightSucceeds,
    meetingPreflightAborts,
    stopMeeting,
  }

  // =========================================================================
  // SAFETY INVARIANTS
  // =========================================================================

  // INV-1: Dictation and Meeting can never be simultaneously admitted (including Meeting preparing).
  val invMutualExclusion =
    not(dictationActive(dictationPhase) and meetingBusy(meetingPhase))

  // INV-2: Hardware owner matches the active subsystem when no cancellation drain is pending.
  val invHardwareOwnerConsistent = all {
    (hwOwner == OwnedByMeeting) implies (meetingPhase == MRecording),
    (hwOwner == OwnedByDictation and not(pendingDictationCancel)) implies dictationActive(dictationPhase),
  }

  // INV-3: When both subsystems are quiescent and cancel chain is drained, hardware is always released.
  val invNoHardwareLeak =
    (not(dictationActive(dictationPhase)) and meetingPhase != MRecording and not(pendingDictationCancel))
      implies (hwOwner == NoOwner)
}
