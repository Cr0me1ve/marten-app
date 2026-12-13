import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/db/provider/db_providers.dart';
import 'package:marten/core/device/device_identity.dart';
import 'package:marten/core/directories/directories_provider.dart';
import 'package:marten/core/http_client/http_client_provider.dart';
import 'package:marten/features/connection/data/route_selection_identity.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';
import 'package:marten/features/profile/data/profile_data_source.dart';
import 'package:marten/features/profile/data/profile_parser.dart';
import 'package:marten/features/profile/data/profile_path_resolver.dart';
import 'package:marten/features/profile/data/profile_repository.dart';
import 'package:marten/features/settings/data/config_option_data_providers.dart';
import 'package:marten/martencore/marten_core_service_provider.dart';
import 'package:marten_native_resume/marten_native_resume.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'profile_data_providers.g.dart';

@Riverpod(keepAlive: true)
Future<ProfileRepository> profileRepository(Ref ref) async {
  final deviceIdentity = await ref.watch(deviceIdentityProvider.future);
  final isAndroid = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  final repo = ProfileRepositoryImpl(
    profileDataSource: ref.watch(profileDataSourceProvider),
    profilePathResolver: ref.watch(profilePathResolverProvider),
    readSingbox: () => ref.read(martenCoreServiceProvider),
    readConfigOptionRepository: () => ref.read(configOptionRepositoryProvider),
    profileParser: ref.watch(profileParserProvider),
    deviceIdentity: deviceIdentity,
    canonicalizeSubscription: isAndroid
        ? ({required content, required settingsJson}) =>
              MartenNativeResume.canonicalizeSubscription(content: content, settingsJson: settingsJson)
        : null,
    migrateAndroidRefreshSelection: isAndroid
        ? (profile, readPreviousConfig) => ref
              .read(selectedProxyByProfileProvider.notifier)
              .rememberAndroidSubscriptionOrderBeforeRefresh(
                profile.id,
                readPreviousConfig,
                origin: routeSelectionOrigin(profile),
              )
        : null,
    rememberCommittedAndroidRefreshSelection: isAndroid
        ? (profile, readUpdatedConfig) async => ref
              .read(selectedProxyByProfileProvider.notifier)
              .rememberCommittedAndroidSubscriptionSelection(
                profile.id,
                await readUpdatedConfig(),
                origin: routeSelectionOrigin(profile),
              )
        : null,
  );
  await repo.init().getOrElse((l) => throw l).run();
  return repo;
}

@Riverpod(keepAlive: true)
ProfileDataSource profileDataSource(Ref ref) {
  return ProfileDao(ref.watch(dbProvider));
}

@Riverpod(keepAlive: true)
ProfilePathResolver profilePathResolver(Ref ref) {
  return ProfilePathResolver.forDirectories(
    ref.watch(appDirectoriesProvider).requireValue,
    isIOS: !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS,
  );
}

@Riverpod(keepAlive: true)
ProfileParser profileParser(Ref ref) {
  return ProfileParser(ref: ref, httpClient: ref.watch(httpClientProvider));
}
