import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/network/windows_vpn_protection.dart';

void main() {
  group('Windows VPN protection state', () {
    test('non-Windows platforms do not query or mutate the native policy', () {
      final native = _FakeWindowsVpnNative()..armedValue = true;
      final protection = WindowsVpnProtection(applies: false, native: native);
      addTearDown(protection.dispose);

      expect(protection.requiresProxy, isFalse);
      expect(protection.refresh(), isTrue);
      protection.prepare();
      expect(protection.release(), isTrue);
      expect(protection.matchesConfig('/tmp/config.json', selectedTag: 'chosen'), isFalse);
      expect(native.armedReads, 0);
      expect(native.prepareCalls, 0);
      expect(native.releaseCalls, 0);
      expect(native.matchesCalls, 0);
    });

    test('unknown native state stays fail-closed and requires the proxy', () {
      final native = _FakeWindowsVpnNative()..armedError = StateError('WFP unavailable');
      final protection = WindowsVpnProtection(applies: true, native: native);
      addTearDown(protection.dispose);

      expect(protection.state, WindowsVpnProtectionState.unknown);
      expect(protection.isArmed, isFalse, reason: 'unknown is not confirmation that WFP policy is armed');
      expect(
        protection.canDisableProtection,
        isFalse,
        reason: 'unknown alone does not authorize releasing an unobserved policy',
      );
      expect(protection.requiresProxy, isTrue, reason: 'an unobserved Windows policy starts fail-closed');
      expect(protection.refresh(), isFalse);
      expect(protection.state, WindowsVpnProtectionState.unknown);
      expect(protection.isArmed, isFalse);
      expect(protection.canDisableProtection, isFalse);
      expect(protection.requiresProxy, isTrue, reason: 'failed native state reads must not permit direct HTTP');
    });

    test('incomplete native state stays fail-closed and remains explicitly releasable on a cold process', () {
      final native = _FakeWindowsVpnNative()..armedError = const WindowsVpnProtectionIncomplete();
      final protection = WindowsVpnProtection(applies: true, native: native);
      addTearDown(protection.dispose);

      expect(protection.state, WindowsVpnProtectionState.unknown);
      expect(protection.requiresProxy, isTrue);
      expect(protection.canDisableProtection, isFalse);

      expect(protection.refresh(), isFalse);
      expect(protection.state, WindowsVpnProtectionState.unknown);
      expect(protection.isArmed, isFalse, reason: 'incomplete native state is not proof that policy is armed');
      expect(protection.requiresProxy, isTrue, reason: 'incomplete native state must retain fail-closed routing');
      expect(
        protection.canDisableProtection,
        isTrue,
        reason: 'an incomplete native snapshot may hide retained policy and must offer explicit release',
      );
      expect(native.armedReads, 1);

      native
        ..armedError = null
        ..armedValue = false;
      expect(protection.release(), isTrue);
      expect(native.releaseCalls, 1);
      expect(native.armedReads, 2, reason: 'release must confirm that the native policy is absent');
      expect(protection.state, WindowsVpnProtectionState.disarmed);
      expect(protection.isArmed, isFalse);
      expect(protection.canDisableProtection, isFalse);
      expect(protection.requiresProxy, isFalse);
    });

    test('a clean cold Windows launch remains unknown until the native policy is read', () {
      final native = _FakeWindowsVpnNative()..armedValue = false;
      final protection = WindowsVpnProtection(applies: true, native: native);
      addTearDown(protection.dispose);

      expect(protection.state, WindowsVpnProtectionState.unknown);
      expect(protection.isArmed, isFalse);
      expect(protection.requiresProxy, isTrue, reason: 'unknown must remain fail-closed before its first read');
      expect(protection.canDisableProtection, isFalse);
      expect(native.armedReads, 0);

      expect(protection.refresh(), isTrue);
      expect(protection.state, WindowsVpnProtectionState.disarmed);
      expect(protection.isArmed, isFalse);
      expect(protection.requiresProxy, isFalse);
      expect(protection.canDisableProtection, isFalse);
    });

    test('refresh follows the authoritative native armed state', () {
      final native = _FakeWindowsVpnNative()..armedValue = false;
      final protection = WindowsVpnProtection(applies: true, native: native);
      addTearDown(protection.dispose);

      expect(protection.state, WindowsVpnProtectionState.unknown);
      expect(protection.requiresProxy, isTrue);
      expect(protection.refresh(), isTrue);
      expect(protection.state, WindowsVpnProtectionState.disarmed);
      expect(protection.isArmed, isFalse);
      expect(protection.canDisableProtection, isFalse);
      expect(protection.requiresProxy, isFalse);

      native.armedValue = true;
      expect(protection.refresh(), isTrue);
      expect(protection.state, WindowsVpnProtectionState.armed);
      expect(protection.isArmed, isTrue);
      expect(protection.canDisableProtection, isTrue);
      expect(protection.requiresProxy, isTrue);
    });

    test('a new app instance restores proxy-only routing from persistent native policy', () {
      final native = _FakeWindowsVpnNative();
      final beforeRestart = WindowsVpnProtection(applies: true, native: native);
      beforeRestart.prepare();
      expect(beforeRestart.requiresProxy, isTrue);

      beforeRestart.dispose();
      final afterRestart = WindowsVpnProtection(applies: true, native: native);
      addTearDown(afterRestart.dispose);
      expect(afterRestart.requiresProxy, isTrue, reason: 'unknown startup state defaults to the protected route');
      expect(afterRestart.refresh(), isTrue);
      expect(afterRestart.requiresProxy, isTrue, reason: 'the persisted native deny policy survives app recreation');
    });

    test('prepare marks protection required before reporting native failure', () {
      final native = _FakeWindowsVpnNative()..prepareError = StateError('could not persist WFP policy');
      final protection = WindowsVpnProtection(applies: true, native: native);
      addTearDown(protection.dispose);

      expect(() => protection.prepare(), throwsStateError);
      expect(native.prepareCalls, 1);
      expect(protection.state, WindowsVpnProtectionState.unknown);
      expect(protection.isArmed, isFalse);
      expect(
        protection.canDisableProtection,
        isTrue,
        reason: 'a failed prepare may have persisted policy and can be explicitly released',
      );
      expect(protection.requiresProxy, isTrue);
    });

    test('release is accepted only after native state confirms the policy is absent', () {
      final native = _FakeWindowsVpnNative()
        ..armedValue = true
        ..armedAfterRelease = false;
      final protection = WindowsVpnProtection(applies: true, native: native);
      addTearDown(protection.dispose);

      expect(protection.release(), isTrue);
      expect(native.releaseCalls, 1);
      expect(native.armedReads, 1);
      expect(protection.state, WindowsVpnProtectionState.disarmed);
      expect(protection.isArmed, isFalse);
      expect(protection.canDisableProtection, isFalse);
      expect(protection.requiresProxy, isFalse);
    });

    test('release remains fail-closed when native policy remains armed or release errors', () {
      final native = _FakeWindowsVpnNative()..armedValue = true;
      final protection = WindowsVpnProtection(applies: true, native: native);
      addTearDown(protection.dispose);

      expect(protection.release(), isFalse);
      expect(protection.state, WindowsVpnProtectionState.armed);
      expect(protection.isArmed, isTrue);
      expect(protection.canDisableProtection, isTrue);
      expect(protection.requiresProxy, isTrue);

      native.releaseError = StateError('explicit release failed');
      expect(protection.release(), isFalse);
      expect(protection.state, WindowsVpnProtectionState.unknown);
      expect(protection.isArmed, isFalse);
      expect(protection.canDisableProtection, isTrue, reason: 'failed explicit release must remain retryable');
      expect(protection.requiresProxy, isTrue);

      native.releaseError = null;
      native.armedValue = false;
      expect(protection.refresh(), isTrue);
      expect(protection.state, WindowsVpnProtectionState.disarmed);
      expect(protection.canDisableProtection, isFalse, reason: 'a confirmed clean policy clears the retry latch');
      expect(protection.requiresProxy, isFalse);
    });

    test('runtime matching forwards path and selected tag and rejects native errors', () {
      final native = _FakeWindowsVpnNative()..matchesValue = true;
      final protection = WindowsVpnProtection(applies: true, native: native);
      addTearDown(protection.dispose);

      expect(
        protection.matchesConfig(
          '/tmp/prepared.json',
          selectedTag: 'Chosen',
          optionsJson: '{"route":{"final":"direct"}}',
        ),
        isTrue,
      );
      expect(native.lastMatchedPath, '/tmp/prepared.json');
      expect(native.lastSelectedTag, 'Chosen');
      expect(native.lastOptionsJson, '{"route":{"final":"direct"}}');

      expect(protection.matchesConfig('/tmp/prepared.json'), isTrue);
      expect(native.lastSelectedTag, '');
      expect(native.lastOptionsJson, '');

      native.matchesError = StateError('active native runtime unavailable');
      expect(protection.matchesConfig('/tmp/prepared.json', selectedTag: 'Chosen'), isFalse);
    });

    test('runtime matching compares the freshly requested desired options', () {
      final native = _FakeWindowsVpnNative()..activeOptionsJson = '{"route":{"final":"direct"}}';
      final protection = WindowsVpnProtection(applies: true, native: native);
      addTearDown(protection.dispose);

      expect(
        protection.matchesConfig(
          '/tmp/prepared.json',
          selectedTag: 'Chosen',
          optionsJson: '{"route":{"final":"direct"}}',
        ),
        isTrue,
      );
      expect(
        protection.matchesConfig(
          '/tmp/prepared.json',
          selectedTag: 'Chosen',
          optionsJson: '{"route":{"final":"proxy"}}',
        ),
        isFalse,
        reason: 'a stale native settings snapshot must not make newly requested options appear active',
      );
    });
  });
}

