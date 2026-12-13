import 'dart:io';

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/services.dart';
import 'package:marten/core/preferences/privacy_consent.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void>? _initializingFirebase;

Future<void> initializeOptionalFirebase(SharedPreferences preferences) {
  if (!hasCrashReportingConsent(preferences) && !hasSubscriptionPushConsent(preferences)) {
    return Future<void>.error(StateError('optional_data_processing_not_consented'));
  }
  if (Firebase.apps.isNotEmpty) return Future<void>.value();
  final active = _initializingFirebase;
  if (active != null) return active;
  final operation = _initialize();
  _initializingFirebase = operation;
  return operation.whenComplete(() => _initializingFirebase = null);
}

Future<void> _initialize() async {
  FirebaseOptions? options;
  if (Platform.isIOS || Platform.isMacOS) {
    // The Apple resource deliberately has a non-default name: FlutterFire's
    // native registrant otherwise configures Firebase before Dart can consent.
    final data = await const MethodChannel(
      'app.marten.client/optional_firebase',
    ).invokeMapMethod<String, dynamic>('prepare');
    if (data == null) throw StateError('optional_firebase_unavailable');
    options = FirebaseOptions(
      apiKey: data['API_KEY'] as String,
      appId: data['GOOGLE_APP_ID'] as String,
      messagingSenderId: data['GCM_SENDER_ID'] as String,
      projectId: data['PROJECT_ID'] as String,
      storageBucket: data['STORAGE_BUCKET'] as String?,
      iosBundleId: data['BUNDLE_ID'] as String?,
    );
  }
  await Firebase.initializeApp(options: options);
}
