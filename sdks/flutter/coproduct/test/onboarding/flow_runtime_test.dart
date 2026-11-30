import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:coproduct/src/onboarding/flow_runtime.dart';
import 'package:coproduct/src/onboarding/local_progress_store.dart';
import 'package:coproduct/src/onboarding/models/onboarding_flow_graph.dart';
import 'package:coproduct/src/onboarding/coproduct_client.dart';
import 'package:coproduct/src/paywall/guarded_analytics.dart';
import 'package:coproduct/src/paywall/paywall_analytics.dart';

class FakeCoproductClient implements CoproductClient {
  final Map<String, String> flags;
  final Map<String, OnboardingFlowGraph> flows;
  FakeCoproductClient({this.flags = const {}, this.flows = const {}});

  @override
  String? resolveStringFlag(String flagKey) => flags[flagKey];

  @override
  Future<OnboardingFlowGraph?> fetchOnboardingFlow(String flowId) async =>
      flows[flowId];

  @override
  Map<String, Object> get sdkContextAttributes => {'platform': 'ios'};

  @override
  Set<String> get sdkContextSegmentKeys => {};

  int refreshCallCount = 0;

  @override
  Future<void> refresh() async {
    refreshCallCount++;
  }
}

class FakeFlowAnalytics implements FlowAnalytics {
  final List<
    ({String eventType, String sessionId, String? flowId, String? screenId})
  >
  tracked = [];
  final List<String> order = [];
  int flushes = 0;

  @override
  String? beginSession() => 'session-1';

  @override
  void track({
    required String eventType,
    required String sessionId,
    String? flowId,
    String? screenId,
  }) {
    tracked.add((
      eventType: eventType,
      sessionId: sessionId,
      flowId: flowId,
      screenId: screenId,
    ));
    order.add('track:$eventType');
  }

  @override
  void notePaywallRequested(String paywallId) => order.add('note:$paywallId');

  @override
  void noteFlowVersion(String flowId, int version) =>
      order.add('version:$flowId:$version');

  @override
  void flush() => flushes++;

  final List<String> placementReads = [];
  final List<
    ({
      String flowId,
      String screenId,
      String screenHtml,
      Map<String, List<String>> answers,
    })
  >
  answers = [];

  @override
  void notePlacementRead(String flagKey) => placementReads.add(flagKey);

  @override
  void trackAnswers({
    required String flowId,
    required String screenId,
    required String screenHtml,
    required Map<String, List<String>> answers,
  }) {
    order.add('answers:$screenId');
    this.answers.add((
      flowId: flowId,
      screenId: screenId,
      screenHtml: screenHtml,
      answers: answers,
    ));
  }
}

class ThrowingFlowAnalytics implements FlowAnalytics {
  @override
  String? beginSession() => throw StateError('analytics down');

  @override
  void track({
    required String eventType,
    required String sessionId,
    String? flowId,
    String? screenId,
  }) => throw StateError('analytics down');

  @override
  void notePaywallRequested(String paywallId) =>
      throw StateError('analytics down');

  @override
  void noteFlowVersion(String flowId, int version) =>
      throw StateError('analytics down');

  @override
  void notePlacementRead(String flagKey) => throw StateError('analytics down');

  @override
  void trackAnswers({
    required String flowId,
    required String screenId,
    required String screenHtml,
    required Map<String, List<String>> answers,
  }) => throw StateError('analytics down');

  @override
  void flush() => throw StateError('analytics down');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  final graph = OnboardingFlowGraph.fromJson({
    'startScreenId': 'welcome',
    'screens': [
      {
        'id': 'welcome',
        'html': '<p>Hi</p>',
        'transitions': [],
        'defaultNext': {'type': 'complete'},
      },
    ],
  });

  test('buildShellHtml assembles the graph into a shell document', () {
    final client = FakeCoproductClient(flows: {'f-1': graph});
    final runtime = FlowRuntime(
      client: client,
      progressStore: LocalProgressStore(),
    );

    final html = runtime.buildShellHtml(graph: graph, flowId: 'f-1');
    expect(html, contains('data-screen-id="welcome"'));
  });

  test(
    'handleNavigationRequest routes a track action to onEvent and returns prevent',
    () async {
      final events = <String>[];
      final client = FakeCoproductClient(flows: {'f-1': graph});
      final runtime = FlowRuntime(
        client: client,
        progressStore: LocalProgressStore(),
        flowId: 'f-1',
        flowVersion: 1,
        onEvent: (event, screenId, answers) async {
          events.add(event);
        },
      );

      final decision = await runtime.handleNavigationRequest(
        'coproduct-action:track?event=screen_viewed&screenId=welcome',
      );

      expect(decision, FlowNavigationDecision.prevent);
      expect(events, ['screen_viewed']);
    },
  );

