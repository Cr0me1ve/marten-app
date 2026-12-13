import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/features/connection/data/selected_connection_plan.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';
import 'package:marten/features/profile/data/profile_mutation_coordinator.dart';
import 'package:marten/features/profile/data/profile_path_resolver.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _rememberedSelectionConfig({
  String alphaServerName = 'alpha.example.test',
  String betaServerName = 'beta.example.test',
  String alphaUuid = '00000000-0000-0000-0000-000000000001',
  String betaUuid = '00000000-0000-0000-0000-000000000002',
  String betaSourceTag = 'publisher-beta',
  String betaRuntimeTag = 'Beta',
  String betaSourceId = 'stable-beta-id',
  String betaAuthKey = 'synthetic-selection-auth',
  String expiresAt = '2999-12-01T00:00:00Z',
  String displayName = 'Synthetic route',
  String provenanceNote = 'original provenance label',
  String optionalMetadata = 'original optional metadata',
  bool ambiguousBeta = false,
  bool xrayBeta = false,
  bool reverseSelectableOutbounds = false,
  String? betaHelperServer,
}) => {
  'route': {'final': betaRuntimeTag},
  'outbounds': [
    if (reverseSelectableOutbounds && xrayBeta)
      {
        'type': 'xray',
        'tag': betaRuntimeTag,
        'xconfig': {
          'outbounds': [
            {
              'protocol': 'vless',
              'settings': {
                'vnext': [
                  {
                    'address': 'beta.example.test',
                    'port': 443,
                    'users': [
                      {'id': betaUuid, 'encryption': 'none'},
                    ],
                  },
                ],
              },
              'streamSettings': {
                'network': 'tcp',
                'security': 'tls',
                'tlsSettings': {'serverName': betaServerName},
              },
            },
          ],
        },
      }
    else if (reverseSelectableOutbounds)
      {
        'type': 'vless',
        'tag': betaRuntimeTag,
        'server': 'beta.example.test',
        'server_port': 443,
        'uuid': betaUuid,
        'tls': {'enabled': true, 'server_name': betaServerName},
        if (betaHelperServer != null) 'detour': 'Beta helper',
      },
    {
      'type': 'vless',
      'tag': 'Alpha',
      'server': 'alpha.example.test',
      'server_port': 443,
      'uuid': alphaUuid,
      'tls': {'enabled': true, 'server_name': alphaServerName},
    },
    if (!reverseSelectableOutbounds && !xrayBeta)
      {
        'type': 'vless',
        'tag': betaRuntimeTag,
        'server': 'beta.example.test',
        'server_port': 443,
        'uuid': betaUuid,
        'tls': {'enabled': true, 'server_name': betaServerName},
        if (betaHelperServer != null) 'detour': 'Beta helper',
      }
    else if (!reverseSelectableOutbounds && xrayBeta)
      {
        'type': 'xray',
        'tag': betaRuntimeTag,
        'xconfig': {
          'outbounds': [
            {
              'protocol': 'vless',
              'settings': {
                'vnext': [
                  {
                    'address': 'beta.example.test',
                    'port': 443,
                    'users': [
                      {'id': betaUuid, 'encryption': 'none'},
                    ],
                  },
                ],
              },
              'streamSettings': {
                'network': 'tcp',
                'security': 'tls',
                'tlsSettings': {'serverName': betaServerName},
              },
            },
          ],
        },
      },
    if (betaHelperServer != null)
      {'type': 'socks', 'tag': 'Beta helper', 'server': betaHelperServer, 'server_port': 1080},
    {'type': 'direct', 'tag': 'direct'},
  ],
  'subscription': {
    'import_provenance': {
      'version': 1,
      'routes': {
        'Alpha': {
          'source_tag': 'publisher-alpha',
          'runtime_tag': 'Alpha',
          'source_id': 'stable-alpha-id',
          'options_tag': 'publisher-alpha',
          'ambiguous': false,
          'description': provenanceNote,
        },
        betaRuntimeTag: {
          'source_tag': betaSourceTag,
          'runtime_tag': betaRuntimeTag,
          'source_id': betaSourceId,
          'options_tag': betaSourceTag,
          'ambiguous': ambiguousBeta,
          'unknown_optional_provenance': optionalMetadata,
        },
      },
    },
    'outbound_options': {
      betaSourceTag: {
        'continuity': {
          'version': 1,
          'credential_id': 'synthetic-fixture-credential',
          'auth_key': betaAuthKey,
          'authorization_expires_at': expiresAt,
          'description': displayName,
          'display_name': displayName,
          'unknown_optional_continuity': optionalMetadata,
        },
        'unknown_optional_metadata': optionalMetadata,
      },
    },
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodChannel = MethodChannel('app.marten.client/method');

  group('local outbound ordering', () {
    test('LocalPingNotifier only swallows strict egress sealed exceptions and rethrows other ping errors', () {
      final source = File('lib/features/home/data/local_outbounds_provider.dart').readAsStringSync();
      final pingAllStart = source.indexOf('Future<void> pingAll(');
      final pingAllEnd = source.indexOf('Future<void> _pingAllAdmitted(', pingAllStart);
      expect(pingAllStart, isNonNegative);
      expect(pingAllEnd, greaterThan(pingAllStart));

      final pingAll = source.substring(pingAllStart, pingAllEnd);
      final sealedHandler = pingAll.indexOf('if (error is StrictVpnEgressSealedException) return;');
      final thrownThrough = pingAll.indexOf('Error.throwWithStackTrace(');
      final onError = pingAll.indexOf('.onError((error, stackTrace) {');
      expect(onError, isNonNegative);
      expect(sealedHandler, isPositive);
      expect(thrownThrough, isPositive);
      expect(thrownThrough, greaterThan(sealedHandler));
      expect(pingAll, isNot(contains('catch (error, stackTrace)')));
    });

    test('uses the native ordinary Echo probe for ICMP outbounds', () async {
      MethodCall? captured;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(methodChannel, (
        call,
      ) async {
        captured = call;
        return 27;
      });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          methodChannel,
          null,
        ),
      );

      const icmp = LocalOutbound(tag: 'ICMP', type: 'icmp', server: '198.51.100.7', serverPort: 0);
      expect(localOutboundUsesICMPEchoPing(icmp), isTrue);
      expect(await nativeICMPEchoProbe(' 198.51.100.7 ', isAndroid: true), 27);
      expect(captured?.method, 'icmp_ping');
      expect(captured?.arguments, {'host': '198.51.100.7', 'timeoutMs': 4000});
    });

    test('does not request a native Echo probe off Android or without an ICMP host', () async {
      expect(await nativeICMPEchoProbe('198.51.100.7', isAndroid: false), -1);
      expect(await nativeICMPEchoProbe('', isAndroid: true), -1);
      expect(
        localOutboundUsesICMPEchoPing(const LocalOutbound(tag: 'ICMP', type: 'icmp', server: '', serverPort: 0)),
        isFalse,
      );
    });

    test('pre-connect native VLESS ping uses tls_ping with explicit SNI', () async {
      MethodCall? captured;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(methodChannel, (
        call,
      ) async {
        captured = call;
        return 11;
      });

      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          methodChannel,
          null,
        ),
      );

      final result = await nativeTLSHandshakeProbe('203.0.113.21', 443, serverName: 'edge.example', isAndroid: true);

      expect(captured?.method, 'tls_ping');
      expect(captured?.arguments, {
        'host': '203.0.113.21',
        'port': 443,
        'serverName': 'edge.example',
        'allowUntrusted': false,
        'timeoutMs': 4000,
      });
      expect(result, 11);
    });

    test('native TLS handshake probe uses host as fallback SNI when absent', () async {
      MethodCall? captured;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(methodChannel, (
        call,
      ) async {
        captured = call;
        return 17;
      });

      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          methodChannel,
          null,
        ),
      );

      final result = await nativeTLSHandshakeProbe('203.0.113.31', 443, isAndroid: true);

      expect(captured?.arguments, {
        'host': '203.0.113.31',
        'port': 443,
        'serverName': '203.0.113.31',
        'allowUntrusted': false,
        'timeoutMs': 4000,
      });
      expect(captured?.method, 'tls_ping');
      expect(result, 17);
    });

    test('pre-connect native TLS probe forwards allowUntrusted from parsed policy', () async {
      MethodCall? captured;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(methodChannel, (
        call,
      ) async {
        captured = call;
        return 29;
      });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          methodChannel,
          null,
        ),
      );

      Future<void> assertProbe(Map<String, dynamic> raw, bool expectedAllowUntrusted) async {
        captured = null;
        final outbound = parseLocalOutbounds(jsonEncode(raw)).single;
        expect(outbound.tlsProbeAllowsUntrusted, expectedAllowUntrusted);

        final result = await nativeTLSHandshakeProbe(
          outbound.server,
          outbound.serverPort,
          serverName: outbound.tlsServerName,
          allowUntrusted: outbound.tlsProbeAllowsUntrusted,
          isAndroid: true,
        );

        expect(result, 29);
        expect(captured?.arguments, containsPair('allowUntrusted', expectedAllowUntrusted));
      }

      await assertProbe({
        'outbounds': [
          {
            'type': 'vless',
            'tag': 'Trusted',
            'server': '203.0.113.41',
            'server_port': 443,
            'tls': {'server_name': 'vless.example'},
          },
        ],
      }, false);
      await assertProbe({
        'outbounds': [
          {
            'type': 'vless',
            'tag': 'Reality',
            'server': '203.0.113.42',
            'server_port': 443,
            'tls': {
              'reality': {'enabled': true},
            },
          },
        ],
      }, true);
      await assertProbe({
        'outbounds': [
          {
            'type': 'xray',
            'tag': 'XrayReality',
            'xconfig': {
              'outbounds': [
                {
                  'protocol': 'vless',
                  'settings': {
                    'vnext': [
                      {'address': '203.0.113.43', 'port': 443},
                    ],
                  },
                  'streamSettings': {
                    'security': 'reality',
                    'realitySettings': {'serverName': 'reality.example'},
                  },
                },
              ],
            },
          },
        ],
      }, true);
      await assertProbe({
        'outbounds': [
          {
            'type': 'xray',
            'tag': 'XrayInsecure',
            'xconfig': {
              'outbounds': [
                {
                  'protocol': 'vless',
                  'settings': {
                    'servers': [
                      {'address': '203.0.113.44', 'port': 443},
                    ],
                  },
                  'streamSettings': {
                    'security': 'tls',
                    'tlsSettings': {'allowInsecure': true},
                  },
                },
              ],
            },
          },
        ],
      }, true);
    });

    test('server-port ping is used for VLESS and Xray outbounds', () {
      expect(
        localOutboundUsesServerPortPing(
          const LocalOutbound(tag: 'VLESS', type: 'vless', server: '203.0.113.21', serverPort: 443),
        ),
        isTrue,
      );
      expect(
        localOutboundUsesServerPortPing(
          const LocalOutbound(tag: 'Xray', type: 'xray', server: '203.0.113.31', serverPort: 443),
        ),
        isTrue,
      );
    });

    test('TURNcoat pre-connect ping keeps existing tcp/turn path and does not call tls_ping', () async {
      MethodCall? captured;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(methodChannel, (
        call,
      ) async {
        captured = call;
        return 19;
      });

      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          methodChannel,
          null,
        ),
      );

      final tcpServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      tcpServer.listen((socket) => socket.destroy());
      addTearDown(() async {
        await tcpServer.close();
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);
      const profileId = 'turncoat-turn-profile';

      final host = InternetAddress.loopbackIPv4.address;
      await container.read(localPingProvider.notifier).pingAll(profileId, [
        LocalOutbound(
          tag: 'TURN',
          type: 'hysteria2',
          server: host,
          serverPort: tcpServer.port,
          usesTurncoat: true,
          callUrls: ['http://$host:${tcpServer.port}/'],
        ),
      ]);

      expect(captured, isNull);
      expect(container.read(localPingProvider)[profileId]?['TURN'], isNot(-1));
    });

    test('runs pingAll for different profiles in parallel with shared tag and global concurrency limit', () async {
      const profileAId = 'parallel-a';
      const profileBId = 'parallel-b';
      const sharedTag = 'Shared';
      const sharedPath = '/shared';
      final previousHttpOverrides = HttpOverrides.current;

      HttpOverrides.global = null;
      final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        HttpOverrides.global = previousHttpOverrides;
        await httpServer.close(force: true);
      });

      var requests = 0;
      var activeRequests = 0;
      var maxActiveRequests = 0;
      final firstWaveStarted = Completer<void>();
      final releaseFirstWave = Completer<void>();
      addTearDown(() {
        if (!releaseFirstWave.isCompleted) releaseFirstWave.complete();
      });
      const totalRequestsPerProfile = 11;

      httpServer.listen((request) async {
        requests++;
        activeRequests += 1;
        if (activeRequests > maxActiveRequests) {
          maxActiveRequests = activeRequests;
        }

        if (requests == 20 && !firstWaveStarted.isCompleted) firstWaveStarted.complete();
        try {
          await releaseFirstWave.future;
          request.response.statusCode = HttpStatus.ok;
          request.response.write('{"ok":true}');
          await request.response.close();
        } finally {
          activeRequests -= 1;
        }
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);

      final host = InternetAddress.loopbackIPv4.address;
      final profileAOutbounds = List.generate(
        totalRequestsPerProfile,
        (index) => LocalOutbound(
          tag: index == 0 ? sharedTag : 'A-$index',
          type: 'hysteria2',
          server: host,
          serverPort: 443,
          usesTurncoat: true,
          tunnelPingUrl: 'http://$host:${httpServer.port}$sharedPath?profile=$profileAId-$index',
          callUrls: ['http://$host:${httpServer.port}$sharedPath?profile=$profileAId-$index'],
        ),
      );
      final profileBOutbounds = List.generate(
        totalRequestsPerProfile,
        (index) => LocalOutbound(
          tag: index == 0 ? sharedTag : 'B-$index',
          type: 'hysteria2',
          server: host,
          serverPort: 443,
          usesTurncoat: true,
          tunnelPingUrl: 'http://$host:${httpServer.port}$sharedPath?profile=$profileBId-$index',
          callUrls: ['http://$host:${httpServer.port}$sharedPath?profile=$profileBId-$index'],
        ),
      );

      final profileAPing = container
          .read(localPingProvider.notifier)
          .pingAll(profileAId, profileAOutbounds, mode: LocalPingMode.connectedRoute);
      final profileBPing = container
          .read(localPingProvider.notifier)
          .pingAll(profileBId, profileBOutbounds, mode: LocalPingMode.connectedRoute);

      await firstWaveStarted.future.timeout(const Duration(seconds: 2));
      expect(requests, 20, reason: 'the scheduler admits its full shared limit across both profiles');
      expect(activeRequests, 20);
      expect(maxActiveRequests, 20);

      for (final outbound in profileAOutbounds) {
        expect(container.read(localPingProvider)[profileAId]?[outbound.tag], isNotNull);
      }
      for (final outbound in profileBOutbounds) {
        expect(container.read(localPingProvider)[profileBId]?[outbound.tag], isNotNull);
      }

      releaseFirstWave.complete();
      await Future.wait([profileAPing, profileBPing]).timeout(const Duration(seconds: 3));
      expect(requests, totalRequestsPerProfile * 2, reason: 'the queued requests run after first-wave completion');
      for (final outbound in profileBOutbounds) {
        expect(container.read(localPingProvider)[profileBId]?[outbound.tag], isPositive);
      }
      expect(container.read(localPingProvider)[profileAId], isNotNull);

      final profileAState = container.read(localPingProvider)[profileAId]!;
      final profileBState = container.read(localPingProvider)[profileBId]!;
      expect(profileAState.length, profileAOutbounds.length);
      expect(profileBState.length, profileBOutbounds.length);
      for (final outbound in profileAOutbounds) {
        expect(profileAState[outbound.tag], isPositive, reason: 'all ping results for $profileAId should be filled');
      }
      for (final outbound in profileBOutbounds) {
        expect(profileBState[outbound.tag], isPositive, reason: 'all ping results for $profileBId should be filled');
      }
      expect(profileAState[sharedTag], isPositive);
      expect(profileBState[sharedTag], isPositive);
    });

    test('clearing a profile retires its old ping generation before the replacement publishes', () async {
      const profileId = 'generation-profile';
      const sharedTag = 'same-tag';
      final previousHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousHttpOverrides);

      final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => httpServer.close(force: true));
      final oldRequestStarted = Completer<void>();
      final oldRequestRelease = Completer<void>();
      final oldRequestFinished = Completer<void>();
      addTearDown(() {
        if (!oldRequestRelease.isCompleted) oldRequestRelease.complete();
      });
      httpServer.listen((request) async {
        if (request.uri.queryParameters['run'] == 'old') {
          if (!oldRequestStarted.isCompleted) oldRequestStarted.complete();
          try {
            await oldRequestRelease.future;
            request.response.statusCode = HttpStatus.ok;
            request.response.write('{"ok":true}');
            await request.response.close();
          } catch (_) {
            // Clearing the profile can close this request's client first.
          } finally {
            if (!oldRequestFinished.isCompleted) oldRequestFinished.complete();
          }
          return;
        }

        request.response.statusCode = HttpStatus.ok;
        request.response.write('{"ok":true}');
        await request.response.close();
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final notifier = container.read(localPingProvider.notifier);
      final host = InternetAddress.loopbackIPv4.address;
      LocalOutbound outbound(String run) => LocalOutbound(
        tag: sharedTag,
        type: 'hysteria2',
        server: host,
        serverPort: 443,
        usesTurncoat: true,
        tunnelPingUrl: 'http://$host:${httpServer.port}/tunnel/ping?run=$run',
        callUrls: ['http://$host:${httpServer.port}/'],
      );

      final oldRun = notifier.pingAll(profileId, [outbound('old')], mode: LocalPingMode.connectedRoute);
      await oldRequestStarted.future.timeout(const Duration(seconds: 2));
      notifier.clear(profileId);
      expect(container.read(localPingProvider).containsKey(profileId), isFalse);

      final currentRun = notifier.pingAll(profileId, [outbound('current')], mode: LocalPingMode.connectedRoute);
      await currentRun.timeout(const Duration(seconds: 2));
      final currentValue = container.read(localPingProvider)[profileId]?[sharedTag];
      expect(currentValue, isPositive, reason: 'the replacement generation published its successful route ping');

      oldRequestRelease.complete();
      await oldRequestFinished.future.timeout(const Duration(seconds: 2));
      await oldRun.timeout(const Duration(seconds: 2));
      expect(container.read(localPingProvider)[profileId]?[sharedTag], currentValue);
    });

    test('parses visible outbounds in subscription order', () {
      final raw = jsonEncode({
        'servers': [
          {'tag': 'Beta §id:2§'},
          {'tag': 'Alpha §id:1§'},
        ],
        'outbounds': [
          {'type': 'selector', 'tag': 'select'},
          {'type': 'vless', 'tag': 'Beta §id:2§', 'server': 'beta.example', 'server_port': 443},
          {'type': 'turncoat', 'tag': 'Beta transport §hide§', 'server': 'turn.example', 'server_port': 3478},
          {'type': 'hysteria2', 'tag': 'Alpha §id:1§', 'server': 'alpha.example', 'server_port': 443},
          {'type': 'direct', 'tag': 'direct'},
        ],
      });

      final outbounds = parseLocalOutbounds(raw);

      expect(outbounds.map((outbound) => outbound.displayName), ['Beta', 'Alpha']);
    });

    test('parses base64 wrapped JSON configs for the offline server list', () {
      final raw = base64Encode(
        utf8.encode(
          jsonEncode({
            'outbounds': [
              {'type': 'vless', 'tag': 'US', 'server': 'us.example', 'server_port': 443},
            ],
          }),
        ),
      );

      final outbounds = parseLocalOutbounds(raw);

      expect(outbounds.single.tag, 'US');
    });

    test('parses null-padded JSON configs for the offline server list', () {
      final raw =
          '${jsonEncode({
            'outbounds': [
              {'type': 'vless', 'tag': 'US', 'server': 'us.example', 'server_port': 443},
            ],
          })}\u0000\u0000{"stale":"tail"}';

      final outbounds = parseLocalOutbounds(raw);

      expect(outbounds.single.tag, 'US');
    });

    test('keeps the responsive parser policy at a strict 64 KiB boundary', () async {
      expect(localOutboundsBackgroundParseThreshold, 64 * 1024);

      final belowThreshold = _validLocalOutboundsJsonOfLength(localOutboundsBackgroundParseThreshold - 1);
      final atThreshold = _validLocalOutboundsJsonOfLength(localOutboundsBackgroundParseThreshold);
      expect(belowThreshold.length, localOutboundsBackgroundParseThreshold - 1);
      expect(atThreshold.length, localOutboundsBackgroundParseThreshold);

      expect(
        _outboundSignatures(await parseLocalOutboundsResponsively(belowThreshold)),
        _outboundSignatures(parseLocalOutbounds(belowThreshold)),
      );
      expect(
        _outboundSignatures(await parseLocalOutboundsResponsively(atThreshold)),
        _outboundSignatures(parseLocalOutbounds(atThreshold)),
      );

      final source = File('lib/features/home/data/local_outbounds_provider.dart').readAsStringSync();
      expect(
        RegExp(r'raw\.length\s*<\s*localOutboundsBackgroundParseThreshold').hasMatch(source),
        isTrue,
        reason: 'only inputs below 64 KiB stay on the UI isolate; an exact 64 KiB config uses compute',
      );
    });

    test('responsive parser is functionally equivalent for small and large valid configs', () async {
      final small = jsonEncode({
        'outbounds': [
          {'type': 'hysteria2', 'tag': 'Beta', 'server': 'beta.example', 'server_port': 443},
          {'type': 'vless', 'tag': 'Alpha', 'server': 'alpha.example', 'server_port': 443},
        ],
      });
      final large = _validLocalOutboundsJsonOfLength(localOutboundsBackgroundParseThreshold + 2048);

      expect(
        _outboundSignatures(await parseLocalOutboundsResponsively(small)),
        _outboundSignatures(parseLocalOutbounds(small)),
      );
      expect(
        _outboundSignatures(await parseLocalOutboundsResponsively(large)),
        _outboundSignatures(parseLocalOutbounds(large)),
      );
    });

    test('preserves subscription order even when flag-prefixed names sort differently', () {
      final raw = jsonEncode({
        'servers': [
          {'tag': '🇦🇱 Beta §id:2§'},
          {'tag': '🇺🇸 Alpha §id:1§'},
        ],
        'outbounds': [
          {'type': 'vless', 'tag': '🇦🇱 Beta §id:2§', 'server': 'beta.example', 'server_port': 443},
          {'type': 'vless', 'tag': '🇺🇸 Alpha §id:1§', 'server': 'alpha.example', 'server_port': 443},
        ],
      });

      final outbounds = parseLocalOutbounds(raw);

      expect(outbounds.map((outbound) => outbound.displayName), ['Beta', 'Alpha']);
    });

    test('keeps selectable outbound tags in subscription order', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'selector',
            'tag': 'select',
            'outbounds': ['Zulu', 'Alpha', 'Beta'],
          },
          {'type': 'vless', 'tag': 'Zulu', 'server': 'zulu.example', 'server_port': 443},
          {'type': 'hysteria2', 'tag': 'Alpha', 'server': 'alpha.example', 'server_port': 443},
          {'type': 'wireguard', 'tag': 'Beta', 'server': 'beta.example', 'server_port': 51820},
          {'type': 'turncoat', 'tag': 'hidden transport §hide§', 'server': 'turn.example', 'server_port': 3478},
        ],
      });

      expect(selectableOutboundTagsFromConfig(raw), ['Zulu', 'Alpha', 'Beta']);
      expect(parseLocalOutbounds(raw).map((outbound) => outbound.tag), ['Zulu', 'Alpha', 'Beta']);
    });

    test('marks TURNcoat-backed outbounds and extracts hidden helper call URL', () {
      const inviteUrl = 'https://calls.example/call/join/PLACEHOLDERhttps://calls.example/call/join/abc';
      final raw = jsonEncode({
        'servers': [
          {'tag': 'Plain', 'tunnel_ping_url': 'http://plain.example:9443/tunnel/ping'},
          {'tag': 'Turn', 'tunnel_ping_url': 'http://turn-backend.example:9443/tunnel/ping'},
        ],
        'outbounds': [
          {'type': 'vless', 'tag': 'Plain', 'server': 'plain.example', 'server_port': 443},
          {
            'type': 'hysteria2',
            'tag': 'Turn',
            'server': 'turn-backend.example',
            'server_port': 443,
            'detour': 'Turn transport §hide§',
          },
          {
            'type': 'turncoat',
            'tag': 'Turn transport §hide§',
            'server': 'turn.example',
            'server_port': 3478,
            'call_urls': [inviteUrl],
          },
        ],
      });

      final outbounds = parseLocalOutbounds(raw);
      final plain = outbounds.singleWhere((outbound) => outbound.tag == 'Plain');
      final turn = outbounds.singleWhere((outbound) => outbound.tag == 'Turn');
      final endpoint = turncoatPingEndpointFromUrl(inviteUrl);

      expect(plain.usesTurncoat, isFalse);
      expect(turn.usesTurncoat, isTrue);
      expect(turn.callUrls, [inviteUrl]);
      expect(endpoint, isNotNull);
      expect(endpoint!.host, 'calls.example');
      expect(endpoint.port, 443);
    });

    test('uses server port ping for VLESS even when tunnel ping metadata exists', () {
      final raw = jsonEncode({
        'servers': [
          {'tag': 'Germany', 'tunnel_ping_url': 'http://de-01.example:9443/tunnel/ping'},
          {'tag': 'Hysteria', 'tunnel_ping_url': 'http://hy.example:9443/tunnel/ping'},
        ],
        'outbounds': [
          {
            'type': 'vless',
            'tag': 'Germany',
            'server': 'de-01.example',
            'server_port': 443,
            'tls': {'enabled': true, 'server_name': 'site.example'},
          },
          {'type': 'hysteria2', 'tag': 'Hysteria', 'server': 'hy.example', 'server_port': 443},
        ],
      });

      final outbounds = parseLocalOutbounds(raw);
      final germany = outbounds.singleWhere((outbound) => outbound.tag == 'Germany');
      final hysteria = outbounds.singleWhere((outbound) => outbound.tag == 'Hysteria');

      expect(germany.server, 'de-01.example');
      expect(germany.serverPort, 443);
      expect(germany.tlsServerName, 'site.example');
      expect(germany.tunnelPingUrl, 'http://de-01.example:9443/tunnel/ping');
      expect(localOutboundUsesServerPortPing(germany), isTrue);
      expect(localOutboundUsesServerPortPing(hysteria), isFalse);
    });

    test('falls back to TCP ping when tunnel ping endpoint is unhealthy', () async {
      final tcpServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final container = ProviderContainer();

      tcpServer.listen((socket) => socket.destroy());
      httpServer.listen((request) {
        request.response.statusCode = HttpStatus.internalServerError;
        request.response.write('{"ok":false}');
        request.response.close();
      });

      addTearDown(() {
        container.dispose();
        tcpServer.close();
        httpServer.close(force: true);
      });

      final host = InternetAddress.loopbackIPv4.address;
      final outbound = LocalOutbound(
        tag: 'Fallback',
        type: 'hysteria2',
        server: host,
        serverPort: tcpServer.port,
        tunnelPingUrl: 'http://$host:${httpServer.port}/tunnel/ping',
      );

      await container.read(localPingProvider.notifier).pingAll('fallback-profile', [outbound]);

      expect(container.read(localPingProvider)['fallback-profile']?['Fallback'], isNonNegative);
    });

    test('displays legacy Xray VLESS Reality outbounds as vless', () {
      final raw = jsonEncode({
        'servers': [
          {'tag': 'Germany', 'server': 'de-01.example', 'server_port': 443},
        ],
        'outbounds': [
          {
            'type': 'xray',
            'tag': 'Germany',
            'xconfig': {
              'outbounds': [
                {
                  'protocol': 'vless',
                  'settings': {
                    'vnext': [
                      {'address': 'de-01.example', 'port': 443},
                    ],
                  },
                },
              ],
            },
          },
        ],
      });

      final outbounds = parseLocalOutbounds(raw);
      final germany = outbounds.singleWhere((outbound) => outbound.tag == 'Germany');

      expect(germany.type, 'vless');
      expect(germany.server, 'de-01.example');
      expect(germany.serverPort, 443);
      expect(germany.tlsServerName, isNull);
      expect(localOutboundUsesServerPortPing(germany), isTrue);
    });

    test('displays Xray VLESS xHTTP/H3 outbounds as vless', () {
      final raw = jsonEncode({
        'servers': [
          {'tag': 'Germany', 'server': 'de-01.example', 'server_port': 443},
        ],
        'outbounds': [
          {
            'type': 'xray',
            'tag': 'Germany',
            'xconfig': {
              'outbounds': [
                {
                  'protocol': 'vless',
                  'streamSettings': {
                    'network': 'xhttp',
                    'security': 'tls',
                    'tlsSettings': {
                      'serverName': 'de-01.example',
                      'alpn': ['h3'],
                    },
                    'xhttpSettings': {'host': 'de-01.example', 'path': '/assets/api/events', 'mode': 'stream-one'},
                  },
                },
              ],
            },
          },
        ],
      });

      final outbounds = parseLocalOutbounds(raw);
      final germany = outbounds.singleWhere((outbound) => outbound.tag == 'Germany');

      expect(germany.type, 'vless');
      expect(germany.server, 'de-01.example');
      expect(germany.serverPort, 443);
      expect(germany.tlsServerName, 'de-01.example');
      expect(localOutboundUsesServerPortPing(germany), isTrue);
    });

    test('mixed nested Xray picks endpoint, SNI and trust from first protocol=vless only', () {
      final cases = [
        (
          raw: {
            'outbounds': [
              {
                'type': 'xray',
                'tag': 'Mixed 1',
                'xconfig': {
                  'outbounds': [
                    {
                      'protocol': 'trojan',
                      'settings': {
                        'servers': [
                          {'address': 'legacy-outer.example', 'port': 443},
                        ],
                      },
                    },
                    {
                      'protocol': 'vless',
                      'settings': {
                        'vnext': [
                          {'address': 'vless-outer.example', 'port': 443},
                        ],
                      },
                      'streamSettings': {
                        'security': 'tls',
                        'tlsSettings': {'serverName': 'vless-outer.example'},
                      },
                    },
                    {
                      'protocol': 'vless',
                      'settings': {
                        'vnext': [
                          {'address': 'vless-inner.example', 'port': 443},
                        ],
                      },
                      'streamSettings': {
                        'security': 'reality',
                        'realitySettings': {'publicKey': 'AAAA'},
                      },
                    },
                  ],
                },
              },
            ],
          },
          expectedServer: 'vless-outer.example',
          expectedSni: 'vless-outer.example',
          expectedAllowUntrusted: false,
        ),
        (
          raw: {
            'outbounds': [
              {
                'type': 'xray',
                'tag': 'Mixed 2',
                'xconfig': {
                  'outbounds': [
                    {
                      'protocol': 'vless',
                      'settings': {
                        'vnext': [
                          {'address': 'vless-primary.example', 'port': 443},
                        ],
                      },
                      'streamSettings': {
                        'security': 'tls',
                        'tlsSettings': {'serverName': 'vless-primary.example'},
                      },
                    },
                    {
                      'protocol': 'vless',
                      'settings': {
                        'vnext': [
                          {'address': 'vless-reality.example', 'port': 443},
                        ],
                      },
                      'streamSettings': {
                        'security': 'reality',
                        'realitySettings': {'publicKey': 'BBBB'},
                      },
                    },
                  ],
                },
              },
            ],
          },
          expectedServer: 'vless-primary.example',
          expectedSni: 'vless-primary.example',
          expectedAllowUntrusted: false,
        ),
      ];

      for (final testCase in cases) {
        final rawOutbounds = switch (testCase.raw['outbounds']) {
          final List<Map<String, Object?>> value => value,
          _ => throw StateError('fixture requires an outbound list'),
        };
        if (rawOutbounds.isEmpty) throw StateError('fixture requires a first outbound map');
        final firstValue = rawOutbounds.first;
        final rawTag = firstValue['tag'];
        if (rawTag is! String) throw StateError('fixture outbound requires a tag');
        final tag = rawTag;
        final raw = jsonEncode(testCase.raw);
        final outbounds = parseLocalOutbounds(raw);
        final outbound = outbounds.singleWhere((outbound) => outbound.tag == tag);

        expect(outbound.server, testCase.expectedServer);
        expect(outbound.tlsServerName, testCase.expectedSni);
        expect(outbound.tlsProbeAllowsUntrusted, testCase.expectedAllowUntrusted);
        expect(localOutboundUsesServerPortPing(outbound), isTrue);
      }
    });

    test('normalizes live Xray VLESS protocol labels as vless', () {
      expect(displayTypeForProxyLabel('Xvless'), 'vless');
      expect(displayTypeForProxyLabel('x-vless'), 'vless');
      expect(displayTypeForProxyLabel('x_vless'), 'vless');
      expect(displayTypeForProxyLabel('hysteria2'), 'hysteria2');
    });

    test('prefers server metadata endpoint and server_name for VLESS ping', () {
      final raw = jsonEncode({
        'servers': [
          {'tag': 'US', 'server': 'usa.example', 'server_port': 443, 'server_name': 'usa.example'},
        ],
        'outbounds': [
          {
            'type': 'vless',
            'tag': 'US',
            'server': '203.0.113.10',
            'server_port': 443,
            'tls': {'enabled': true, 'server_name': 'fallback.example'},
          },
        ],
      });

      final outbounds = parseLocalOutbounds(raw);
      final us = outbounds.singleWhere((outbound) => outbound.tag == 'US');

      expect(us.server, 'usa.example');
      expect(us.serverPort, 443);
      expect(us.tlsServerName, 'usa.example');
      expect(localOutboundUsesServerPortPing(us), isTrue);
    });

    test('keeps IP VLESS endpoint for ping while retaining TLS server name', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'vless',
            'tag': 'US',
            'server': '203.0.113.10',
            'server_port': 443,
            'tls': {'enabled': true, 'server_name': 'usa.example'},
          },
        ],
      });

      final outbounds = parseLocalOutbounds(raw);
      final us = outbounds.singleWhere((outbound) => outbound.tag == 'US');

      expect(us.server, '203.0.113.10');
      expect(us.serverPort, 443);
      expect(us.tlsServerName, 'usa.example');
      expect(localOutboundUsesServerPortPing(us), isTrue);
    });

    test('scales TURNcoat ping by four plus random jitter', () {
      expect(scaledTurncoatPingDelay(100, randomFraction: 0), 400);
      expect(scaledTurncoatPingDelay(100, randomFraction: 0.5), 450);
      expect(scaledTurncoatPingDelay(100, randomFraction: 1), 500);
      expect(scaledTurncoatPingDelay(-1, randomFraction: 0.5), -1);
    });

    test('uses backend tunnel ping for TURNcoat while connected', () async {
      // flutter_test installs an HttpOverrides that rejects real HTTP. This
      // case intentionally exercises the loopback tunnel-ping endpoint, so
      // remove it only for this test and restore it before another test runs.
      final previousHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      int tunnelPingRequests = 0;
      final container = ProviderContainer();

      try {
        httpServer.listen((request) {
          tunnelPingRequests++;
          request.response.statusCode = HttpStatus.ok;
          request.response.write('{"ok":true}');
          request.response.close();
        });

        final outbound = LocalOutbound(
          tag: 'Turn',
          type: 'hysteria2',
          server: '203.0.113.10',
          serverPort: 443,
          tunnelPingUrl: 'http://${InternetAddress.loopbackIPv4.address}:${httpServer.port}/tunnel/ping',
          callUrls: const ['https://127.0.0.1:1/call/join/example'],
          usesTurncoat: true,
        );

        await container.read(localPingProvider.notifier).pingAll('connected-turn-route-profile', [
          outbound,
        ], mode: LocalPingMode.connectedRoute);
        expect(tunnelPingRequests, 1);
        expect(container.read(localPingProvider)['connected-turn-route-profile']?['Turn'], isNonNegative);
      } finally {
        container.dispose();
        await httpServer.close(force: true);
        HttpOverrides.global = previousHttpOverrides;
      }
    });

    test('filters connected route ping targets to active TURNcoat-backed tags', () {
      const plain = LocalOutbound(tag: 'Plain', type: 'vless', server: 'plain.example', serverPort: 443);
      const turn = LocalOutbound(
        tag: 'Turn',
        type: 'hysteria2',
        server: 'turn.example',
        serverPort: 443,
        tunnelPingUrl: 'http://turn.example:9443/tunnel/ping',
        usesTurncoat: true,
      );

      expect(connectedRoutePingOutbounds([plain, turn], ['Turn']), [turn]);
      expect(connectedRoutePingOutbounds([plain, turn], ['Plain']), isEmpty);
    });

    test('overrides core delay with local ping values for display', () {
      expect(displayDelayWithLocalPing(coreDelay: 65535, localPing: 320), 320);
      expect(displayDelayWithLocalPing(coreDelay: 65535, localPing: 0), 0);
      expect(displayDelayWithLocalPing(coreDelay: 42, localPing: -1), 999999);
      expect(displayDelayWithLocalPing(coreDelay: 42, localPing: null), 42);
    });

    test('records explicit connected route measurements', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      const outbound = LocalOutbound(tag: 'Turn', type: 'hysteria2', server: '', serverPort: 0);
      const profileId = 'explicit-connected-profile';

      container.read(localPingProvider.notifier)
        ..markPending(profileId, [outbound])
        ..record(profileId, outbound.tag, 287);

      expect(container.read(localPingProvider), {
        profileId: {'Turn': 287},
      });
    });

    test('stale connected-route completion cannot overwrite or clear newer pending pings', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      const profileId = 'overlapping-connected-route-profile';
      const shared = LocalOutbound(tag: 'Shared', type: 'vless', server: 'shared.example', serverPort: 443);
      const extra = LocalOutbound(tag: 'Extra', type: 'vless', server: 'extra.example', serverPort: 443);
      final localPing = container.read(localPingProvider.notifier);

      final oldRequest = localPing.beginPending(profileId, [shared]);
      final currentRequest = localPing.beginPending(profileId, [shared, extra]);
      expect(currentRequest, isNot(oldRequest));

      localPing.recordPending(profileId, oldRequest, shared.tag, 12);
      localPing.finishPending(profileId, oldRequest);
      expect(container.read(localPingProvider)[profileId], {'Shared': 0, 'Extra': 0});

      localPing.recordPending(profileId, currentRequest, shared.tag, 37);
      localPing.finishPending(profileId, currentRequest);

      expect(container.read(localPingProvider)[profileId], {'Shared': 37});
    });

    test('resolves pending, remembered, then first sorted tag', () {
      const tags = ['Alpha', 'Beta', 'Gamma'];

      expect(resolveSelectedOutboundTag(tags, pending: 'Gamma', remembered: 'Beta'), 'Gamma');
      expect(resolveSelectedOutboundTag(tags, pending: 'Missing', remembered: 'Beta'), 'Beta');
      expect(resolveSelectedOutboundTag(tags, remembered: 'Missing'), 'Alpha');
    });

    test('pending selection is scoped to profile, route fingerprint, and profile revision', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final pending = container.read(pendingProxySelectionProvider.notifier);
      pending.selectForProfile('profile-a', 'Beta', fingerprint: 'route-fingerprint-a', revision: 7);

      expect(pending.selectedForProfile('profile-a', fingerprint: 'route-fingerprint-a', revision: 7), 'Beta');
      expect(pending.selectedForProfile('profile-b', fingerprint: 'route-fingerprint-a', revision: 7), isNull);
      expect(pending.selectedForProfile('profile-a', fingerprint: 'route-fingerprint-a', revision: 8), isNull);
      expect(pending.selectedForProfile('profile-a', fingerprint: 'route-fingerprint-b', revision: 7), isNull);
    });

    test('pending outbound selection wrapper rejects a changed selected route or source order', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final pending = container.read(pendingProxySelectionProvider.notifier);
      const origin = 'https://subscription.example.test';
      const outbounds = [
        LocalOutbound(
          tag: 'Alpha',
          type: 'vless',
          server: 'alpha.example',
          serverPort: 443,
          selectionIdentity: 'alpha-security',
          selectionSourceIdentity: 'alpha-source',
        ),
        LocalOutbound(
          tag: 'Beta',
          type: 'vless',
          server: 'beta.example',
          serverPort: 443,
          selectionIdentity: 'beta-security',
          selectionSourceIdentity: 'beta-source',
        ),
      ];
      final changedBeta = [
        outbounds.first,
        const LocalOutbound(
          tag: 'Beta',
          type: 'vless',
          server: 'beta.example',
          serverPort: 443,
          selectionIdentity: 'changed-beta-security',
          selectionSourceIdentity: 'beta-source',
        ),
      ];

      pending.selectForOutbounds('profile-a', 'Beta', outbounds, origin: origin, revision: 7);

      expect(pending.selectedForOutbounds('profile-a', outbounds, origin: origin, revision: 7), 'Beta');
      expect(pending.selectedForOutbounds('profile-b', outbounds, origin: origin, revision: 7), isNull);
      expect(pending.selectedForOutbounds('profile-a', outbounds, origin: origin, revision: 8), isNull);
      expect(pending.selectedForOutbounds('profile-a', changedBeta, origin: origin, revision: 7), isNull);
      expect(pending.selectedForOutbounds('profile-a', outbounds.reversed, origin: origin, revision: 7), isNull);
    });

    test('ignores legacy remembered proxy tags without an outbound fingerprint', () async {
      SharedPreferences.setMockInitialValues({
        'selected_proxy_by_profile': jsonEncode({'profile-a': 'Beta'}),
      });
      final prefs = await SharedPreferences.getInstance();
      final notifier = SelectedProxyByProfileNotifier(prefs);

      expect(notifier.state, isEmpty);
      expect(notifier.rememberedTagFor('profile-a', ['Alpha', 'Beta']), isNull);
      expect(
        resolveSelectedOutboundTag([
          'Alpha',
          'Beta',
        ], remembered: notifier.rememberedTagFor('profile-a', ['Alpha', 'Beta'])),
        'Alpha',
      );
    });

    test('keeps remembered proxy only while the outbound list fingerprint matches', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final notifier = SelectedProxyByProfileNotifier(prefs);

      await notifier.select('profile-a', 'Beta', availableTags: ['Alpha', 'Beta']);

      expect(notifier.state, {'profile-a': 'Beta'});
      expect(notifier.rememberedTagFor('profile-a', ['Alpha', 'Beta']), 'Beta');
      expect(notifier.rememberedTagFor('profile-a', ['Alpha', 'Beta', 'Gamma']), isNull);
      expect(
        resolveSelectedOutboundTag([
          'Alpha',
          'Beta',
          'Gamma',
        ], remembered: notifier.rememberedTagFor('profile-a', ['Alpha', 'Beta', 'Gamma'])),
        'Alpha',
      );
    });

    test('keeps remembered B when only unselected A security settings change', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final notifier = SelectedProxyByProfileNotifier(prefs);
      const origin = 'https://subscription.example.test';
      final originalOutbounds = parseLocalOutbounds(jsonEncode(_rememberedSelectionConfig()));
      final updatedOutbounds = parseLocalOutbounds(
        jsonEncode(_rememberedSelectionConfig(alphaUuid: '00000000-0000-0000-0000-000000000099')),
      );

      await notifier.selectForOutbounds('profile-a', 'Beta', originalOutbounds, origin: origin);

      expect(notifier.rememberedForOutbounds('profile-a', updatedOutbounds, origin: origin), 'Beta');
      final persisted = prefs.getString('selected_proxy_by_profile')!;
      expect(persisted, contains('source_identity'));
      expect(persisted, contains('security_identity'));
      expect(persisted, isNot(contains('alpha.example.test')));
      expect(persisted, isNot(contains('synthetic-selection-auth')));
    });

    test('keeps remembered B across display, provenance, optional metadata, and continuity changes', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final notifier = SelectedProxyByProfileNotifier(prefs);
      const origin = 'https://subscription.example.test';
      final firstOutbounds = parseLocalOutbounds(jsonEncode(_rememberedSelectionConfig()));
      final refreshedOutbounds = parseLocalOutbounds(
        jsonEncode(
          _rememberedSelectionConfig(
            expiresAt: '2999-12-02T00:00:00Z',
            displayName: 'After refresh',
            betaAuthKey: 'refreshed-continuity-token',
            provenanceNote: 'new publisher bookkeeping',
            optionalMetadata: 'future optional value',
          ),
        ),
      );

      await notifier.selectForOutbounds('profile-a', 'Beta', firstOutbounds, origin: origin);

      expect(notifier.rememberedForOutbounds('profile-a', refreshedOutbounds, origin: origin), 'Beta');
    });

    test('invalidates remembered B when its credential, TLS identity, or dependency changes', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      const origin = 'https://subscription.example.test';

      Future<void> expectInvalidated(
        Map<String, dynamic> originalConfig,
        Map<String, dynamic> changedConfig,
        String reason,
      ) async {
        await prefs.clear();
        final notifier = SelectedProxyByProfileNotifier(prefs);
        final original = parseLocalOutbounds(
          jsonEncode(originalConfig),
        ).where((item) => item.tag != 'Beta helper').toList();
        final changed = parseLocalOutbounds(
          jsonEncode(changedConfig),
        ).where((item) => item.tag != 'Beta helper').toList();
        await notifier.selectForOutbounds('profile-a', 'Beta', original, origin: origin);
        expect(notifier.rememberedForOutbounds('profile-a', changed, origin: origin), isNull, reason: reason);
      }

      await expectInvalidated(
        _rememberedSelectionConfig(),
        _rememberedSelectionConfig(betaUuid: '00000000-0000-0000-0000-000000000099'),
        'the selected outbound credential is part of its security identity',
      );
      await expectInvalidated(
        _rememberedSelectionConfig(),
        _rememberedSelectionConfig(betaServerName: 'different-beta.example.test'),
        'the selected TLS identity is part of its security identity',
      );
      await expectInvalidated(
        _rememberedSelectionConfig(betaHelperServer: 'helper-original.example.test'),
        _rememberedSelectionConfig(betaHelperServer: 'helper-changed.example.test'),
        'the selected dependency graph is part of its security identity',
      );
    });

    test(
      'remaps renamed runtime wrappers with stable source identity and rejects source changes or ambiguity',
      () async {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final notifier = SelectedProxyByProfileNotifier(prefs);
        const origin = 'https://subscription.example.test';
        final original = parseLocalOutbounds(jsonEncode(_rememberedSelectionConfig()));
        await notifier.selectForOutbounds('profile-a', 'Beta', original, origin: origin);

        final renamed = parseLocalOutbounds(
          jsonEncode(
            _rememberedSelectionConfig(betaRuntimeTag: 'Beta renamed', betaSourceTag: 'publisher-beta-renamed'),
          ),
        );
        expect(notifier.rememberedForOutbounds('profile-a', renamed, origin: origin), 'Beta renamed');

        final sourceChanged = parseLocalOutbounds(
          jsonEncode(_rememberedSelectionConfig(betaSourceId: 'different-stable-source-id')),
        );
        expect(notifier.rememberedForOutbounds('profile-a', sourceChanged, origin: origin), isNull);

        final ambiguous = parseLocalOutbounds(jsonEncode(_rememberedSelectionConfig(ambiguousBeta: true)));
        expect(notifier.rememberedForOutbounds('profile-a', ambiguous, origin: origin), isNull);
      },
    );

    test('invalidates remembered selection when the imported source list is reordered', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final notifier = SelectedProxyByProfileNotifier(prefs);
      const origin = 'https://subscription.example.test';
      final original = parseLocalOutbounds(jsonEncode(_rememberedSelectionConfig()));
      final reordered = parseLocalOutbounds(jsonEncode(_rememberedSelectionConfig(reverseSelectableOutbounds: true)));

      await notifier.selectForOutbounds('profile-a', 'Beta', original, origin: origin);

      expect(notifier.rememberedForOutbounds('profile-a', reordered, origin: origin), isNull);
    });

    test('migrates a legacy source order before refresh so removal selects its old successor', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      const origin = 'https://subscription.example.test';
      final oldConfig = _rememberedSelectionConfig();
      final oldOutbounds = parseLocalOutbounds(jsonEncode(oldConfig));
      final initial = SelectedProxyByProfileNotifier(prefs);
      await initial.selectForOutbounds('profile-a', 'Alpha', oldOutbounds, origin: origin);

      final stored = jsonDecode(prefs.getString('selected_proxy_by_profile')!) as Map<String, dynamic>;
      final legacyEntry = Map<String, dynamic>.from(stored['profile-a'] as Map)..remove('source_order');
      await prefs.setString('selected_proxy_by_profile', jsonEncode({'profile-a': legacyEntry}));
      final legacy = SelectedProxyByProfileNotifier(prefs);
      var previousConfigReads = 0;

      await legacy.rememberAndroidSubscriptionOrderBeforeRefresh(
        'profile-a',
        () async {
          previousConfigReads++;
          return jsonEncode(oldConfig);
        },
        origin: origin,
      );

      expect(previousConfigReads, 1);
      final migrated = jsonDecode(prefs.getString('selected_proxy_by_profile')!) as Map<String, dynamic>;
      final sourceOrder = (migrated['profile-a'] as Map)['source_order'] as List<dynamic>;
      expect(sourceOrder, hasLength(oldOutbounds.length));

      final refreshedConfig = _rememberedSelectionConfig();
      refreshedConfig['outbounds'] = [
        for (final outbound in oldConfig['outbounds'] as List)
          if ((outbound as Map)['tag'] != 'Alpha') outbound,
      ];
      final refreshed = parseLocalOutbounds(jsonEncode(refreshedConfig));
      expect(legacy.rememberedForOutbounds('profile-a', refreshed, origin: origin), isNull);
      final decision = legacy.androidSubscriptionSelectionForOutbounds('profile-a', refreshed, origin: origin);
      expect(decision?.tag, 'Beta');
    });

    test('committing a reordered subscription replaces its fallback order before a route is removed', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final notifier = SelectedProxyByProfileNotifier(prefs);
      const origin = 'https://subscription.example.test';

      Map<String, dynamic> subscriptionConfig(List<String> selectableOrder) {
        final config = _rememberedSelectionConfig();
        final original = (config['outbounds'] as List)
            .map((item) => Map<String, dynamic>.from(item as Map))
            .toList();
        final byTag = <String, Map<String, dynamic>>{
          for (final outbound in original) outbound['tag'] as String: outbound,
          'Gamma': {
            'type': 'vless',
            'tag': 'Gamma',
            'server': 'gamma.example.test',
            'server_port': 443,
            'uuid': '00000000-0000-0000-0000-000000000003',
            'tls': {'enabled': true, 'server_name': 'gamma.example.test'},
          },
        };
        config['outbounds'] = [
          for (final tag in selectableOrder) byTag[tag]!,
          byTag['direct']!,
        ];
        final subscription = config['subscription'] as Map<String, dynamic>;
        final provenance = subscription['import_provenance'] as Map<String, dynamic>;
        final routes = provenance['routes'] as Map<String, dynamic>;
        routes['Gamma'] = {
          'source_tag': 'publisher-gamma',
          'runtime_tag': 'Gamma',
          'source_id': 'stable-gamma-id',
          'options_tag': 'publisher-gamma',
          'ambiguous': false,
        };
        return config;
      }

      final originalRaw = jsonEncode(subscriptionConfig(['Alpha', 'Beta', 'Gamma']));
      final original = parseLocalOutbounds(originalRaw);
      await notifier.selectForOutbounds('profile-a', 'Beta', original, origin: origin);

      final reorderedRaw = jsonEncode(subscriptionConfig(['Alpha', 'Gamma', 'Beta']));
      await notifier.rememberCommittedAndroidSubscriptionSelection('profile-a', reorderedRaw, origin: origin);
      final reordered = parseLocalOutbounds(reorderedRaw);
      expect(notifier.rememberedForOutbounds('profile-a', reordered, origin: origin), 'Beta');

      final afterRemoval = parseLocalOutbounds(jsonEncode(subscriptionConfig(['Alpha', 'Gamma'])));
      final decision = notifier.androidSubscriptionSelectionForOutbounds('profile-a', afterRemoval, origin: origin);
      expect(
        decision?.tag,
        'Alpha',
        reason: 'after the committed order Alpha, Gamma, Beta, removing Beta wraps to refreshed-order Alpha; the old order would choose Gamma',
      );
    });

    test('Android subscription selection follows its source across a refreshed reorder and stays origin scoped', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final notifier = SelectedProxyByProfileNotifier(prefs);
      const origin = 'https://subscription.example.test';
      const otherOrigin = 'https://other-subscription.example.test';
      LocalOutbound outbound(String tag, String source, String security) => LocalOutbound(
        tag: tag,
        type: 'vless',
        server: '$tag.example.test',
        serverPort: 443,
        selectionIdentity: security,
        selectionSourceIdentity: source,
      );
      final original = [
        outbound('Alpha', 'source-alpha', 'security-alpha'),
        outbound('Beta', 'source-beta', 'security-beta'),
        outbound('Gamma', 'source-gamma', 'security-gamma'),
      ];
      final refreshed = [
        outbound('Gamma', 'source-gamma', 'security-gamma'),
        outbound('Alpha', 'source-alpha', 'security-alpha'),
        outbound('Beta', 'source-beta', 'security-beta'),
      ];

      await notifier.selectForOutbounds('profile-a', 'Beta', original, origin: origin);

      final decision = notifier.androidSubscriptionSelectionForOutbounds('profile-a', refreshed, origin: origin);
      expect(decision?.tag, 'Beta');
      expect(
        resolveSelectedOutboundTag(
          refreshed.map((item) => item.tag),
          remembered: 'Alpha',
          androidSubscriptionSelection: decision,
        ),
        'Beta',
        reason: 'the verified selected source wins over the generic remembered fallback after reordering',
      );
      expect(
        notifier.androidSubscriptionSelectionForOutbounds('profile-a', refreshed, origin: otherOrigin),
        isNull,
      );
      expect(
        notifier.androidSubscriptionSelectionForOutbounds('profile-a', refreshed, origin: null),
        isNull,
      );
    });

    test('Android subscription removal selects the first surviving old successor, then wraps to refreshed order', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final notifier = SelectedProxyByProfileNotifier(prefs);
      const origin = 'https://subscription.example.test';
      LocalOutbound outbound(String tag, String source) => LocalOutbound(
        tag: tag,
        type: 'vless',
        server: '$tag.example.test',
        serverPort: 443,
        selectionIdentity: 'security-$source',
        selectionSourceIdentity: source,
      );
      final original = [
        outbound('Alpha', 'source-alpha'),
        outbound('Beta', 'source-beta'),
        outbound('Gamma', 'source-gamma'),
        outbound('Delta', 'source-delta'),
      ];

      await notifier.selectForOutbounds('profile-a', 'Beta', original, origin: origin);
      final afterRemoval = [
        outbound('Delta', 'source-delta'),
        outbound('Gamma', 'source-gamma'),
        outbound('Alpha', 'source-alpha'),
      ];
      final successor = notifier.androidSubscriptionSelectionForOutbounds('profile-a', afterRemoval, origin: origin);
      expect(successor?.tag, 'Gamma');
      expect(
        resolveSelectedOutboundTag(afterRemoval.map((item) => item.tag), androidSubscriptionSelection: successor),
        'Gamma',
      );

      await notifier.selectForOutbounds('profile-a', 'Delta', original, origin: origin);
      final wrappedCatalog = [
        outbound('Gamma', 'source-gamma'),
        outbound('Alpha', 'source-alpha'),
        outbound('Beta', 'source-beta'),
      ];
      final wrapped = notifier.androidSubscriptionSelectionForOutbounds('profile-a', wrappedCatalog, origin: origin);
      expect(wrapped?.tag, 'Gamma');
      expect(
        resolveSelectedOutboundTag(wrappedCatalog.map((item) => item.tag), androidSubscriptionSelection: wrapped),
        'Gamma',
      );
    });

    test('Android subscription selection fails closed for an ambiguous source and explicit pending selection wins', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final notifier = SelectedProxyByProfileNotifier(prefs);
      const origin = 'https://subscription.example.test';
      const original = [
        LocalOutbound(
          tag: 'Alpha',
          type: 'vless',
          server: 'alpha.example.test',
          serverPort: 443,
          selectionIdentity: 'security-alpha',
          selectionSourceIdentity: 'source-alpha',
        ),
        LocalOutbound(
          tag: 'Beta',
          type: 'vless',
          server: 'beta.example.test',
          serverPort: 443,
          selectionIdentity: 'security-beta',
          selectionSourceIdentity: 'source-beta',
        ),
      ];
      const ambiguousRefresh = [
        LocalOutbound(
          tag: 'Alpha',
          type: 'vless',
          server: 'alpha.example.test',
          serverPort: 443,
          selectionIdentity: 'security-alpha',
          selectionSourceIdentity: 'source-alpha',
        ),
        LocalOutbound(
          tag: 'Beta renamed',
          type: 'vless',
          server: 'beta.example.test',
          serverPort: 443,
          selectionIdentity: 'security-beta',
          selectionSourceIdentity: 'source-beta',
          selectionAmbiguous: true,
        ),
      ];

      await notifier.selectForOutbounds('profile-a', 'Beta', original, origin: origin);
      final decision = notifier.androidSubscriptionSelectionForOutbounds(
        'profile-a',
        ambiguousRefresh,
        origin: origin,
      );

      expect(decision, isNotNull, reason: 'a bound but unsafe selection is distinct from no bound record');
      expect(decision!.tag, isNull);
      expect(
        resolveSelectedOutboundTag(
          ambiguousRefresh.map((item) => item.tag),
          remembered: 'Alpha',
          androidSubscriptionSelection: decision,
        ),
        isNull,
        reason: 'an ambiguous bound source must not fall through to the generic remembered or first-route fallback',
      );
      expect(
        resolveSelectedOutboundTag(
          ambiguousRefresh.map((item) => item.tag),
          pending: 'Alpha',
          remembered: 'Beta renamed',
          androidSubscriptionSelection: decision,
        ),
        'Alpha',
        reason: 'an explicit pending choice remains authoritative over automatic subscription continuity',
      );
    });

    test('malformed optional continuity on remembered B is ignored in ordinary mode', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final notifier = SelectedProxyByProfileNotifier(prefs);
      const origin = 'https://subscription.example.test';
      final original = parseLocalOutbounds(jsonEncode(_rememberedSelectionConfig()));
      final malformed = parseLocalOutbounds(
        jsonEncode(_rememberedSelectionConfig(betaAuthKey: 'malformed-new-descriptor-key')),
      );
      await notifier.selectForOutbounds('profile-a', 'Beta', original, origin: origin);

      final rememberedTag = notifier.rememberedForOutbounds('profile-a', malformed, origin: origin);
      expect(rememberedTag, 'Beta');
      expect(resolveSelectedOutboundTag(['Alpha', 'Beta'], remembered: rememberedTag), 'Beta');

      final coreConfig = jsonEncode({
        'route': {'final': 'Beta'},
        'outbounds': [
          {
            'type': 'vless',
            'tag': 'Alpha',
            'server': 'alpha.example.test',
            'server_port': 443,
            'uuid': '00000000-0000-0000-0000-000000000001',
          },
          {
            'type': 'vless',
            'tag': 'Beta',
            'server': 'beta.example.test',
            'server_port': 443,
            'uuid': '00000000-0000-0000-0000-000000000002',
          },
        ],
      });
      final malformedMetadata = jsonEncode({
        'subscription': {
          'outbound_options': {
            'publisher-beta': {'continuity': true},
          },
        },
      });

      final plan = await SelectedConnectionPlan.resolve(
        profileId: 'profile-a',
        generation: 1,
        coreConfig: coreConfig,
        metadataContent: malformedMetadata,
        selectedTag: rememberedTag!,
        origin: origin,
        sourceTag: 'publisher-beta',
        optionsTag: 'publisher-beta',
        sourceId: 'stable-beta-id',
        now: DateTime.utc(2026, 11, 5),
      );

      expect(plan.isProtected, isFalse);
      final preparedOutbounds = (jsonDecode(plan.preparedConfig) as Map<String, dynamic>)['outbounds'] as List;
      expect(preparedOutbounds.any((outbound) => (outbound as Map)['type'] == 'wireguard'), isFalse);
      expect(preparedOutbounds.any((outbound) => (outbound as Map).containsKey('continuity')), isFalse);
    });

    test('does not persist or reuse ambiguous imported identity', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final notifier = SelectedProxyByProfileNotifier(prefs);
      const origin = 'https://subscription.example.test';
      final outbounds = parseLocalOutbounds(
        jsonEncode(_rememberedSelectionConfig(ambiguousBeta: true, xrayBeta: true)),
      );

      expect(ambiguousSelectionTags(outbounds), contains('Beta'));
      await notifier.selectForOutbounds('profile-a', 'Beta', outbounds, origin: origin);

      expect(notifier.state, isEmpty);
      expect(prefs.getString('selected_proxy_by_profile'), '{}');
      expect(notifier.rememberedForOutbounds('profile-a', outbounds, origin: origin), isNull);
    });

    test('reloads an externally updated selection through the verified outbound wrapper', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final firstStore = SelectedProxyByProfileNotifier(prefs);
      final secondStore = SelectedProxyByProfileNotifier(prefs);
      const origin = 'https://subscription.example.test';
      final outbounds = parseLocalOutbounds(jsonEncode(_rememberedSelectionConfig()));

      await firstStore.selectForOutbounds('profile-a', 'Alpha', outbounds, origin: origin);
      await secondStore.selectForOutbounds('profile-a', 'Beta', outbounds, origin: origin);
      expect(firstStore.rememberedForOutbounds('profile-a', outbounds, origin: origin), 'Alpha');

      expect(await firstStore.latestRememberedForOutbounds('profile-a', outbounds, origin: origin), 'Beta');
    });

    test('reloads an externally updated remembered selection before the latest lookup', () async {
      SharedPreferences.setMockInitialValues({
        'selected_proxy_by_profile': jsonEncode({
          'profile-a': {'tag': 'Alpha', 'fingerprint': 'fingerprint-alpha'},
        }),
      });
      final prefs = await SharedPreferences.getInstance();
      final notifier = SelectedProxyByProfileNotifier(prefs);

      expect(
        notifier.rememberedTagFor('profile-a', const ['Alpha', 'Beta'], selectionFingerprint: 'fingerprint-alpha'),
        'Alpha',
      );
      await prefs.setString(
        'selected_proxy_by_profile',
        jsonEncode({
          'profile-a': {'tag': 'Beta', 'fingerprint': 'fingerprint-beta'},
        }),
      );
      expect(
        notifier.rememberedTagFor('profile-a', const ['Alpha', 'Beta'], selectionFingerprint: 'fingerprint-beta'),
        isNull,
        reason: 'a normal lookup uses this notifier instance’s cached selection',
      );

      expect(
        await notifier.latestRememberedTagFor(
          'profile-a',
          const ['Alpha', 'Beta'],
          selectionFingerprint: 'fingerprint-beta',
          requireVerifiedIdentity: true,
        ),
        'Beta',
      );
      expect(
        notifier.rememberedTagFor('profile-a', const ['Alpha', 'Beta'], selectionFingerprint: 'fingerprint-beta'),
        'Beta',
      );
    });

    test('concurrent stores with a shared profile lease preserve each other’s profile selections', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final root = await Directory.systemTemp.createTemp('remembered-selection-lease-test-');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final paths = ProfilePathResolver(root);
      final firstStore = SelectedProxyByProfileNotifier(
        prefs,
        coordinator: ProfileMutationCoordinator(paths.directory),
      );
      final secondStore = SelectedProxyByProfileNotifier(
        prefs,
        coordinator: ProfileMutationCoordinator(paths.directory),
      );

      await Future.wait([
        firstStore.select(
          'profile-a',
          'Beta',
          availableTags: const ['Alpha', 'Beta'],
          selectionFingerprint: 'route-fingerprint-a',
          requireVerifiedIdentity: true,
        ),
        secondStore.select(
          'profile-b',
          'Gamma',
          availableTags: const ['Gamma', 'Delta'],
          selectionFingerprint: 'route-fingerprint-b',
          requireVerifiedIdentity: true,
        ),
      ]);

      final persisted = jsonDecode(prefs.getString('selected_proxy_by_profile')!) as Map<String, dynamic>;
      expect(persisted.keys.toSet(), {'profile-a', 'profile-b'});
      expect(
        await firstStore.latestRememberedTagFor(
          'profile-a',
          const ['Alpha', 'Beta'],
          selectionFingerprint: 'route-fingerprint-a',
          requireVerifiedIdentity: true,
        ),
        'Beta',
      );
      expect(
        await secondStore.latestRememberedTagFor(
          'profile-b',
          const ['Gamma', 'Delta'],
          selectionFingerprint: 'route-fingerprint-b',
          requireVerifiedIdentity: true,
        ),
        'Gamma',
      );
    });
  });

  group('config preparation', () {
    test('keeps unselected selector members in subscription order', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'selector',
            'tag': 'system routes',
            'outbounds': ['Zulu direct', 'Alpha direct'],
          },
          {'type': 'direct', 'tag': 'Zulu direct'},
          {'type': 'direct', 'tag': 'Alpha direct'},
          {'type': 'vless', 'tag': 'Chosen server', 'server': 'chosen.example', 'server_port': 443},
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Chosen server')) as Map<String, dynamic>;
      final selector = (prepared['outbounds'] as List<dynamic>).whereType<Map>().singleWhere(
        (outbound) => outbound['tag'] == 'system routes',
      );

      expect(selector['outbounds'], ['Zulu direct', 'Alpha direct']);
    });

    test('promotes selected outbound before core builds selector default', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'selector',
            'tag': 'select',
            'outbounds': ['Zeta', 'Alpha'],
          },
          {'type': 'vless', 'tag': 'Zeta', 'server': 'zeta.example', 'server_port': 443},
          {'type': 'turncoat', 'tag': 'Zeta transport §hide§', 'server': 'turn.example', 'server_port': 3478},
          {'type': 'hysteria2', 'tag': 'Alpha', 'server': 'alpha.example', 'server_port': 443},
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Alpha')) as Map<String, dynamic>;
      final outbounds = prepared['outbounds'] as List<dynamic>;
      final selector = outbounds.first as Map<String, dynamic>;
      final selectable = outbounds.whereType<Map>().where((outbound) {
        final type = outbound['type']?.toString();
        final tag = outbound['tag']?.toString() ?? '';
        return type != 'selector' && type != 'turncoat' && !tag.contains('§hide§');
      }).toList();

      expect(selector['default'], 'Alpha');
      expect(selector['outbounds'], ['Alpha']);
      expect(selectable.first['tag'], 'Alpha');
    });

    test('strips Marten subscription metadata before selected config reaches core', () {
      final raw = jsonEncode({
        'split_tunnel': {
          'bypass_apps': ['ru.example.app'],
        },
        'servers': [
          {'tag': 'US', 'server': 'us.example', 'server_port': 443},
        ],
        'subscription': {'updated_at': '2026-07-03T00:00:00Z'},
        'outbounds': [
          {
            'type': 'selector',
            'tag': 'select',
            'outbounds': ['US'],
          },
          {'type': 'vless', 'tag': 'US', 'server': 'us.example', 'server_port': 443},
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'US')) as Map<String, dynamic>;

      expect(prepared, isNot(contains('split_tunnel')));
      expect(prepared, isNot(contains('servers')));
      expect(prepared, isNot(contains('subscription')));
    });

    test('strips Marten subscription metadata from null-padded selected configs', () {
      final raw =
          '${jsonEncode({
            'split_tunnel': {
              'bypass_apps': ['ru.example.app'],
            },
            'servers': [
              {'tag': 'US', 'server': 'us.example', 'server_port': 443},
            ],
            'subscription': {'updated_at': '2026-07-03T00:00:00Z'},
            'outbounds': [
              {
                'type': 'selector',
                'tag': 'select',
                'outbounds': ['US'],
              },
              {'type': 'vless', 'tag': 'US', 'server': 'us.example', 'server_port': 443},
            ],
          })}\u0000\u0000{"stale":"tail"}';

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'US')) as Map<String, dynamic>;

      expect(prepared, isNot(contains('split_tunnel')));
      expect(prepared, isNot(contains('servers')));
      expect(prepared, isNot(contains('subscription')));
    });

    test('preserves selected direct VLESS endpoint before core starts', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'selector',
            'tag': 'select',
            'outbounds': ['US'],
          },
          {
            'type': 'vless',
            'tag': 'US',
            'server': '203.0.113.10',
            'server_port': 443,
            'tls': {'enabled': true, 'server_name': 'usa.example'},
          },
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'US')) as Map<String, dynamic>;
      final us = (prepared['outbounds'] as List<dynamic>).whereType<Map>().singleWhere(
        (outbound) => outbound['tag'] == 'US',
      );

      expect(us['server'], '203.0.113.10');
    });

    test('preserves selected Xray VLESS TCP endpoint before core starts', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'xray',
            'tag': 'Germany',
            'xconfig': {
              'outbounds': [
                {
                  'protocol': 'vless',
                  'tag': 'Germany',
                  'settings': {
                    'vnext': [
                      {
                        'address': '203.0.113.20',
                        'port': 443,
                        'users': [
                          {'id': 'uuid', 'encryption': 'none'},
                        ],
                      },
                    ],
                  },
                  'streamSettings': {
                    'network': 'tcp',
                    'security': 'tls',
                    'tlsSettings': {'serverName': 'de.example'},
                  },
                },
              ],
            },
          },
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Germany')) as Map<String, dynamic>;
      final germany = (prepared['outbounds'] as List<dynamic>).whereType<Map>().singleWhere(
        (outbound) => outbound['tag'] == 'Germany',
      );
      final xconfig = germany['xconfig'] as Map<String, dynamic>;
      final xout = (xconfig['outbounds'] as List<dynamic>).whereType<Map>().single;
      final settings = xout['settings'] as Map<String, dynamic>;
      final vnext = (settings['vnext'] as List<dynamic>).whereType<Map>().single;

      expect(vnext['address'], '203.0.113.20');
    });

    test('keeps selected Xray VLESS xHTTP IP endpoint before core starts', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'xray',
            'tag': 'Germany',
            'xconfig': {
              'outbounds': [
                {
                  'protocol': 'vless',
                  'tag': 'Germany',
                  'settings': {
                    'vnext': [
                      {
                        'address': '203.0.113.20',
                        'port': 443,
                        'users': [
                          {'id': 'uuid', 'encryption': 'none'},
                        ],
                      },
                    ],
                  },
                  'streamSettings': {
                    'network': 'xhttp',
                    'security': 'tls',
                    'tlsSettings': {'serverName': 'de.example'},
                    'xhttpSettings': {'host': 'de.example', 'path': '/assets/api/events', 'mode': 'packet-up'},
                  },
                },
              ],
            },
          },
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Germany')) as Map<String, dynamic>;
      final germany = (prepared['outbounds'] as List<dynamic>).whereType<Map>().singleWhere(
        (outbound) => outbound['tag'] == 'Germany',
      );
      final xconfig = germany['xconfig'] as Map<String, dynamic>;
      final xout = (xconfig['outbounds'] as List<dynamic>).whereType<Map>().single;
      final settings = xout['settings'] as Map<String, dynamic>;
      final vnext = (settings['vnext'] as List<dynamic>).whereType<Map>().single;

      expect(vnext['address'], '203.0.113.20');
    });

    test('keeps selected native VLESS xHTTP IP endpoint before core starts', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'vless',
            'tag': 'Germany',
            'server': '203.0.113.20',
            'server_port': 443,
            'uuid': '00000000-0000-0000-0000-000000000000',
            'tls': {
              'enabled': true,
              'server_name': 'de.example',
              'alpn': ['h2'],
              'utls': {'enabled': true, 'fingerprint': 'firefox'},
            },
            'transport': {'type': 'xhttp', 'host': 'de.example', 'path': '/assets/api/events', 'mode': 'stream-up'},
          },
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Germany')) as Map<String, dynamic>;
      final germany = (prepared['outbounds'] as List<dynamic>).whereType<Map>().singleWhere(
        (outbound) => outbound['tag'] == 'Germany',
      );
      final tls = germany['tls'] as Map<String, dynamic>;
      final transport = germany['transport'] as Map<String, dynamic>;

      expect(germany['server'], '203.0.113.20');
      expect(tls['alpn'], ['h2']);
      expect((tls['utls'] as Map<String, dynamic>)['fingerprint'], 'firefox');
      expect(transport['mode'], 'stream-up');
    });

    test('preserves selected Xray VLESS xHTTP TLS and transport settings before core starts', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'xray',
            'tag': 'Germany',
            'xconfig': {
              'outbounds': [
                {
                  'protocol': 'vless',
                  'tag': 'Germany',
                  'settings': {
                    'vnext': [
                      {
                        'address': '203.0.113.20',
                        'port': 443,
                        'users': [
                          {'id': 'uuid', 'encryption': 'none'},
                        ],
                      },
                    ],
                  },
                  'streamSettings': {
                    'network': 'xhttp',
                    'security': 'tls',
                    'tlsSettings': {
                      'serverName': 'de.example',
                      'alpn': ['h3'],
                    },
                    'xhttpSettings': {'host': 'de.example', 'path': '/assets/api/events', 'mode': 'stream-one'},
                  },
                },
              ],
            },
          },
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Germany')) as Map<String, dynamic>;
      final germany = (prepared['outbounds'] as List<dynamic>).whereType<Map>().singleWhere(
        (outbound) => outbound['tag'] == 'Germany',
      );
      final xconfig = germany['xconfig'] as Map<String, dynamic>;
      final xout = (xconfig['outbounds'] as List<dynamic>).whereType<Map>().single;
      final stream = xout['streamSettings'] as Map<String, dynamic>;
      final tls = stream['tlsSettings'] as Map<String, dynamic>;
      final xhttp = stream['xhttpSettings'] as Map<String, dynamic>;

      expect(tls['alpn'], ['h3']);
      expect(tls.containsKey('fingerprint'), isFalse);
      expect(xhttp['mode'], 'stream-one');
    });

    test('preserves selected Xray VLESS xHTTP when ALPN is empty before core starts', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'xray',
            'tag': 'Germany',
            'xconfig': {
              'outbounds': [
                {
                  'protocol': 'vless',
                  'streamSettings': {
                    'network': 'xhttp',
                    'security': 'tls',
                    'tlsSettings': {'serverName': 'de.example'},
                    'xhttpSettings': {'host': 'de.example', 'path': '/assets/api/events', 'mode': 'auto'},
                  },
                },
              ],
            },
          },
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Germany')) as Map<String, dynamic>;
      final germany = (prepared['outbounds'] as List<dynamic>).whereType<Map>().singleWhere(
        (outbound) => outbound['tag'] == 'Germany',
      );
      final xconfig = germany['xconfig'] as Map<String, dynamic>;
      final xout = (xconfig['outbounds'] as List<dynamic>).whereType<Map>().single;
      final stream = xout['streamSettings'] as Map<String, dynamic>;
      final tls = stream['tlsSettings'] as Map<String, dynamic>;
      final xhttp = stream['xhttpSettings'] as Map<String, dynamic>;

      expect(tls.containsKey('alpn'), isFalse);
      expect(tls.containsKey('fingerprint'), isFalse);
      expect(xhttp['mode'], 'auto');
    });

    test('preserves h2-only ALPN for selected Xray VLESS xHTTP before core starts', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'xray',
            'tag': 'Germany',
            'xconfig': {
              'outbounds': [
                {
                  'protocol': 'vless',
                  'streamSettings': {
                    'network': 'xhttp',
                    'security': 'tls',
                    'tlsSettings': {
                      'serverName': 'de.example',
                      'alpn': ['h2'],
                    },
                    'xhttpSettings': {'host': 'de.example', 'path': '/assets/api/events', 'mode': 'stream-up'},
                  },
                },
              ],
            },
          },
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Germany')) as Map<String, dynamic>;
      final germany = (prepared['outbounds'] as List<dynamic>).whereType<Map>().singleWhere(
        (outbound) => outbound['tag'] == 'Germany',
      );
      final xconfig = germany['xconfig'] as Map<String, dynamic>;
      final xout = (xconfig['outbounds'] as List<dynamic>).whereType<Map>().single;
      final stream = xout['streamSettings'] as Map<String, dynamic>;
      final tls = stream['tlsSettings'] as Map<String, dynamic>;
      final xhttp = stream['xhttpSettings'] as Map<String, dynamic>;

      expect(tls['alpn'], ['h2']);
      expect(tls.containsKey('fingerprint'), isFalse);
      expect(xhttp['mode'], 'stream-up');
    });

    test('preserves mixed ALPN and stream-one mode before core starts', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'xray',
            'tag': 'Germany',
            'xconfig': {
              'outbounds': [
                {
                  'protocol': 'vless',
                  'streamSettings': {
                    'network': 'xhttp',
                    'security': 'tls',
                    'tlsSettings': {
                      'serverName': 'de.example',
                      'alpn': ['h2', 'http/1.1'],
                    },
                    'xhttpSettings': {'host': 'de.example', 'path': '/assets/api/events', 'mode': 'stream-one'},
                  },
                },
              ],
            },
          },
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Germany')) as Map<String, dynamic>;
      final germany = (prepared['outbounds'] as List<dynamic>).whereType<Map>().singleWhere(
        (outbound) => outbound['tag'] == 'Germany',
      );
      final xconfig = germany['xconfig'] as Map<String, dynamic>;
      final xout = (xconfig['outbounds'] as List<dynamic>).whereType<Map>().single;
      final stream = xout['streamSettings'] as Map<String, dynamic>;
      final tls = stream['tlsSettings'] as Map<String, dynamic>;
      final xhttp = stream['xhttpSettings'] as Map<String, dynamic>;

      expect(tls['alpn'], ['h2', 'http/1.1']);
      expect(tls.containsKey('fingerprint'), isFalse);
      expect(xhttp['mode'], 'stream-one');
    });

    test('preserves Xray VLESS xHTTP TLS fingerprint before core starts', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'xray',
            'tag': 'Germany',
            'xconfig': {
              'outbounds': [
                {
                  'protocol': 'vless',
                  'streamSettings': {
                    'network': 'xhttp',
                    'security': 'tls',
                    'tlsSettings': {
                      'serverName': 'de.example',
                      'alpn': ['http/1.1'],
                      'fingerprint': 'firefox',
                    },
                    'xhttpSettings': {'host': 'de.example', 'path': '/assets/api/events', 'mode': 'packet-up'},
                  },
                },
              ],
            },
          },
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Germany')) as Map<String, dynamic>;
      final germany = (prepared['outbounds'] as List<dynamic>).whereType<Map>().singleWhere(
        (outbound) => outbound['tag'] == 'Germany',
      );
      final xconfig = germany['xconfig'] as Map<String, dynamic>;
      final xout = (xconfig['outbounds'] as List<dynamic>).whereType<Map>().single;
      final stream = xout['streamSettings'] as Map<String, dynamic>;
      final tls = stream['tlsSettings'] as Map<String, dynamic>;
      final xhttp = stream['xhttpSettings'] as Map<String, dynamic>;

      expect(tls['alpn'], ['http/1.1']);
      expect(tls['fingerprint'], 'firefox');
      expect(xhttp['mode'], 'packet-up');
    });

    test('removes TURNcoat dependencies that belong to another selected server', () {
      final raw = jsonEncode({
        'servers': [
          {'tag': 'Plain'},
          {'tag': 'Turn'},
        ],
        'outbounds': [
          {
            'type': 'selector',
            'tag': 'select',
            'outbounds': ['Plain', 'Turn'],
          },
          {'type': 'vless', 'tag': 'Plain', 'server': 'plain.example', 'server_port': 443},
          {
            'type': 'hysteria2',
            'tag': 'Turn',
            'server': 'turn-backend.example',
            'server_port': 443,
            'detour': 'Turn transport §hide§',
          },
          {'type': 'turncoat', 'tag': 'Turn transport §hide§', 'server': 'turn.example', 'server_port': 3478},
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Plain')) as Map<String, dynamic>;
      final outbounds = prepared['outbounds'] as List<dynamic>;
      final tags = outbounds.whereType<Map>().map((outbound) => outbound['tag']?.toString()).toList();
      final types = outbounds.whereType<Map>().map((outbound) => outbound['type']?.toString()).toList();

      expect(tags, contains('Plain'));
      expect(tags, isNot(contains('Turn')));
      expect(tags, isNot(contains('Turn transport §hide§')));
      expect(types, isNot(contains('turncoat')));
      expect(selectedOutboundUsesTurncoat(raw, 'Plain'), isFalse);
    });

    test('keeps TURNcoat dependency for the selected server and detects it', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'selector',
            'tag': 'select',
            'outbounds': ['Plain', 'Turn'],
          },
          {'type': 'vless', 'tag': 'Plain', 'server': 'plain.example', 'server_port': 443},
          {
            'type': 'hysteria2',
            'tag': 'Turn',
            'server': 'turn-backend.example',
            'server_port': 443,
            'detour': 'Turn transport §hide§',
          },
          {'type': 'turncoat', 'tag': 'Turn transport §hide§', 'server': 'turn.example', 'server_port': 3478},
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Turn')) as Map<String, dynamic>;
      final outbounds = prepared['outbounds'] as List<dynamic>;
      final tags = outbounds.whereType<Map>().map((outbound) => outbound['tag']?.toString()).toList();

      expect(tags, contains('Turn'));
      expect(tags, contains('Turn transport §hide§'));
      expect(tags, isNot(contains('Plain')));
      expect(selectedOutboundUsesTurncoat(raw, 'Turn'), isTrue);
    });

    test('detects TURNcoat dependency from nested detour fields', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'amneziawg',
            'tag': 'Turn AWG',
            'server': 'turn-backend.example',
            'server_port': 443,
            'dialer_options': {'detour': 'Turn transport §hide§'},
          },
          {'type': 'turncoat', 'tag': 'Turn transport §hide§', 'server': 'turn.example', 'server_port': 3478},
        ],
      });

      final prepared = jsonDecode(prepareConfigForSelectedOutbound(raw, 'Turn AWG')) as Map<String, dynamic>;
      final outbounds = prepared['outbounds'] as List<dynamic>;
      final tags = outbounds.whereType<Map>().map((outbound) => outbound['tag']?.toString()).toList();

      expect(tags, contains('Turn AWG'));
      expect(tags, contains('Turn transport §hide§'));
      expect(selectedOutboundUsesTurncoat(raw, 'Turn AWG'), isTrue);
    });

    test('keeps selected TURNcoat route across supported backend protocols', () {
      const cases = [
        (type: 'vless', name: 'VLESS', nestedDetour: false),
        (type: 'hysteria2', name: 'Hysteria2', nestedDetour: false),
        (type: 'wireguard', name: 'WireGuard', nestedDetour: true),
        (type: 'amneziawg', name: 'AWG', nestedDetour: true),
        (type: 'trojan', name: 'Trojan', nestedDetour: false),
        (type: 'tuic', name: 'TUIC', nestedDetour: false),
      ];

      for (final item in cases) {
        final plainTag = '${item.name} Plain';
        final turnTag = '${item.name} Turn';
        final helperTag = '${item.name} transport §hide§';
        final turnOutbound = <String, dynamic>{
          'type': item.type,
          'tag': turnTag,
          'server': 'turn-${item.type}.example',
          'server_port': 443,
          if (item.nestedDetour) 'dialer_options': {'detour': helperTag} else 'detour': helperTag,
        };
        final raw = jsonEncode({
          'outbounds': [
            {
              'type': 'selector',
              'tag': 'select',
              'outbounds': [plainTag, turnTag],
            },
            {'type': item.type, 'tag': plainTag, 'server': 'plain-${item.type}.example', 'server_port': 443},
            turnOutbound,
            {'type': 'turncoat', 'tag': helperTag, 'server': 'turn.example', 'server_port': 3478},
          ],
        });

        final plainPrepared = jsonDecode(prepareConfigForSelectedOutbound(raw, plainTag)) as Map<String, dynamic>;
        final plainTags = (plainPrepared['outbounds'] as List<dynamic>)
            .whereType<Map>()
            .map((outbound) => outbound['tag']?.toString())
            .toList();

        expect(plainTags, contains(plainTag), reason: item.name);
        expect(plainTags, isNot(contains(turnTag)), reason: item.name);
        expect(plainTags, isNot(contains(helperTag)), reason: item.name);
        expect(selectedOutboundUsesTurncoat(raw, plainTag), isFalse, reason: item.name);

        final turnPrepared = jsonDecode(prepareConfigForSelectedOutbound(raw, turnTag)) as Map<String, dynamic>;
        final turnTags = (turnPrepared['outbounds'] as List<dynamic>)
            .whereType<Map>()
            .map((outbound) => outbound['tag']?.toString())
            .toList();

        expect(turnTags, contains(turnTag), reason: item.name);
        expect(turnTags, contains(helperTag), reason: item.name);
        expect(turnTags, isNot(contains(plainTag)), reason: item.name);
        expect(selectedOutboundUsesTurncoat(raw, turnTag), isTrue, reason: item.name);
      }
    });
  });
}

String _validLocalOutboundsJsonOfLength(int length) {
  final config = {
    'outbounds': [
      {'type': 'vless', 'tag': 'Alpha', 'server': 'alpha.example', 'server_port': 443},
    ],
    'padding': '',
  };
  final emptyPaddingConfig = jsonEncode(config);
  final paddingLength = length - emptyPaddingConfig.length;
  if (paddingLength < 0) {
    throw ArgumentError.value(length, 'length', 'must fit the valid config envelope');
  }

  config['padding'] = List<String>.filled(paddingLength, 'x').join();
  final raw = jsonEncode(config);
  if (raw.length != length) {
    throw StateError('expected $length bytes of ASCII JSON, got ${raw.length}');
  }
  return raw;
}

List<({String tag, String type, String server, int port, String? tlsServerName, bool usesTurncoat})>
_outboundSignatures(List<LocalOutbound> outbounds) => [
  for (final outbound in outbounds)
    (
      tag: outbound.tag,
      type: outbound.type,
      server: outbound.server,
      port: outbound.serverPort,
      tlsServerName: outbound.tlsServerName,
      usesTurncoat: outbound.usesTurncoat,
    ),
];
