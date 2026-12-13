import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/device/device_identity.dart';

const _methodChannel = MethodChannel('app.marten.client/method');
const _stableAndroidId = 'android-v1:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const _deviceIdKey = 'marten_device_id';
const _clientSecretKey = 'marten_client_secret';

typedef _StorageCall = ({String method, String? key, String? value, Map<String, String> options});

final class _RecordingSecureStoragePlatform extends FlutterSecureStoragePlatform {
  _RecordingSecureStoragePlatform(Map<String, String> initialValues, {this.failReadKey, this.failWriteKey})
    : values = Map.of(initialValues);

  final Map<String, String> values;
  final String? failReadKey;
  final String? failWriteKey;
  final List<_StorageCall> calls = [];

  void _record(String method, Map<String, String> options, {String? key, String? value}) {
    calls.add((method: method, key: key, value: value, options: Map.of(options)));
  }

  @override
  Future<String?> read({required String key, required Map<String, String> options}) async {
    _record('read', options, key: key);
    if (key == failReadKey) throw PlatformException(code: 'keychain-temporarily-unavailable');
    return values[key];
  }

  @override
  Future<void> write({required String key, required String value, required Map<String, String> options}) async {
    _record('write', options, key: key, value: value);
    if (key == failWriteKey) throw PlatformException(code: 'keychain-temporarily-unavailable');
    values[key] = value;
  }

  @override
  Future<bool> containsKey({required String key, required Map<String, String> options}) async =>
      values.containsKey(key);

  @override
  Future<void> delete({required String key, required Map<String, String> options}) async {
    values.remove(key);
  }

  @override
  Future<Map<String, String>> readAll({required Map<String, String> options}) async {
    _record('readAll', options);
    return Map.of(values);
  }

  @override
  Future<void> deleteAll({required Map<String, String> options}) async {
    _record('deleteAll', options);
    values.clear();
  }
}

void _expectNoBroadStorageOperations(_RecordingSecureStoragePlatform storage) {
  expect(storage.calls.where((call) => call.method == 'readAll' || call.method == 'deleteAll'), isEmpty);
}

void _expectLegacyLoginKeychainOptions(_RecordingSecureStoragePlatform storage) {
  // FlutterSecureStorage selects the macOS option map using the host OS.
  if (!Platform.isMacOS) return;
  expect(storage.calls, isNotEmpty);
  for (final call in storage.calls) {
    expect(call.options['accountName'], 'flutter_secure_storage_service');
    expect(call.options['accessibility'], 'first_unlock_this_device');
    expect(call.options['synchronizable'], 'false');
    expect(call.options['useDataProtectionKeyChain'], 'false');
  }
}

void _mockPlatformIdentity(Future<Object?> Function(MethodCall call) handler) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_methodChannel, handler);
}