final class _FakeWindowsVpnNative implements WindowsVpnNative {
  bool armedValue = false;
  bool? armedAfterRelease;
  Object? armedError;
  Object? prepareError;
  Object? releaseError;
  Object? matchesError;
  bool matchesValue = false;
  String? activeOptionsJson;
  int armedReads = 0;
  int prepareCalls = 0;
  int releaseCalls = 0;
  int matchesCalls = 0;
  String? lastMatchedPath;
  String? lastSelectedTag;
  String? lastOptionsJson;

  @override
  bool get armed {
    armedReads++;
    final error = armedError;
    if (error != null) throw error;
    return armedValue;
  }

  @override
  void prepare() {
    prepareCalls++;
    final error = prepareError;
    if (error != null) throw error;
    armedValue = true;
  }

  @override
  void release() {
    releaseCalls++;
    final error = releaseError;
    if (error != null) throw error;
    final nextArmedValue = armedAfterRelease;
    if (nextArmedValue != null) armedValue = nextArmedValue;
  }

  @override
  bool matchesConfig(String path, String selectedTag, String optionsJson) {
    matchesCalls++;
    lastMatchedPath = path;
    lastSelectedTag = selectedTag;
    lastOptionsJson = optionsJson;
    final error = matchesError;
    if (error != null) throw error;
    final activeOptions = activeOptionsJson;
    if (activeOptions != null) return optionsJson == activeOptions;
    return matchesValue;
  }
}