  test('a track event persists progress before onEvent fires', () async {
    final client = FakeCoproductClient(flows: {'f-1': graph});
    final store = LocalProgressStore();
    var savedBeforeCallback = false;

    final runtime = FlowRuntime(
      client: client,
      progressStore: store,
      flowId: 'f-1',
      flowVersion: 3,
      onEvent: (event, screenId, answers) async {
        final progress = await store.load(flowId: 'f-1');
        savedBeforeCallback = progress != null && progress.screenId == screenId;
      },
    );

    await runtime.handleNavigationRequest(
      'coproduct-action:track?event=screen_viewed&screenId=welcome',
    );
    expect(savedBeforeCallback, isTrue);
  });

  test(
    'handleNavigationRequest routes requestPermission to onRequestPermission',
    () async {
      String? requestedPermission;
      final client = FakeCoproductClient(flows: {'f-1': graph});
      final runtime = FlowRuntime(
        client: client,
        progressStore: LocalProgressStore(),
        flowId: 'f-1',
        flowVersion: 1,
        onRequestPermission: (permission) async {
          requestedPermission = permission;
        },
      );

      await runtime.handleNavigationRequest(
        'coproduct-action:requestPermission?permission=notifications',
      );
      expect(requestedPermission, 'notifications');
    },
  );

  test(
    'handleNavigationRequest allows a non-coproduct-action URL to navigate normally',
    () async {
      final client = FakeCoproductClient(flows: {'f-1': graph});
      final runtime = FlowRuntime(
        client: client,
        progressStore: LocalProgressStore(),
      );

      final decision = await runtime.handleNavigationRequest(
        'https://example.com',
      );
      expect(decision, FlowNavigationDecision.navigate);
    },
  );

  test(
    'a request action for requestPermission calls the injected requestPermission function and resolves with its status',
    () async {
      final client = FakeCoproductClient(flows: {'f-1': graph});
      final resolved = <(String, Map<String, String>)>[];
      final runtime = FlowRuntime(
        client: client,
        progressStore: LocalProgressStore(),
        flowId: 'f-1',
        flowVersion: 1,
        requestPermission: (permission) async {
          expect(permission, 'camera');
          return {'status': 'granted'};
        },
      );
      runtime.attachResolver((requestId, response) async {
        resolved.add((requestId, response));
      });

      final decision = await runtime.handleNavigationRequest(
        'coproduct-action:request?operation=requestPermission&requestId=req-1&param_permission=camera',
      );

      expect(decision, FlowNavigationDecision.prevent);
      await Future<void>.delayed(
        Duration.zero,
      ); // let the detached async work flush
      // Compared field-by-field rather than via `expect(resolved, [(...)])`:
      // record equality falls back to Map's identity-based `==`, so two
      // separately-constructed maps with equal contents never compare equal
      // as record fields even though `equals()` deep-compares a bare Map.
      expect(resolved, hasLength(1));
      expect(resolved.single.$1, 'req-1');
      expect(resolved.single.$2, {'status': 'granted'});
    },
  );

  test(
    'a request action for a custom operation dispatches to onNativeOperation',
    () async {
      final client = FakeCoproductClient(flows: {'f-1': graph});
      final resolved = <(String, Map<String, String>)>[];
      final runtime = FlowRuntime(
        client: client,
        progressStore: LocalProgressStore(),
        flowId: 'f-1',
        flowVersion: 1,
        onNativeOperation: (operation, params) async {
          expect(operation, 'fetchPlan');
          expect(params, {'goal': 'lose_weight'});
          return {'status': 'ok', 'planName': 'Pro'};
        },
      );
      runtime.attachResolver((requestId, response) async {
        resolved.add((requestId, response));
      });

      await runtime.handleNavigationRequest(
        'coproduct-action:request?operation=fetchPlan&requestId=req-2&param_goal=lose_weight',
      );
      await Future<void>.delayed(Duration.zero);

      expect(resolved, hasLength(1));
      expect(resolved.single.$1, 'req-2');
      expect(resolved.single.$2, {'status': 'ok', 'planName': 'Pro'});
    },
  );

  test(
    'a custom operation with no onNativeOperation registered resolves with a status:error, never hangs',
    () async {
      final client = FakeCoproductClient(flows: {'f-1': graph});
      final resolved = <(String, Map<String, String>)>[];
      final runtime = FlowRuntime(
        client: client,
        progressStore: LocalProgressStore(),
        flowId: 'f-1',
        flowVersion: 1,
      );
      runtime.attachResolver((requestId, response) async {
        resolved.add((requestId, response));
      });

      await runtime.handleNavigationRequest(
        'coproduct-action:request?operation=fetchPlan&requestId=req-3',
      );
      await Future<void>.delayed(Duration.zero);

      expect(resolved.single.$1, 'req-3');
      expect(resolved.single.$2['status'], 'error');
    },
  );

