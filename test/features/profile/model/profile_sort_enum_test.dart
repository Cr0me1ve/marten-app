import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/localization/translations.dart';
import 'package:marten/features/profile/model/profile_sort_enum.dart';

void main() {
  test('each sort choice presents its matching localized label and icon', () async {
    final translations = await AppLocale.en.build();

    final expected = <ProfilesSort, ({String label, Object icon})>{
      ProfilesSort.lastUpdate: (
        label: translations.dialogs.sortProfiles.sort.lastUpdate,
        icon: FluentIcons.history_24_regular,
      ),
      ProfilesSort.name: (
        label: translations.dialogs.sortProfiles.sort.name,
        icon: FluentIcons.text_sort_ascending_24_regular,
      ),
    };

    expect(ProfilesSort.values, orderedEquals(expected.keys));
    for (final entry in expected.entries) {
      expect(entry.key.present(translations), entry.value.label, reason: entry.key.name);
      expect(entry.key.icon, entry.value.icon, reason: entry.key.name);
    }
    expect(ProfilesSort.lastUpdate.icon, isNot(ProfilesSort.name.icon));
  });
}
