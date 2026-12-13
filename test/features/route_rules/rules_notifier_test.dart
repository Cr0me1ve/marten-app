import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/route_rules/notifier/rules_notifier.dart';
import 'package:marten/martencore/generated/v2/config/route_rule.pb.dart';

void main() {
  group('route-rule JSON imports', () {
    final routeRules = RouteRule(
      rules: [
        Rule(name: 'Direct docs', outbound: Outbound.direct, enabled: true, listOrder: 4),
        Rule(name: 'Block trackers', outbound: Outbound.block, enabled: false, listOrder: 9),
      ],
    );

    test('parses protobuf JSON and preserves each rule field', () {
      final parsed = parseRouteRulesJson(routeRules.writeToJson());

      expect(parsed.rules, hasLength(2));
      expect(parsed.rules.map((rule) => (rule.name, rule.outbound, rule.enabled, rule.listOrder)), [
        ('Direct docs', Outbound.direct, true, 4),
        ('Block trackers', Outbound.block, false, 9),
      ]);
    });

    test('accepts the legacy clipboard value encoded as a JSON string', () {
      final parsed = parseRouteRulesJson(jsonEncode(routeRules.writeToJson()));

      expect(parsed.rules.map((rule) => rule.outbound), [Outbound.direct, Outbound.block]);
      expect(parsed.rules.map((rule) => rule.name), ['Direct docs', 'Block trackers']);
    });

    test('rejects malformed JSON and rules missing a required name or outbound', () {
      for (final input in [
        '{not-json',
        '{"1":[{"3":""}]}',
        RouteRule(rules: [Rule(outbound: Outbound.direct)]).writeToJson(),
        RouteRule(rules: [Rule(name: 'No outbound')]).writeToJson(),
      ]) {
        expect(() => parseRouteRulesJson(input), throwsFormatException, reason: input);
      }
    });

    test('accepts imports at the byte limit and rejects larger UTF-8 inputs', () {
      final validFixture = RouteRule(
        rules: [Rule(name: 'Boundary rule', outbound: Outbound.direct)],
      ).writeToJson();
      final atLimit = validFixture.padRight(maxRouteRulesImportBytes);
      expect(utf8.encode(atLimit), hasLength(maxRouteRulesImportBytes));
      expect(parseRouteRulesJson(atLimit).rules.single.name, 'Boundary rule');

      expect(() => parseRouteRulesJson('$atLimit '), throwsFormatException);

      final nonAsciiOverLimit = List<String>.filled(maxRouteRulesImportBytes ~/ 2 + 1, 'é').join();
      expect(utf8.encode(nonAsciiOverLimit).length, greaterThan(maxRouteRulesImportBytes));
      expect(() => parseRouteRulesJson(nonAsciiOverLimit), throwsFormatException);
    });
  });

  group('normalizeImportedRouteRules', () {
    test('assigns sequential order and defaults only missing enabled fields to true', () {
      final imported = [
        Rule(name: 'First', outbound: Outbound.direct, listOrder: 9),
        Rule(name: 'Second', outbound: Outbound.block, listOrder: 9, enabled: false),
        Rule(name: 'Third', outbound: Outbound.direct, listOrder: 1, enabled: true),
      ];

      final normalized = normalizeImportedRouteRules(imported);

      expect(normalized.map((rule) => rule.listOrder), [0, 1, 2]);
      expect(normalized.map((rule) => rule.enabled), [true, false, true]);
      expect(normalized.map((rule) => rule.name), ['First', 'Second', 'Third']);
    });

    test('returns independent rule messages so editing imported results does not mutate input', () {
      final original = [Rule(name: 'Original', outbound: Outbound.direct, enabled: false, listOrder: 7)];

      final normalized = normalizeImportedRouteRules(original);
      normalized.single.name = 'Edited copy';
      normalized.single.enabled = true;

      expect(original.single.name, 'Original');
      expect(original.single.enabled, isFalse);
      expect(normalized.single.listOrder, 0);
    });
  });
}
