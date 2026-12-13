import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/device/device_identity.dart';
import 'package:marten/core/directories/directories_provider.dart';
import 'package:marten/features/connection/data/connection_repository.dart';
import 'package:marten/features/connection/data/native_resume_config_synchronizer.dart';
import 'package:marten/features/connection/data/route_selection_identity.dart';
import 'package:marten/features/connection/model/connection_failure.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';
import 'package:marten/features/profile/data/profile_data_mapper.dart';
import 'package:marten/features/profile/data/profile_data_providers.dart';
import 'package:marten/features/settings/data/config_option_data_providers.dart';
import 'package:marten/martencore/marten_core_service_provider.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'connection_data_providers.g.dart';

final nativeResumeConfigPublisherProvider = Provider<NativeResumeConfigPublisher>(
  (_) => const MethodChannelNativeResumeConfigPublisher(),
);

final nativeResumeConfigSynchronizerProvider = Provider<NativeResumeConfigSynchronizer>((ref) {
  final pendingSelection = ref.watch(pendingProxySelectionProvider.notifier);
  final rememberedSelection = ref.watch(selectedProxyByProfileProvider.notifier);
  return NativeResumeConfigSynchronizer(
    profilePathResolver: ref.watch(profilePathResolverProvider),
    deviceIdentity: ref.watch(deviceIdentityProvider.future),
    publisher: ref.watch(nativeResumeConfigPublisherProvider),
    readDestinationBypass: (subscription) =>
        ref.read(configOptionRepositoryProvider).readDestinationBypass(subscription),
    isProfileCurrent: (profile) async {
      final latest = await ref.read(profileDataSourceProvider).watchActiveProfile().first;
      return latest?.toEntity() == profile;
    },
    resolveSelectedTag: (profile, tags) => tags.isEmpty ? null : tags.first,
    resolveSelectedTagFromConfig: (profile, tags, raw) async {
      final items = selectionOutboundsFromConfig(raw, tags);
      final origin = routeSelectionOrigin(profile);
      final remembered = await rememberedSelection.latestRememberedForOutbounds(profile.id, items, origin: origin);
      final androidSelection = rememberedSelection.androidSubscriptionSelectionForOutbounds(
        profile.id,
        items,
        origin: origin,
      );
      final selected = resolveSelectedOutboundTag(
        tags,
        pending: pendingSelection.selectedForOutbounds(profile.id, items, origin: origin, revision: profile.revision),
        remembered: remembered,
        androidSubscriptionSelection: androidSelection,
      );
      if (androidSelection != null && selected == null) {
        throw const ConnectionFailure.invalidConfig('The selected subscription route is ambiguous or unavailable.');
      }
      return selected;
    },
  );
});

@Riverpod(keepAlive: true)
ConnectionRepository connectionRepository(Ref ref) {
  return ConnectionRepositoryImpl(
    ref: ref,
    directories: ref.watch(appDirectoriesProvider).requireValue,
    configOptionRepository: ref.watch(configOptionRepositoryProvider),
    singbox: ref.watch(martenCoreServiceProvider),
    profilePathResolver: ref.watch(profilePathResolverProvider),
    readDeviceIdentity: () => ref.read(deviceIdentityProvider.future),
    readProfileConfig: (id) async {
      final repository = await ref.read(profileRepositoryProvider.future);
      return repository.getRawConfig(id).getOrElse((failure) => throw failure).run();
    },
    nativeResumeConfigSynchronizer: ref.watch(nativeResumeConfigSynchronizerProvider),
  );
}
