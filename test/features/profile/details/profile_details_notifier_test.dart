import 'package:flutter_test/flutter_test.dart';
import 'package:marten/features/profile/details/profile_details_notifier.dart';

void main() {
  group('profileContentForSave', () {
    test('metadata-only edits retain the complete raw config byte-for-byte', () {
      const raw = '{\n  "route": {"rules": [1]},\n  "outbounds": []\n}\n';
      const displayed = '{"outbounds":[]}';

      final saved = profileContentForSave(
        rawConfigContent: raw,
        displayedConfigContent: displayed,
        contentChanged: false,
      );

      expect(saved, raw);
      expect(saved, contains('"route"'));
      expect(saved, endsWith('\n'));
    });

    test('an explicit content edit saves the displayed config verbatim', () {
      const raw = '{"outbounds":[{"tag":"old"}],"dns":{"servers":[]}}';
      const displayed = '{\n  "outbounds": [{"tag":"edited"}]\n}\n';

      final saved = profileContentForSave(
        rawConfigContent: raw,
        displayedConfigContent: displayed,
        contentChanged: true,
      );

      expect(saved, displayed);
      expect(saved, isNot(raw));
      expect(saved, isNot(contains('"dns"')));
    });

    test('the explicit edit flag decides which content wins even when text matches', () {
      const same = '{"outbounds":[]}';

      expect(profileContentForSave(rawConfigContent: same, displayedConfigContent: same, contentChanged: false), same);
      expect(profileContentForSave(rawConfigContent: same, displayedConfigContent: same, contentChanged: true), same);
    });

    test('empty content is preserved without adding generated fields', () {
      expect(
        profileContentForSave(rawConfigContent: '', displayedConfigContent: 'edited', contentChanged: false),
        isEmpty,
      );
      expect(profileContentForSave(rawConfigContent: 'raw', displayedConfigContent: '', contentChanged: true), isEmpty);
    });
  });
}
