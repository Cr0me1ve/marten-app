import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/core/network/macos_vpn_protection.dart';
import 'package:marten/core/network/windows_vpn_protection.dart';
import 'package:marten/features/connection/data/connection_repository.dart';
import 'package:marten/features/connection/model/connection_status.dart';
import 'package:marten/features/connection/notifier/connection_notifier.dart';
import 'package:marten/features/home/widget/connection_button.dart';
import 'package:marten/features/profile/model/profile_entity.dart';
import 'package:marten/features/profile/notifier/active_profile_notifier.dart';
import 'package:marten/singbox/model/core_status.dart';

void main() {
  testWidgets('a clean cold Windows launch keeps Connect available while policy is unknown', (tester) async {
    final native = _ButtonWindowsVpnNative()..armedValue = false;
    final protection = WindowsVpnProtection(applies: true, native: native);
    final notifier = _ButtonConnectionNotifier(protection: protection);
    addTearDown(protection.dispose);
    final container = ProviderContainer(
      overrides: [
        translationsProvider.overrideWith((ref) async => Translations()),
        connectionNotifierProvider.overrideWith(() => notifier),
        activeProfileProvider.overrideWith(() => _ButtonActiveProfileNotifier()),
      ],
    );
    addTearDown(container.dispose);
    await container.read(translationsProvider.future);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: Center(child: ConnectionButton(size: 220, windowsProtection: protection)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(protection.state, WindowsVpnProtectionState.unknown);
    expect(find.text('Connect'), findsOneWidget);
    expect(find.text('Traffic blocked'), findsNothing);
    expect(find.text('Disable protection'), findsNothing);
    expect(native.releaseCalls, 0);

    await tester.tap(find.byType(InkWell).first);
    await tester.pump();

    expect(notifier.manualCommands, [ManualConnectionCommand.connect]);
    expect(
      native.releaseCalls,
      0,
      reason: 'a cold Connect must retain native protection until the core route is ready',
    );
  });

  testWidgets('armed protection keeps primary Connect and releases only from the separate control', (tester) async {
    final native = _ButtonWindowsVpnNative()..armedValue = true;
    final protection = WindowsVpnProtection(applies: true, native: native);
    expect(protection.refresh(), isTrue);
    final releaseGate = Completer<void>();
    final notifier = _ButtonConnectionNotifier(protection: protection, releaseGate: releaseGate);
    addTearDown(protection.dispose);
    final container = ProviderContainer(
      overrides: [
        translationsProvider.overrideWith((ref) async => Translations()),
        connectionNotifierProvider.overrideWith(() => notifier),
        activeProfileProvider.overrideWith(() => _ButtonActiveProfileNotifier()),
      ],
    );
    addTearDown(container.dispose);
    await container.read(translationsProvider.future);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: Center(child: ConnectionButton(size: 220, windowsProtection: protection)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Traffic blocked'), findsOneWidget);
    expect(find.text('Disable protection'), findsOneWidget);
    expect(tester.widget<InkWell>(find.byType(InkWell).first).onTap, isNotNull);

    await tester.tap(find.byType(InkWell).first);
    await tester.pump();
    expect(notifier.manualCommands, [ManualConnectionCommand.connect]);
    expect(notifier.disconnectProtectionCalls, 0);
    expect(protection.isArmed, isTrue);
    expect(native.releaseCalls, 0, reason: 'primary Connect cannot remove the retained deny policy');

    await tester.tap(find.widgetWithText(TextButton, 'Disable protection'));
    await tester.pump();
    expect(notifier.disconnectProtectionCalls, 1);
    expect(find.text('Disconnecting...'), findsOneWidget);
    expect(tester.widget<InkWell>(find.byType(InkWell).first).onTap, isNull);

    await tester.tap(find.byType(InkWell).first);
    await tester.pump();
    expect(notifier.manualCommands, [
      ManualConnectionCommand.connect,
    ], reason: 'Connect stays disabled while explicit release is running');
    expect(notifier.disconnectProtectionCalls, 1, reason: 'rapid taps cannot start a second release');

    releaseGate.complete();
    await tester.pumpAndSettle();
    expect(native.releaseCalls, 1);
    expect(protection.state, WindowsVpnProtectionState.disarmed);
    expect(protection.canDisableProtection, isFalse);
    expect(find.text('Traffic blocked'), findsNothing);
    expect(find.text('Disable protection'), findsNothing);
    expect(find.text('Connect'), findsOneWidget);
  });

  testWidgets('failed explicit disable retains armed protection and makes retry available', (tester) async {
    final native = _ButtonWindowsVpnNative()
      ..armedValue = true
      ..releaseError = StateError('native release failed');
    final protection = WindowsVpnProtection(applies: true, native: native);
    expect(protection.refresh(), isTrue);
    final notifier = _ButtonConnectionNotifier(protection: protection);
    addTearDown(protection.dispose);
    final container = ProviderContainer(
      overrides: [
        translationsProvider.overrideWith((ref) async => Translations()),
        connectionNotifierProvider.overrideWith(() => notifier),
        activeProfileProvider.overrideWith(() => _ButtonActiveProfileNotifier()),
      ],
    );
    addTearDown(container.dispose);
    await container.read(translationsProvider.future);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: Center(child: ConnectionButton(size: 220, windowsProtection: protection)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(TextButton, 'Disable protection'));
    await tester.pumpAndSettle();

    expect(notifier.disconnectProtectionCalls, 1);
    expect(notifier.failedDisableCalls, 1);
    expect(protection.state, WindowsVpnProtectionState.unknown);
    expect(protection.isArmed, isFalse, reason: 'a failed state read cannot claim a confirmed armed state');
    expect(
      protection.canDisableProtection,
      isTrue,
      reason: 'failed release remains available for another explicit attempt',
    );
    expect(protection.requiresProxy, isTrue);
    expect(native.releaseCalls, 1, reason: 'the separate retry control owns the failed release attempt');
    expect(find.text('Connect'), findsOneWidget);
    expect(find.text('Traffic blocked'), findsNothing, reason: 'unknown policy must not claim a confirmed armed state');
    expect(find.text('Disable protection'), findsOneWidget, reason: 'the user can retry after the failure report');
  });

  testWidgets(
    'armed macOS protection keeps Connect available and the separate release control authoritative',
    (tester) async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var armedValue = true;
      var releaseCalls = 0;
      final releaseGate = Completer<void>();
      messenger.setMockMethodCallHandler(MacOSVpnProtection.channel, (call) async {
        switch (call.method) {
          case 'protectionState':
            return armedValue ? 1 : 0;
          case 'releaseProtection':
            releaseCalls++;
            await releaseGate.future;
            armedValue = false;
            return true;
          default:
            throw StateError('Unexpected macOS protection method ${call.method}');
        }
      });
      addTearDown(() async {
        if (!releaseGate.isCompleted) releaseGate.complete();
        messenger.setMockMethodCallHandler(MacOSVpnProtection.channel, (call) async {
          if (call.method == 'protectionState') return 0;
          return false;
        });
        await tester.runAsync(() => macosVpnProtection.refresh());
        messenger.setMockMethodCallHandler(MacOSVpnProtection.channel, null);
      });
      await tester.runAsync(() => macosVpnProtection.refresh());

      final windowsProtection = WindowsVpnProtection(applies: false, native: _ButtonWindowsVpnNative());
      final notifier = _ButtonConnectionNotifier(
        protection: windowsProtection,
        macosProtection: macosVpnProtection,
        releaseGate: releaseGate,
      );
      addTearDown(windowsProtection.dispose);
      final container = ProviderContainer(
        overrides: [
          translationsProvider.overrideWith((ref) async => Translations()),
          connectionNotifierProvider.overrideWith(() => notifier),
          activeProfileProvider.overrideWith(() => _ButtonActiveProfileNotifier()),
        ],
      );
      addTearDown(container.dispose);
      await container.read(translationsProvider.future);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: Center(child: ConnectionButton(size: 220, windowsProtection: windowsProtection)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(macosVpnProtection.isArmed, isTrue);
      expect(find.text('Traffic blocked'), findsOneWidget);
      expect(find.text('Disable protection'), findsOneWidget);
      expect(tester.widget<InkWell>(find.byType(InkWell).first).onTap, isNotNull);

      await tester.tap(find.byType(InkWell).first);
      await tester.pump();
      expect(notifier.manualCommands, [ManualConnectionCommand.connect]);
      expect(releaseCalls, 0, reason: 'primary Connect cannot remove the retained macOS deny policy');

      await tester.tap(find.widgetWithText(TextButton, 'Disable protection'));
      await tester.pump();
      expect(notifier.disconnectProtectionCalls, 1);
      expect(releaseCalls, 0, reason: 'the release channel is not called until cleanup finishes');
      expect(find.text('Disconnecting...'), findsOneWidget);
      expect(tester.widget<InkWell>(find.byType(InkWell).first).onTap, isNull);

      releaseGate.complete();
      await tester.pumpAndSettle();
      expect(releaseCalls, 1);
      expect(macosVpnProtection.isArmed, isFalse);
      expect(macosVpnProtection.canDisableProtection, isFalse);
      expect(find.text('Traffic blocked'), findsNothing);
      expect(find.text('Disable protection'), findsNothing);
      expect(find.text('Connect'), findsOneWidget);
    },
    skip: !Platform.isMacOS,
  );

  testWidgets('failed macOS protection release keeps the explicit retry control available', (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var armedValue = true;
    var failRelease = true;
    var releaseCalls = 0;
    messenger.setMockMethodCallHandler(MacOSVpnProtection.channel, (call) async {
      switch (call.method) {
        case 'protectionState':
          return armedValue ? 1 : 0;
        case 'releaseProtection':
          releaseCalls++;
          if (failRelease) return false;
          armedValue = false;
          return true;
        default:
          throw StateError('Unexpected macOS protection method ${call.method}');
      }
    });
    addTearDown(() async {
      messenger.setMockMethodCallHandler(MacOSVpnProtection.channel, (call) async {
        if (call.method == 'protectionState') return 0;
        return false;
      });
      await tester.runAsync(() => macosVpnProtection.refresh());
      messenger.setMockMethodCallHandler(MacOSVpnProtection.channel, null);
    });
    await tester.runAsync(() => macosVpnProtection.refresh());

    final windowsProtection = WindowsVpnProtection(applies: false, native: _ButtonWindowsVpnNative());
    final notifier = _ButtonConnectionNotifier(protection: windowsProtection, macosProtection: macosVpnProtection);
    addTearDown(windowsProtection.dispose);
    final container = ProviderContainer(
      overrides: [
        translationsProvider.overrideWith((ref) async => Translations()),
        connectionNotifierProvider.overrideWith(() => notifier),
        activeProfileProvider.overrideWith(() => _ButtonActiveProfileNotifier()),
      ],
    );
    addTearDown(container.dispose);
    await container.read(translationsProvider.future);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: Center(child: ConnectionButton(size: 220, windowsProtection: windowsProtection)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(TextButton, 'Disable protection'));
    await tester.pumpAndSettle();

    expect(notifier.disconnectProtectionCalls, 1);
    expect(notifier.failedDisableCalls, 1);
    expect(macosVpnProtection.isArmed, isFalse, reason: 'a failed state read cannot claim a confirmed armed state');
    expect(macosVpnProtection.canDisableProtection, isTrue, reason: 'failed release remains available for retry');
    expect(find.text('Traffic blocked'), findsNothing, reason: 'unknown policy must not claim confirmed protection');
    expect(find.text('Disable protection'), findsOneWidget);
    expect(releaseCalls, 1);

    failRelease = false;
    await tester.tap(find.widgetWithText(TextButton, 'Disable protection'));
    await tester.pumpAndSettle();
    expect(releaseCalls, 2);
    expect(macosVpnProtection.canDisableProtection, isFalse);
    expect(find.text('Disable protection'), findsNothing);
  }, skip: !Platform.isMacOS);

  test('loading connection state remains neutral', () {
    expect(connectionButtonStatus(const AsyncLoading()), const Disconnected());
  });

  test('loading retains a visible stop intent from the previous connection state', () {
    final activeIntents = <ConnectionStatus, ManualConnectionCommand>{
      const Connecting(): ManualConnectionCommand.abort,
      const Connected(): ManualConnectionCommand.disconnect,
    };
    for (final entry in activeIntents.entries) {
      final status = entry.key;
      final loadingWithPrevious = const AsyncLoading<ConnectionStatus>().copyWithPrevious(AsyncData(status));

      expect(loadingWithPrevious.valueOrNull, status);
      expect(connectionButtonStatus(loadingWithPrevious), status);
      expect(
        manualConnectionCommandForStatus(connectionButtonStatus(loadingWithPrevious)),
        entry.value,
        reason: 'loading may not turn an active session into a connect action',
      );
    }
  });

  test('authoritative non-null connection states are preserved', () {
    for (final status in const <ConnectionStatus>[Connecting(), Connected(), Disconnecting(), Disconnected()]) {
      expect(connectionButtonStatus(AsyncData(status)), status);
    }
  });

  test('core Started is not rendered Connected until the selected route has been proved', () {
    expect(connectionStatusFromCore(const CoreStatus.starting(), false), const Connecting());
    expect(connectionStatusFromCore(const CoreStatus.started(), false), const Connecting());
    expect(connectionStatusFromCore(const CoreStatus.started(), true), const Connected());
    expect(connectionStatusFromCore(const CoreStatus.stopping(), true), const Disconnecting());
    expect(connectionStatusFromCore(const CoreStatus.stopped(), true), const Disconnected());
  });

  test('an async error with a retained Connecting value is rendered as retryable disconnected', () {
    final failedAfterConnecting = AsyncError<ConnectionStatus>(
      StateError('startup route verification failed'),
      StackTrace.current,
    ).copyWithPrevious(const AsyncData(Connecting()));

    final status = connectionButtonStatus(failedAfterConnecting);

    expect(failedAfterConnecting.valueOrNull, const Connecting(), reason: 'regression fixture retains the stale value');
    expect(status, const Disconnected());
    expect(manualConnectionCommandForStatus(status), ManualConnectionCommand.connect);
    expect(canExecuteManualConnectionCommand(ManualConnectionCommand.connect, status), isTrue);
  });

  test('connecting state remains actionable and uses abort/disconnect intent', () {
    const status = Connecting();

    final mapped = connectionButtonStatus(const AsyncData(status));
    expect(mapped, const Connecting());
    expect(mapped.isSwitching, isTrue);
    expect(manualConnectionCommandForStatus(mapped), ManualConnectionCommand.abort);
    expect(canExecuteManualConnectionCommand(ManualConnectionCommand.abort, mapped), isTrue);
  });

  test('visible Connecting and Connected always map the primary button to a stop intent', () {
    for (final status in const <ConnectionStatus>[Connecting(), Connected()]) {
      final command = manualConnectionCommandForStatus(connectionButtonStatus(AsyncData(status)));
      expect(command, anyOf(ManualConnectionCommand.abort, ManualConnectionCommand.disconnect));
      expect(command, isNot(ManualConnectionCommand.connect));
    }
  });

  test('only a truly idle, non-loading button connects; transitions never issue a second connect', () {
    expect(manualConnectionCommandForStatus(const Disconnected()), ManualConnectionCommand.connect);
    expect(canExecuteManualConnectionCommand(ManualConnectionCommand.connect, const Disconnected()), isTrue);

    for (final status in const <ConnectionStatus>[Connecting(), Connected(), Disconnecting()]) {
      final command = manualConnectionCommandForStatus(status);
      expect(command, isNot(ManualConnectionCommand.connect), reason: '$status is already transitioning or active');
      expect(canExecuteManualConnectionCommand(ManualConnectionCommand.connect, status), isFalse);
    }
  });

  test('normal connecting remains switching while cold-attach verification is absent', () {
    expect(const Connecting().isSwitching, isTrue);
  });

  test(
    'connection button never turns an active session into reconnect and leaves retained active loading actionable',
    () {
      final source = File('lib/features/home/widget/connection_button.dart').readAsStringSync();
      expect(source, isNot(contains('Connecting(existingSessionVerification: true) => t.connection.checking')));
      expect(source, isNot(contains('Connecting(existingSessionVerification: true) => null')));
      expect(source, contains('Connecting() => t.connection.connecting'));
      expect(source, contains('Connecting() || Connected() => () async'));
      expect(source, contains('manualCommand = manualConnectionCommandForStatus(status)'));
      expect(source, contains('connectionButtonStatus(connectionStatus)'));
      expect(source, isNot(contains('connectionButtonStatus(connectionStatus.valueOrNull)')));
      expect(source, contains('state.hasError'));
      expect(source, isNot(contains('configOptionNotifierProvider')));
      expect(source, isNot(contains('requiresReconnect')));
      expect(source, isNot(contains('.reconnect(')));
      expect(source, contains('(protection.isArmed || macosVpnProtection.isArmed) && status is Disconnected'));
      expect(source, contains('protection.canDisableProtection || macosVpnProtection.canDisableProtection'));
      expect(source, contains('releaseInProgress.value ? const Disconnecting()'));
      expect(source, contains("TextButton(\n                              onPressed: onRelease"));
      expect(source, contains('await ref.read(connectionNotifierProvider.notifier).disconnectDesktopProtection();'));
      expect(source, contains('Disconnected() when connectionStatus.isLoading => null'));
    },
  );

  test('only the stroke is animated; static blur and label stay outside the tick builder', () {
    final source = File('lib/features/home/widget/connection_button.dart').readAsStringSync();
    final circleStart = source.indexOf('class _ConnectionCircle');
    final glowStart = source.indexOf('class _CircleGlowPainter', circleStart);
    final strokeStart = source.indexOf('class _CircleStrokePainter', glowStart);
    expect(circleStart, isNonNegative);
    expect(glowStart, isNonNegative);
    expect(strokeStart, isNonNegative);

    final circle = source.substring(circleStart, glowStart);
    final animatedStart = circle.indexOf('child: AnimatedBuilder(');
    final animatedEnd = circle.indexOf('),\n                Center(', animatedStart);
    expect(animatedStart, isNonNegative);
    expect(animatedEnd, greaterThan(animatedStart));
    final animatedStroke = circle.substring(animatedStart, animatedEnd);

    expect(
      circle,
      contains(
        'RepaintBoundary(\n                  child: CustomPaint(\n                    painter: _CircleGlowPainter',
      ),
    );
    expect(circle, contains('RepaintBoundary(\n                  child: AnimatedBuilder('));
    expect(animatedStroke, contains('_CircleStrokePainter('));
    expect(animatedStroke, isNot(contains('_CircleGlowPainter')));
    expect(animatedStroke, isNot(contains('Text(')));
    expect(circle, contains('Semantics(\n      button: true,'), reason: 'button status semantics remain intact');
    expect(circle, contains('label: label,'), reason: 'the status-derived accessible label remains intact');
  });
}

final class _ButtonConnectionNotifier extends ConnectionNotifier {
  _ButtonConnectionNotifier({required this.protection, this.macosProtection, this.releaseGate});

  final WindowsVpnProtection protection;
  final MacOSVpnProtection? macosProtection;
  final Completer<void>? releaseGate;
  int disconnectProtectionCalls = 0;
  int failedDisableCalls = 0;
  final List<ManualConnectionCommand> manualCommands = [];

  @override
  Stream<ConnectionStatus> build() => Stream<ConnectionStatus>.value(const Disconnected());

  @override
  Future<void> executeManualCommand(
    ManualConnectionCommand command, {
    bool queueConnectAfterCurrentOperation = false,
    bool nativeServiceConfirmedInactive = false,
    int? connectIntentGeneration,
    Future<int?> Function()? onConnectTransitionSealed,
  }) async {
    manualCommands.add(command);
  }

  @override
  Future<void> disconnectDesktopProtection() async {
    disconnectProtectionCalls++;
    await releaseGate?.future;
    final macProtection = macosProtection;
    if (macProtection != null) {
      if (!await macProtection.release()) failedDisableCalls++;
    } else if (!protection.release()) {
      failedDisableCalls++;
    }
  }
}

final class _ButtonWindowsVpnNative implements WindowsVpnNative {
  bool armedValue = false;
  int releaseCalls = 0;
  Object? releaseError;

  @override
  bool get armed => armedValue;

  @override
  void prepare() => armedValue = true;

  @override
  void release() {
    releaseCalls++;
    final error = releaseError;
    if (error != null) throw error;
    armedValue = false;
  }

  @override
  bool matchesConfig(String path, String selectedTag, String optionsJson) => false;
}

final class _ButtonActiveProfileNotifier extends ActiveProfile {
  static final ProfileEntity _profile = ProfileEntity.local(
    id: 'active-profile-id',
    active: true,
    name: 'Active profile',
    lastUpdate: DateTime.utc(2026, 11, 14),
  );

  @override
  Stream<ProfileEntity?> build() {
    state = AsyncData(_profile);
    return Stream<ProfileEntity?>.value(_profile);
  }
}
