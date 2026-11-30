import 'screen.dart';

class OnboardingFlowGraph {
  final String startScreenId;
  final List<Screen> screens;

  /// The published version of the flow this graph came from, when the
  /// document that delivered it says. Onboarding events carry it as
  /// `flow_version`, and an answer is recorded only when the version is known
  final int? version;

  const OnboardingFlowGraph({
    required this.startScreenId,
    required this.screens,
    this.version,
  });

  /// Parses a graph. A non-negative integer `version` key is read as the
  /// flow's version, and any other value is ignored
  factory OnboardingFlowGraph.fromJson(Map<String, dynamic> json) {
    final version = json['version'];
    return OnboardingFlowGraph(
      startScreenId: json['startScreenId'] as String,
      screens: (json['screens'] as List)
          .map((s) => Screen.fromJson(s as Map<String, dynamic>))
          .toList(),
      version: version is int && version >= 0 ? version : null,
    );
  }

  Screen? screenById(String id) {
    for (final screen in screens) {
      if (screen.id == id) return screen;
    }
    return null;
  }
}
