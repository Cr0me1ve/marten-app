import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/features/connection/data/continuity_preference_store.dart';
import 'package:marten/features/settings/widget/continuity_preference_tile.dart';

final class _PendingPreferenceController extends ContinuityPreferenceController {
  _PendingPreferenceController(this.pending);

  final Future<ContinuityPreference> pending;

  @override
  Future<ContinuityPreference> build() => pending;
}

final class _FailedPreferenceController extends ContinuityPreferenceController {
  @override
  Future<ContinuityPreference> build() => Future.error(StateError('preference read failed'));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpTile(WidgetTester tester, ContinuityPreferenceController Function() controller) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          translationsProvider.overrideWith((_) => Translations()),
          continuityPreferenceProvider.overrideWith(controller),
        ],
        child: const MaterialApp(home: Scaffold(body: ContinuityPreferenceTile())),
      ),
    );
    await tester.pump();
  }

  SwitchListTile tile(WidgetTester tester) => tester.widget<SwitchListTile>(find.byType(SwitchListTile));

  testWidgets('shows OFF and disables the switch while the preference is loading', (tester) async {
    final pending = Completer<ContinuityPreference>();
    await pumpTile(tester, () => _PendingPreferenceController(pending.future));

    expect(tile(tester).value, isFalse);
    expect(tile(tester).onChanged, isNull);
  });

  testWidgets('shows OFF, disables the switch, and reports a failed read', (tester) async {
    await pumpTile(tester, _FailedPreferenceController.new);

    expect(tile(tester).value, isFalse);
    expect(tile(tester).onChanged, isNull);
    expect(find.text(Translations().pages.settings.general.continuityChangeFailed), findsOneWidget);
  });
}