  test(
    'onNativeOperation throwing resolves with status:error instead of an uncaught exception',
    () async {
      final client = FakeCoproductClient(flows: {'f-1': graph});
      final resolved = <(String, Map<String, String>)>[];
      final runtime = FlowRuntime(
        client: client,
        progressStore: LocalProgressStore(),
        flowId: 'f-1',
        flowVersion: 1,
        onNativeOperation: (operation, params) async {
          throw StateError('boom');
        },
      );
      runtime.attachResolver((requestId, response) async {
        resolved.add((requestId, response));
      });

      await runtime.handleNavigationRequest(
        'coproduct-action:request?operation=fetchPlan&requestId=req-4',
      );
      await Future<void>.delayed(Duration.zero);

      expect(resolved.single.$2['status'], 'error');
    },
  );

  test(
    'a throwing injected requestPermission resolves with status:error instead of an uncaught exception',
    () async {
      final client = FakeCoproductClient(flows: {'f-1': graph});
      final resolved = <(String, Map<String, String>)>[];
      final runtime = FlowRuntime(
        client: client,
        progressStore: LocalProgressStore(),
        flowId: 'f-1',
        flowVersion: 1,
        requestPermission: (permission) async {
          throw StateError('boom');
        },
      );
      runtime.attachResolver((requestId, response) async {
        resolved.add((requestId, response));
      });

      await runtime.handleNavigationRequest(
        'coproduct-action:request?operation=requestPermission&requestId=req-6&param_permission=camera',
      );
      await Future<void>.delayed(Duration.zero);

      expect(resolved.single.$1, 'req-6');
      expect(resolved.single.$2['status'], 'error');
      expect(resolved.single.$2['message'], contains('boom'));
    },
  );

  test(
    'handleNavigationRequest returns prevent immediately without waiting for a slow operation to finish',
    () async {
      final client = FakeCoproductClient(flows: {'f-1': graph});
      final completer = Completer<Map<String, String>>();
      final runtime = FlowRuntime(
        client: client,
        progressStore: LocalProgressStore(),
        flowId: 'f-1',
        flowVersion: 1,
        onNativeOperation: (operation, params) => completer.future,
      );
      runtime.attachResolver((requestId, response) async {});

      final decision = await runtime.handleNavigationRequest(
        'coproduct-action:request?operation=fetchPlan&requestId=req-5',
      );

      expect(
        decision,
        FlowNavigationDecision.prevent,
      ); // returned before completer.complete() below
      completer.complete({'status': 'ok'});
    },
  );

