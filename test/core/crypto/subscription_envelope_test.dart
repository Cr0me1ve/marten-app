import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/crypto/subscription_envelope.dart';

const _serverSecret = 'server-secret';
const _clientSecret = 'client-secret';
const _plaintext = '{"outbounds":[]}';
const _validEnvelope = '''
{
  "version": 1,
  "alg": "HKDF-SHA256+A256GCM",
  "key_id": "cred-a",
  "nonce": "ABEiM0RVZneImaq7",
  "ciphertext": "0a2Qtr4ajhzhFl-iGLB5f3ibVOAuYE1iMYMAO2b5CME",
  "aad": "eyJ2ZXJzaW9uIjoxLCJkZXZpY2VfaWQiOiJkZXZpY2UtYSIsImNyZWRlbnRpYWxfaWQiOiJjcmVkLWEifQ"
}
''';

String _withEnvelopeChanges(Map<String, Object?> changes) {
  final envelope = jsonDecode(_validEnvelope) as Map<String, dynamic>;
  envelope.addAll(changes);
  return jsonEncode(envelope);
}

String _flipRawBase64UrlBit(String value) {
  final bytes = base64Url.decode(base64Url.normalize(value));
  bytes[0] ^= 1;
  return base64Url.encode(bytes).replaceAll('=', '');
}

void main() {
  group('envelope detection', () {
    test('recognizes JSON objects with the encrypted-envelope fields', () {
      expect(SubscriptionEnvelope.isEnvelope(_validEnvelope), isTrue);
    });

    test('does not classify plaintext, malformed JSON, arrays, or incomplete objects as envelopes', () {
      final nonEnvelopes = <String>[
        '{"outbounds":[]}',
        '{not json',
        '[]',
        '{"version":1,"alg":"HKDF-SHA256+A256GCM","nonce":"n"}',
        '{"version":1,"ciphertext":"c"}',
      ];

      for (final content in nonEnvelopes) {
        expect(SubscriptionEnvelope.isEnvelope(content), isFalse, reason: content);
      }
    });
  });

  group('server envelope decryption', () {
    test('decrypts the supported HKDF-SHA256 and AES-256-GCM envelope', () async {
      final plaintext = await SubscriptionEnvelope.decrypt(_validEnvelope, _serverSecret, _clientSecret);

      expect(plaintext, _plaintext);
    });

    test('authenticates the device secret, client secret, credential id, nonce, ciphertext, and AAD', () async {
      final invalidCases = <({String label, String envelope, String deviceSecret, String clientSecret})>[
        (
          label: 'different device secret',
          envelope: _validEnvelope,
          deviceSecret: 'another-device',
          clientSecret: _clientSecret,
        ),
        (
          label: 'different client secret',
          envelope: _validEnvelope,
          deviceSecret: _serverSecret,
          clientSecret: 'another-client',
        ),
        (
          label: 'different credential id',
          envelope: _withEnvelopeChanges({'key_id': 'cred-b'}),
          deviceSecret: _serverSecret,
          clientSecret: _clientSecret,
        ),
        (
          label: 'modified nonce',
          envelope: _withEnvelopeChanges({'nonce': _flipRawBase64UrlBit('ABEiM0RVZneImaq7')}),
          deviceSecret: _serverSecret,
          clientSecret: _clientSecret,
        ),
        (
          label: 'modified ciphertext',
          envelope: _withEnvelopeChanges({
            'ciphertext': _flipRawBase64UrlBit('0a2Qtr4ajhzhFl-iGLB5f3ibVOAuYE1iMYMAO2b5CME'),
          }),
          deviceSecret: _serverSecret,
          clientSecret: _clientSecret,
        ),
        (
          label: 'modified associated data',
          envelope: _withEnvelopeChanges({
            'aad': _flipRawBase64UrlBit(
              'eyJ2ZXJzaW9uIjoxLCJkZXZpY2VfaWQiOiJkZXZpY2UtYSIsImNyZWRlbnRpYWxfaWQiOiJjcmVkLWEifQ',
            ),
          }),
          deviceSecret: _serverSecret,
          clientSecret: _clientSecret,
        ),
      ];

      for (final testCase in invalidCases) {
        await expectLater(
          SubscriptionEnvelope.decrypt(testCase.envelope, testCase.deviceSecret, testCase.clientSecret),
          throwsA(anything),
          reason: testCase.label,
        );
      }
    });

    test('fails closed for missing key material or key id', () async {
      await expectLater(SubscriptionEnvelope.decrypt(_validEnvelope, '', _clientSecret), throwsArgumentError);
      await expectLater(SubscriptionEnvelope.decrypt(_validEnvelope, _serverSecret, ''), throwsArgumentError);
      await expectLater(
        SubscriptionEnvelope.decrypt(_withEnvelopeChanges({'key_id': ''}), _serverSecret, _clientSecret),
        throwsArgumentError,
      );
    });

    test('rejects unsupported envelope versions and algorithms explicitly', () async {
      await expectLater(
        SubscriptionEnvelope.decrypt(_withEnvelopeChanges({'version': 2}), _serverSecret, _clientSecret),
        throwsUnsupportedError,
      );
      await expectLater(
        SubscriptionEnvelope.decrypt(_withEnvelopeChanges({'alg': 'unknown'}), _serverSecret, _clientSecret),
        throwsUnsupportedError,
      );
    });

    test('rejects malformed encrypted fields rather than returning partial plaintext', () async {
      await expectLater(
        SubscriptionEnvelope.decrypt(_withEnvelopeChanges({'ciphertext': '%%%'}), _serverSecret, _clientSecret),
        throwsA(anything),
      );
    });
  });
}
