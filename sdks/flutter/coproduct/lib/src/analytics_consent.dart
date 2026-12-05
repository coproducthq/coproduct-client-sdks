/// The user's answer to Apple's App Tracking Transparency prompt, reduced to
/// whether it lets analytics events leave the device. Android has no such
/// prompt and always reports [allowed]
enum TrackingAuthorization { allowed, refused }

/// Decides whether analytics may be sent. Events go out only while the host
/// allows analytics and, when `respectsTrackingAuthorization` is set, the user
/// has not refused tracking. The decision reaches the core through the apply
/// callback, which turns collection off and drops queued events whenever it
/// turns false.
///
/// Package-internal: exported from neither barrel
final class AnalyticsConsent {
  AnalyticsConsent({
    required bool hostEnabled,
    required this.respectsTrackingAuthorization,
    required Future<TrackingAuthorization> Function() readTracking,
  }) : _hostEnabled = hostEnabled,
       _readTracking = readTracking;

  /// Whether a refused tracking answer stops events
  final bool respectsTrackingAuthorization;
  final Future<TrackingAuthorization> Function() _readTracking;
  bool _hostEnabled;
  TrackingAuthorization _tracking = TrackingAuthorization.allowed;
  bool? _applied;
  void Function(bool enabled)? _apply;
  bool _stopped = false;
  // Bumped by each read, so a slow read that settles after a newer one cannot
  // overwrite the newer answer
  int _readSequence = 0;

  /// Whether analytics may be sent right now. The core starts with this value
  bool get isEnabled =>
      _hostEnabled && _tracking == TrackingAuthorization.allowed;

  /// Reads the first tracking answer, before the core starts. A failed read
  /// leaves the answer at allowed, because only a refusal stops events
  Future<void> load() => _read();

  /// Hands decisions to [apply] from now on. The core already holds
  /// [isEnabled], so only a later change reaches [apply]
  void start(void Function(bool enabled) apply) {
    if (_stopped || _apply != null) return;
    _applied = isEnabled;
    _apply = apply;
  }

  /// Records the host's own on or off choice
  void setHostEnabled(bool enabled) {
    _hostEnabled = enabled;
    _publish();
  }

  /// Reads the tracking answer again and passes on any change. A failed read
  /// keeps the last answer, so a failure never turns collection back on after
  /// a refusal
  Future<void> refreshTracking() async {
    await _read();
    _publish();
  }

  void stop() {
    _stopped = true;
    _apply = null;
  }

  Future<void> _read() async {
    if (!respectsTrackingAuthorization) return;
    final sequence = ++_readSequence;
    final TrackingAuthorization answer;
    try {
      answer = await _readTracking();
    } on Object {
      return;
    }
    if (sequence == _readSequence) _tracking = answer;
  }

  // Calls apply only when the decision changed, so a repeated resume does not
  // touch the core
  void _publish() {
    final apply = _apply;
    final effective = isEnabled;
    if (_stopped || apply == null || effective == _applied) return;
    _applied = effective;
    apply(effective);
  }
}