  group('analytics', () {
    FlowRuntime runtimeWith(
      FakeFlowAnalytics analytics, {
      PaywallCallback? onShowPaywall,
    }) => FlowRuntime(
      client: FakeCoproductClient(flows: {'f-1': graph}),
      progressStore: LocalProgressStore(),
      flowId: 'f-1',
      flowVersion: 1,
      analytics: analytics,
      onShowPaywall: onShowPaywall,
    );

    test('flow_started is reported once however often the shell is built', () {
      final analytics = FakeFlowAnalytics();
      final runtime = runtimeWith(analytics);

      runtime.buildShellHtml(graph: graph, flowId: 'f-1');
      runtime.buildShellHtml(graph: graph, flowId: 'f-1');

      expect(analytics.tracked.map((t) => t.eventType), ['flow_started']);
      expect(analytics.tracked.single.sessionId, 'session-1');
      expect(analytics.tracked.single.flowId, 'f-1');
    });

    for (final event in [
      'screen_viewed',
      'action_tapped',
      'flow_completed',
      'flow_dismissed',
    ]) {
      test(
        '$event is reported with the flow and screen, never the answers',
        () async {
          final analytics = FakeFlowAnalytics();
          final runtime = runtimeWith(analytics);
          runtime.buildShellHtml(graph: graph, flowId: 'f-1');

          await runtime.handleNavigationRequest(
            'coproduct-action:track?event=$event&screenId=welcome',
          );

          final sent = analytics.tracked[1];
          expect(sent.eventType, event);
          expect(sent.sessionId, 'session-1');
          expect(sent.flowId, 'f-1');
          expect(sent.screenId, 'welcome');
          expect(analytics.flushes, greaterThan(0));
        },
      );
    }

    test('the flow document version is noted before flow_started', () {
      final analytics = FakeFlowAnalytics();
      final runtime = runtimeWith(analytics);
      final versioned = OnboardingFlowGraph.fromJson({
        'startScreenId': 'welcome',
        'version': 8,
        'screens': [
          {
            'id': 'welcome',
            'html': '<p>Hi</p>',
            'transitions': [],
            'defaultNext': {'type': 'complete'},
          },
        ],
      });

      runtime.buildShellHtml(graph: versioned, flowId: 'f-1');

      expect(analytics.order, ['version:f-1:8', 'track:flow_started']);
    });

    test('a flow document without a version notes none', () {
      final analytics = FakeFlowAnalytics();
      final runtime = runtimeWith(analytics);

      runtime.buildShellHtml(graph: graph, flowId: 'f-1');

      expect(analytics.order, ['track:flow_started']);
    });

    test('a track event outside the four is not reported', () async {
      final analytics = FakeFlowAnalytics();
      final runtime = runtimeWith(analytics);
      runtime.buildShellHtml(graph: graph, flowId: 'f-1');

      await runtime.handleNavigationRequest(
        'coproduct-action:track?event=custom_thing&screenId=welcome',
      );

      expect(analytics.tracked.map((t) => t.eventType), ['flow_started']);
    });

    const choiceHtml = '<input type="radio" name="goal" value="sleep">';
    final choiceGraph = OnboardingFlowGraph.fromJson({
      'startScreenId': 'goal',
      'screens': [
        {
          'id': 'goal',
          'html': choiceHtml,
          'transitions': [],
          'defaultNext': {'type': 'complete'},
        },
      ],
    });
    final answersParam = Uri.encodeComponent('{"goal":["sleep"]}');

    test(
      'action_tapped hands the answers and the screen html to trackAnswers',
      () async {
        final analytics = FakeFlowAnalytics();
        final runtime = runtimeWith(analytics);
        runtime.buildShellHtml(graph: choiceGraph, flowId: 'f-1');

        await runtime.handleNavigationRequest(
          'coproduct-action:track?event=action_tapped&screenId=goal&answers=$answersParam',
        );

        final sent = analytics.answers.single;
        expect(sent.flowId, 'f-1');
        expect(sent.screenId, 'goal');
        expect(sent.screenHtml, choiceHtml);
        expect(sent.answers, {
          'goal': ['sleep'],
        });
        expect(analytics.order, [
          'track:flow_started',
          'answers:goal',
          'track:action_tapped',
        ]);
      },
    );

    test('a screen missing from the graph reports no answers', () async {
      final analytics = FakeFlowAnalytics();
      final runtime = runtimeWith(analytics);
      runtime.buildShellHtml(graph: choiceGraph, flowId: 'f-1');

      await runtime.handleNavigationRequest(
        'coproduct-action:track?event=action_tapped&screenId=elsewhere&answers=$answersParam',
      );

      expect(analytics.answers, isEmpty);
    });

    for (final event in ['screen_viewed', 'flow_completed', 'flow_dismissed']) {
      test('$event does not read answers', () async {
        final analytics = FakeFlowAnalytics();
        final runtime = runtimeWith(analytics);
        runtime.buildShellHtml(graph: choiceGraph, flowId: 'f-1');

        await runtime.handleNavigationRequest(
          'coproduct-action:track?event=$event&screenId=goal&answers=$answersParam',
        );

        expect(analytics.answers, isEmpty);
      });
    }

    test(
      'the requested paywall is noted before the host callback runs',
      () async {
        final analytics = FakeFlowAnalytics();
        final runtime = runtimeWith(
          analytics,
          onShowPaywall: (_) async => analytics.order.add('callback'),
        );

        await runtime.handleNavigationRequest(
          'coproduct-action:showPaywall?paywallId=pw_1',
        );

        expect(analytics.order, ['note:pw_1', 'callback']);
      },
    );
  });

  group('analytics failures', () {
    test('a throwing noteFlowVersion is swallowed and reported', () {
      final errors = <String>[];
      final guarded = GuardedFlowAnalytics(
        ThrowingFlowAnalytics(),
        onError: errors.add,
      );

      expect(() => guarded.noteFlowVersion('f-1', 8), returnsNormally);
      expect(errors, hasLength(1));
      expect(errors.single, contains('noteFlowVersion'));
    });

    test('the flow still boots and the host callback still runs', () async {
      final shown = <String>[];
      final runtime = FlowRuntime(
        client: FakeCoproductClient(flows: {'f-1': graph}),
        progressStore: LocalProgressStore(),
        flowId: 'f-1',
        flowVersion: 1,
        analytics: GuardedFlowAnalytics(ThrowingFlowAnalytics()),
        onShowPaywall: (id) async => shown.add(id),
      );

      final html = runtime.buildShellHtml(graph: graph, flowId: 'f-1');
      final track = await runtime.handleNavigationRequest(
        'coproduct-action:track?event=action_tapped&screenId=welcome',
      );
      await runtime.handleNavigationRequest(
        'coproduct-action:showPaywall?paywallId=pw_1',
      );

      expect(html, isNotEmpty);
      expect(track, FlowNavigationDecision.prevent);
      expect(shown, ['pw_1']);
    });
  });
}
