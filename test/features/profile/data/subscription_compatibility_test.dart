import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/profile/data/subscription_compatibility.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _androidMetadata = <String, String>{
  'hwid': 'android-hwid-0011223344556677',
  'os': 'android',
  'osVersion': '14',
  'model': 'Pixel 9',
  'locale': 'en_US',
};

const _fallbackUserAgents = [
  'v2rayNG/1.10.31',
  'ClashMetaForAndroid/2.11.20',
  'SFA/1.12.0 (1; sing-box 1.12.0; language en_US)',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodChannel = MethodChannel('app.marten.client/method');
  var metadataCalls = 0;

  setUp(() {
    metadataCalls = 0;
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(methodChannel, (
      call,
    ) async {
      if (call.method == 'get_subscription_client_metadata') {
        metadataCalls++;
        return _androidMetadata;
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(methodChannel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  group('Happ Android compatibility', () {
    for (final testCase in [
      (date: DateTime.utc(2026, 8, 11), expected: 'Happ/4.1.0/Android/17860740401641591541'),
      (date: DateTime.utc(2026, 8, 12), expected: 'Happ/4.1.0/Android/17860740401641591641'),
      (date: DateTime.utc(2026, 8, 31), expected: 'Happ/4.1.0/Android/17860740401641591541'),
    ]) {
      test('uses the ${testCase.date.day.isEven ? 'even' : 'odd'}-day UA suffix on day ${testCase.date.day}', () {
        expect(SubscriptionCompatibility.happAndroidUserAgent(testCase.date), testCase.expected);
      });
    }

    test('places Android metadata on the Happ attempt and preserves fallback order', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;

      final attempts = await SubscriptionCompatibility.attempts(now: DateTime.utc(2026, 8, 12));

      expect(metadataCalls, 1);
      expect(attempts, hasLength(4));
      expect(attempts.first.userAgent, 'Happ/4.1.0/Android/17860740401641591641');
      expect(attempts.first.headers, {
        'X-HWID': 'android-hwid-0011223344556677',
        'X-Device-OS': 'android',
        'X-Ver-OS': '14',
        'X-Device-model': 'Pixel 9',
        'X-Device-Locale': 'en_US',
      });
      expect(attempts.skip(1).map((attempt) => attempt.userAgent), orderedEquals(_fallbackUserAgents));
      expect(attempts.skip(1).every((attempt) => attempt.headers.isEmpty), isTrue);
    });

    test('reuses the cached metadata after the headless channel becomes unavailable', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final preferences = await SharedPreferences.getInstance();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(methodChannel, (
        call,
      ) async {
        metadataCalls++;
        if (metadataCalls == 1) return _androidMetadata;
        throw MissingPluginException('activity channel is unavailable');
      });

      final first = await SubscriptionCompatibility.attempts(now: DateTime.utc(2026, 8, 12), preferences: preferences);
      final second = await SubscriptionCompatibility.attempts(now: DateTime.utc(2026, 8, 12), preferences: preferences);

      expect(metadataCalls, 2);
      expect(preferences.getString(SubscriptionCompatibility.androidMetadataCacheKey), jsonEncode(_androidMetadata));
      expect(
        second.map((attempt) => attempt.userAgent),
        orderedEquals([first.first.userAgent, ..._fallbackUserAgents]),
      );
      expect(second.first.headers['X-HWID'], _androidMetadata['hwid']);
      expect(second.first.headers['X-Device-model'], _androidMetadata['model']);
    });

    test('falls back when the channel and cache are both unavailable', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final preferences = await SharedPreferences.getInstance();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(methodChannel, (call) {
        metadataCalls++;
        return Future<Object?>.error(MissingPluginException('activity channel is unavailable'));
      });

      final attempts = await SubscriptionCompatibility.attempts(preferences: preferences);

      expect(metadataCalls, 1);
      expect(attempts.map((attempt) => attempt.userAgent), orderedEquals(_fallbackUserAgents));
      expect(attempts.every((attempt) => attempt.headers.isEmpty), isTrue);
    });

    test('ignores malformed and incomplete cached metadata', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      SharedPreferences.setMockInitialValues({
        SubscriptionCompatibility.androidMetadataCacheKey: jsonEncode({'hwid': 'only-hwid', 'os': 'android'}),
      });
      final preferences = await SharedPreferences.getInstance();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(methodChannel, (call) {
        metadataCalls++;
        return Future<Object?>.error(MissingPluginException('activity channel is unavailable'));
      });

      final attempts = await SubscriptionCompatibility.attempts(preferences: preferences);
      expect(attempts.map((attempt) => attempt.userAgent), orderedEquals(_fallbackUserAgents));

      await preferences.setString(SubscriptionCompatibility.androidMetadataCacheKey, '{broken-json');
      final malformed = await SubscriptionCompatibility.attempts(preferences: preferences);
      expect(malformed.map((attempt) => attempt.userAgent), orderedEquals(_fallbackUserAgents));
      expect(metadataCalls, 2);
    });

    test('does not read Android metadata on other platforms, even when a cache exists', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      SharedPreferences.setMockInitialValues({
        SubscriptionCompatibility.androidMetadataCacheKey: jsonEncode(_androidMetadata),
      });
      final preferences = await SharedPreferences.getInstance();

      final attempts = await SubscriptionCompatibility.attempts(preferences: preferences);

      expect(metadataCalls, 0);
      expect(attempts.map((attempt) => attempt.userAgent), orderedEquals(_fallbackUserAgents));
    });
  });
}