ProviderContainer _newContainer() {
  final container = ProviderContainer();
  addTearDown(container.dispose);
  return container;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    FlutterSecureStorage.setMockInitialValues({});
    _mockPlatformIdentity((call) async {
      if (call.method == 'get_stable_device_id') return _stableAndroidId;
      return null;
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_methodChannel, null);
  });

  group('stable Android identity', () {
    test('uses the platform stable id and persists a generated client secret on first read', () async {
      final container = _newContainer();

      final identity = await container.read(deviceIdentityProvider.future);
      const storage = FlutterSecureStorage();

      expect(identity.deviceId, _stableAndroidId);
      expect(identity.clientSecret, isNotEmpty);
      expect(await storage.read(key: 'marten_device_id'), _stableAndroidId);
      expect(await storage.read(key: 'marten_client_secret'), identity.clientSecret);
    });

    test('reuses both persisted values across provider containers and platform id changes', () async {
      final first = _newContainer();
      final original = await first.read(deviceIdentityProvider.future);

      _mockPlatformIdentity((call) async {
        if (call.method == 'get_stable_device_id') return 'android-v1:replacement';
        return null;
      });
      final afterUpdate = await _newContainer().read(deviceIdentityProvider.future);

      expect(afterUpdate.deviceId, original.deviceId);
      expect(afterUpdate.clientSecret, original.clientSecret);
    });

    test('restores the platform id when only the client secret was stored', () async {
      FlutterSecureStorage.setMockInitialValues({'marten_client_secret': 'existing-client-secret'});
      final identity = await _newContainer().read(deviceIdentityProvider.future);

      expect(identity.deviceId, _stableAndroidId);
      expect(identity.clientSecret, 'existing-client-secret');
      expect(await const FlutterSecureStorage().read(key: 'marten_device_id'), _stableAndroidId);
    });

    test('keeps an existing stored identity even when the platform id differs', () async {
      FlutterSecureStorage.setMockInitialValues({
        'marten_device_id': 'legacy-random-device-id',
        'marten_client_secret': 'existing-client-secret',
      });
      _mockPlatformIdentity((call) async {
        if (call.method == 'get_stable_device_id') return 'android-v1:new-platform-value';
        return null;
      });

      final identity = await _newContainer().read(deviceIdentityProvider.future);

      expect(identity.deviceId, 'legacy-random-device-id');
      expect(identity.clientSecret, 'existing-client-secret');
    });
  });

  group('macOS legacy Keychain identity', () {
    void useStorage(_RecordingSecureStoragePlatform storage) {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      FlutterSecureStoragePlatform.instance = storage;
    }

    test('reuses both legacy values across provider containers without writes', () async {
      final storage = _RecordingSecureStoragePlatform({
        _deviceIdKey: 'legacy-random-device-id',
        _clientSecretKey: 'legacy-client-secret',
      });
      useStorage(storage);

      final first = await _newContainer().read(deviceIdentityProvider.future);
      final afterRestart = await _newContainer().read(deviceIdentityProvider.future);

      expect(first.deviceId, 'legacy-random-device-id');
      expect(first.clientSecret, 'legacy-client-secret');
      expect(afterRestart.deviceId, first.deviceId);
      expect(afterRestart.clientSecret, first.clientSecret);
      expect(storage.calls.map((call) => (call.method, call.key)), [
        ('read', _deviceIdKey),
        ('read', _clientSecretKey),
        ('read', _deviceIdKey),
        ('read', _clientSecretKey),
      ]);
      _expectNoBroadStorageOperations(storage);
      _expectLegacyLoginKeychainOptions(storage);
    });

    test('reads both keys before initializing a genuinely missing value', () async {
      final storage = _RecordingSecureStoragePlatform({_deviceIdKey: 'legacy-random-device-id'});
      useStorage(storage);

      final identity = await _newContainer().read(deviceIdentityProvider.future);

      expect(identity.deviceId, 'legacy-random-device-id');
      expect(identity.clientSecret, isNotEmpty);
      expect(storage.values, {_deviceIdKey: 'legacy-random-device-id', _clientSecretKey: identity.clientSecret});
      expect(storage.calls.map((call) => (call.method, call.key)), [
        ('read', _deviceIdKey),
        ('read', _clientSecretKey),
        ('write', _clientSecretKey),
      ]);
      _expectNoBroadStorageOperations(storage);
      _expectLegacyLoginKeychainOptions(storage);
    });

    test('initializes both keys when both are genuinely missing', () async {
      final storage = _RecordingSecureStoragePlatform({});
      useStorage(storage);

      final identity = await _newContainer().read(deviceIdentityProvider.future);

      expect(identity.deviceId, isNotEmpty);
      expect(identity.clientSecret, isNotEmpty);
      expect(storage.values, {_deviceIdKey: identity.deviceId, _clientSecretKey: identity.clientSecret});
      expect(storage.calls.map((call) => (call.method, call.key)), [
        ('read', _deviceIdKey),
        ('read', _clientSecretKey),
        ('write', _deviceIdKey),
        ('write', _clientSecretKey),
      ]);
      _expectNoBroadStorageOperations(storage);
      _expectLegacyLoginKeychainOptions(storage);
    });

    for (final failedKey in [_deviceIdKey, _clientSecretKey]) {
      test('propagates a read error for $failedKey without changing either value', () async {
        final initialValues = {_deviceIdKey: 'legacy-random-device-id', _clientSecretKey: 'legacy-client-secret'};
        final storage = _RecordingSecureStoragePlatform(initialValues, failReadKey: failedKey);
        useStorage(storage);

        await expectLater(_newContainer().read(deviceIdentityProvider.future), throwsA(isA<PlatformException>()));

        expect(storage.values, initialValues);
        expect(storage.calls.map((call) => (call.method, call.key)), [
          ('read', _deviceIdKey),
          if (failedKey == _clientSecretKey) ('read', _clientSecretKey),
        ]);
        _expectNoBroadStorageOperations(storage);
        _expectLegacyLoginKeychainOptions(storage);
      });
    }

    test('propagates a write error without clearing the legacy identity', () async {
      final initialValues = {_deviceIdKey: 'legacy-random-device-id'};
      final storage = _RecordingSecureStoragePlatform(initialValues, failWriteKey: _clientSecretKey);
      useStorage(storage);

      await expectLater(_newContainer().read(deviceIdentityProvider.future), throwsA(isA<PlatformException>()));

      expect(storage.values, initialValues);
      expect(storage.calls.map((call) => (call.method, call.key)), [
        ('read', _deviceIdKey),
        ('read', _clientSecretKey),
        ('write', _clientSecretKey),
      ]);
      _expectNoBroadStorageOperations(storage);
      _expectLegacyLoginKeychainOptions(storage);
    });
  });

  group('platform identity validation and fallback', () {
    test('trims only supported Android stable-id values', () {
      const cases = <({String? input, String? expected})>[
        (input: null, expected: null),
        (input: '', expected: null),
        (input: '   ', expected: null),
        (input: 'ios-vendor-id', expected: null),
        (input: 'android-v2:device', expected: null),
        (input: '  $_stableAndroidId  ', expected: _stableAndroidId),
      ];

      for (final testCase in cases) {
        expect(normalizePlatformDeviceIdForTest(testCase.input), testCase.expected, reason: 'input: ${testCase.input}');
      }
    });

    test('generates and persists an id when the platform returns a malformed value', () async {
      _mockPlatformIdentity((call) async {
        if (call.method == 'get_stable_device_id') return 'not-an-android-id';
        return null;
      });
      final container = _newContainer();

      final identity = await container.read(deviceIdentityProvider.future);

      expect(
        identity.deviceId,
        matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')),
      );
      expect(identity.deviceId, isNot('not-an-android-id'));
      expect(await const FlutterSecureStorage().read(key: 'marten_device_id'), identity.deviceId);
    });

    test('falls back to a persisted generated id when the platform channel is unavailable', () async {
      _mockPlatformIdentity((call) async => throw MissingPluginException('method is not installed'));
      final identity = await _newContainer().read(deviceIdentityProvider.future);

      expect(identity.deviceId, matches(RegExp(r'^[0-9a-f-]{36}$')));
      expect(await const FlutterSecureStorage().read(key: 'marten_device_id'), identity.deviceId);
    });

    test('treats a platform exception as unavailable identity and persists a generated id', () async {
      _mockPlatformIdentity((call) async => throw PlatformException(code: 'unavailable'));
      final identity = await _newContainer().read(deviceIdentityProvider.future);

      expect(identity.deviceId, matches(RegExp(r'^[0-9a-f-]{36}$')));
      expect(await const FlutterSecureStorage().read(key: 'marten_device_id'), identity.deviceId);
    });

    test('ignores platform identity outside Android', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final identity = await _newContainer().read(deviceIdentityProvider.future);

      expect(identity.deviceId, isNot(_stableAndroidId));
      expect(identity.deviceId, matches(RegExp(r'^[0-9a-f-]{36}$')));
    });
  });
}
