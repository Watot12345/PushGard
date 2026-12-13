import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile/core/audio/sound_cue_service.dart';
import 'package:mobile/core/network/pushgard_api_client.dart';
import 'package:mobile/core/state/player_session_store.dart';
import 'package:mobile/features/match/screens/attempt_summary_screen.dart';
import 'package:mobile/features/match/screens/battle_active_screen.dart';
import 'package:mobile/features/match/screens/framing_screen.dart';
import 'package:mobile/spike/native_camera_controller.dart';

PoseFrame _makePassingPoseFrame(int timestampMs) {
  return PoseFrame(
    timestampMs: timestampMs,
    inferenceMs: 14,
    rotation: 0,
    imageWidth: 640,
    imageHeight: 480,
    landmarks: const {
      'RIGHT_SHOULDER': [200.0, 200.0, 0.0, 0.95],
      'RIGHT_ELBOW': [210.0, 270.0, 0.0, 0.95],
      'RIGHT_WRIST': [215.0, 340.0, 0.0, 0.95],
      'RIGHT_HIP': [350.0, 210.0, 0.0, 0.95],
      'RIGHT_KNEE': [450.0, 230.0, 0.0, 0.95],
      'RIGHT_ANKLE': [540.0, 250.0, 0.0, 0.95],
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const cameraChannel = MethodChannel('com.pushgard/camera_pose');
  const poseEventsChannel = MethodChannel('com.pushgard/pose_events');
  const permissionChannel = MethodChannel(
    'flutter.baseflow.com/permissions/methods',
  );

  setUp(() {
    PlayerSessionStore.instance.resetForTesting();
    SoundCueService.instance.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionChannel, (MethodCall call) async {
          if (call.method == 'requestPermissions') {
            final perms = (call.arguments as List?) ?? const [];
            return {for (final p in perms) p: 1};
          }
          if (call.method == 'checkPermissionStatus') {
            return 1;
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(cameraChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(poseEventsChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(permissionChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  testWidgets(
    '1. FramingScreen countdown selector (3s / 5s / 8s) passes selected countdown to BattleActiveScreen',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: FramingScreen(isBattle: true)),
      );
      await tester.pump();

      expect(find.text('3s'), findsOneWidget);
      expect(find.text('5s'), findsOneWidget);
      expect(find.text('8s'), findsOneWidget);

      await tester.tap(find.text('5s'));
      await tester.pump();

      await tester.tap(find.text('START COUNTDOWN'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(BattleActiveScreen), findsOneWidget);
      expect(find.text('GET SET'), findsOneWidget);
      expect(find.text('5'), findsOneWidget);
    },
  );

  testWidgets(
    '2. FramingScreen AUTO-START triggers BattleActiveScreen after 2.1s of clean passing PoseFrames',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: FramingScreen(isBattle: true)),
      );
      await tester.pump();

      expect(find.text('AUTO-START'), findsOneWidget);
      await tester.tap(find.text('AUTO-START'));
      await tester.pump();

      final state = tester.state<FramingScreenState>(
        find.byType(FramingScreen),
      );

      state.evaluateFramingForTesting(_makePassingPoseFrame(1000));
      await tester.pump();
      expect(find.byType(BattleActiveScreen), findsNothing);

      state.evaluateFramingForTesting(_makePassingPoseFrame(2000));
      await tester.pump();
      expect(find.byType(BattleActiveScreen), findsNothing);

      state.evaluateFramingForTesting(_makePassingPoseFrame(3100));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byType(BattleActiveScreen), findsOneWidget);
      expect(find.text('GET SET'), findsOneWidget);
    },
  );

  testWidgets(
    '3. AttemptSummaryScreen renders FORM BREAKDOWN metrics and SHARE RESULT copies summary with SnackBar',
    (WidgetTester tester) async {
      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (
            MethodCall call,
          ) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>?;
              copiedText = args?['text'] as String?;
            }
            return null;
          });

      await tester.pumpWidget(
        const MaterialApp(
          home: AttemptSummaryScreen(
            validReps: 28,
            opponentReps: 20,
            shallowReps: 3,
            noLockoutReps: 2,
            bodyLineReps: 1,
            maxComboStreak: 14,
            isBattle: true,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('FORM BREAKDOWN'), findsOneWidget);
      expect(find.text('Shallow'), findsOneWidget);
      expect(find.text('No Lockout'), findsOneWidget);
      expect(find.text('Hip Sag'), findsOneWidget);
      expect(find.text('Best Streak'), findsOneWidget);
      expect(find.text('3'), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
      expect(find.text('14'), findsOneWidget);

      final shareBtn = find.text('SHARE RESULT');
      expect(shareBtn, findsOneWidget);
      await tester.ensureVisible(shareBtn);
      await tester.pumpAndSettle();

      await tester.tap(shareBtn);
      await tester.pumpAndSettle();

      expect(copiedText, isNotNull);
      expect(copiedText, contains('PushGard'));
      expect(copiedText, contains('28'));
      expect(copiedText, contains('14'));
      expect(copiedText, contains('EGO'));
      expect(find.byType(SnackBar), findsOneWidget);
    },
  );

  testWidgets(
    '4. BattleActiveScreen emits countdown audio cue once when 60s timer reaches 10.0s remaining',
    (WidgetTester tester) async {
      final playedCues = <String>[];
      SoundCueService.instance.onCueForTesting = playedCues.add;

      await tester.pumpWidget(
        const MaterialApp(home: BattleActiveScreen(isBattle: false)),
      );

      // Finish 3-2-1 countdown
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));

      playedCues.clear();

      // Advance 49s -> 11.0s remaining (not yet <= 10.0s)
      await tester.pump(const Duration(seconds: 49));
      expect(playedCues, isNot(contains('countdown')));

      // Advance 1.2s -> ~9.8s remaining (<= 10.0s triggers final-push cue)
      await tester.pump(const Duration(milliseconds: 1200));
      expect(playedCues, contains('countdown'));

      // Advance another 2s -> should only fire once
      await tester.pump(const Duration(seconds: 2));
      expect(playedCues.where((cue) => cue == 'countdown').length, equals(1));
    },
  );

  testWidgets(
    '5. BattleActiveScreen uses existing joined serverMatchId instead of creating a duplicate match',
    (WidgetTester tester) async {
      final calledPaths = <String>[];
      final mockClient = MockClient((request) async {
        calledPaths.add('${request.method} ${request.url.path}');
        if (request.url.path == '/api/matches/42/start') {
          return http.Response(jsonEncode({'nonce': 'nonce-joined-42'}), 200);
        }
        return http.Response(jsonEncode({'message': 'unexpected'}), 500);
      });
      final api = PushgardApiClient(
        baseUrl: 'https://api.test/api',
        httpClient: mockClient,
      )..setToken('tok-123');

      await tester.pumpWidget(
        MaterialApp(
          home: BattleActiveScreen(
            isBattle: true,
            serverMatchId: 42,
            apiClient: api,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(calledPaths, contains('POST /api/matches/42/start'));
      expect(calledPaths, isNot(contains('POST /api/matches')));
    },
  );

  testWidgets(
    '6. FramingScreen countdown/AUTO-START controls have zero overflow on 320x568 with 1.30x font scale',
    (WidgetTester tester) async {
      tester.view.physicalSize = const Size(640, 1136);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        const MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(1.30)),
          child: MaterialApp(home: FramingScreen(isBattle: true)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('3s'), findsOneWidget);
      expect(find.text('AUTO-START'), findsOneWidget);
      expect(tester.takeException(), isNull);
      // Pinned controls must be on-screen and tappable without scrolling.
      expect(find.text('START COUNTDOWN').hitTestable(), findsOneWidget);
      expect(find.text('8s').hitTestable(), findsOneWidget);
      expect(find.text('AUTO-START').hitTestable(), findsOneWidget);
    },
  );
}
