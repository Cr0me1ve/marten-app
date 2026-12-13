import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/db/db.dart';
import 'package:marten/core/db/provider/db_providers.dart';
import 'package:marten/features/profile/data/background_profile_refresh_scope.dart';

final class _TrackingDb extends Db {
  _TrackingDb(this.events) : super(NativeDatabase.memory());

  final List<String> events;
  int closeCalls = 0;

  @override
  Future<void> close() {
    closeCalls++;
    events.add('database close');
    return super.close();
  }
}

void main() {
  test('disposes provider work before closing SQLite and closes only once', () async {
    final events = <String>[];
    final database = _TrackingDb(events);
    final scope = BackgroundProfileRefreshScope(database: database);
    addTearDown(scope.close);
    final lifecycleProbe = Provider<void>((ref) {
      ref.watch(dbProvider);
      ref.onDispose(() => events.add('provider dispose'));
    });

    scope.container.read(lifecycleProbe);
    await scope.close();
    await scope.close();

    expect(events, ['provider dispose', 'database close']);
    expect(database.closeCalls, 1);
  });
}
