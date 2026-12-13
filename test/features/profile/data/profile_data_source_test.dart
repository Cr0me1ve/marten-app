import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:marten/core/db/db.dart';
import 'package:marten/features/profile/data/profile_data_source.dart';
import 'package:marten/features/profile/model/profile_entity.dart';
import 'package:marten/features/profile/model/profile_sort_enum.dart';

ProfileEntriesCompanion _remoteEntry({
  required String id,
  required String url,
  required bool active,
  DateTime? lastUpdate,
}) => ProfileEntriesCompanion.insert(
  id: id,
  type: ProfileType.remote,
  active: active,
  name: id,
  url: Value(url),
  lastUpdate: lastUpdate ?? DateTime.utc(2026, 7, 10),
);

void main() {
  late Db database;
  late ProfileDao profiles;

  setUp(() {
    database = Db(NativeDatabase.memory());
    profiles = ProfileDao(database);
  });

  tearDown(() => database.close());

  test('looks up a subscription URL by exact value, including query strings', () async {
    const requested = 'https://edge.example.test/sub/token';
    const similarUrls = [
      'https://edge.example.test/sub/token-extra',
      'https://edge.example.test/sub/token?format=json',
    ];
    await profiles.insert(_remoteEntry(id: 'exact', url: requested, active: false));
    await profiles.insert(_remoteEntry(id: 'suffix', url: similarUrls[0], active: false));
    await profiles.insert(_remoteEntry(id: 'query', url: similarUrls[1], active: false));

    expect((await profiles.getByUrl(requested))?.id, 'exact');
    expect(await profiles.getByUrl('$requested/child'), isNull);
    for (final url in similarUrls) {
      expect((await profiles.getByUrl(url))?.url, url);
    }
  });

  test('inserting an active profile leaves exactly one active row', () async {
    await profiles.insert(_remoteEntry(id: 'first', url: 'https://one.example.test/sub', active: true));
    await profiles.insert(_remoteEntry(id: 'second', url: 'https://two.example.test/sub', active: true));

    final rows = await profiles.watchAll(sort: ProfilesSort.lastUpdate, sortMode: SortMode.ascending).first;
    expect(rows.where((entry) => entry.active).map((entry) => entry.id), orderedEquals(['second']));
    expect((await profiles.getById('first'))?.active, isFalse);
  });

  test('content edits advance the persisted generation while selection changes do not', () async {
    await profiles.insert(_remoteEntry(id: 'profile', url: 'https://edge.example.test/sub', active: true));

    await profiles.edit('profile', const ProfileEntriesCompanion(active: Value(false)));
    expect((await profiles.getById('profile'))?.revision, 0);

    await profiles.edit('profile', const ProfileEntriesCompanion(name: Value('Renamed profile')));
    expect((await profiles.getById('profile'))?.revision, 1);

    // A same-value content write still invalidates work holding the old row.
    await profiles.edit('profile', const ProfileEntriesCompanion(name: Value('Renamed profile')));
    expect((await profiles.getById('profile'))?.revision, 2);
  });
}
