import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:fpdart/fpdart.dart';
import 'package:marten/core/crypto/profile_crypto.dart';
import 'package:marten/core/device/device_identity.dart';
import 'package:marten/features/connection/data/continuity_config.dart';
import 'package:marten/features/connection/data/continuity_preference_store.dart';
import 'package:marten/features/connection/data/protected_route_intent_store.dart';
import 'package:marten/features/connection/data/selected_connection_plan.dart';
import 'package:marten/features/connection/model/connection_failure.dart';
import 'package:marten/features/home/data/local_outbounds_provider.dart';
import 'package:marten/features/profile/data/profile_mutation_coordinator.dart';
import 'package:marten/features/profile/data/profile_parser.dart';
import 'package:marten/features/profile/data/profile_path_resolver.dart';
import 'package:marten/features/profile/model/profile_entity.dart';
import 'package:marten/features/routing/model/destination_bypass.dart';
import 'package:marten/utils/custom_loggers.dart';
import 'package:marten_native_resume/marten_native_resume.dart';
import 'package:uuid/uuid.dart';

abstract interface class NativeResumeConfigPublisher {
  Future<bool> store({required String path, required String name});

  Future<bool> clear();
}

final class MethodChannelNativeResumeConfigPublisher implements NativeResumeConfigPublisher {
  const MethodChannelNativeResumeConfigPublisher();

  static const _operationTimeout = Duration(seconds: 8);

  @override
  Future<bool> store({required String path, required String name}) =>
      MartenNativeResume.store(path: path, name: name).timeout(_operationTimeout);

  @override
  Future<bool> clear() => MartenNativeResume.clear().timeout(_operationTimeout);
}

typedef NativeResumeSelectedTagResolver = String? Function(ProfileEntity profile, List<String> availableTags);

String notificationDisplayNameForSelectedOutbound(ProfileEntity profile, String? selectedTag) {
  final selectedName = selectedTag == null ? '' : stripTagMetadata(selectedTag).trim();
  return selectedName.isEmpty ? profile.name : selectedName;
}

/// Builds and publishes the minimal encrypted Android resume configuration.
///
/// This component deliberately has no dependency on [MartenCoreService] or
/// [ConnectionRepository]. It is safe to use from a short-lived headless
/// Flutter engine and still preserves the same fail-closed preparation used by
/// foreground connection flows.
final class NativeResumeConfigSynchronizer with InfraLogger {
  NativeResumeConfigSynchronizer({
    required this.profilePathResolver,
    required this.deviceIdentity,
    required this.publisher,
    required this.resolveSelectedTag,
    this.resolveSelectedTagFromConfig,
    this.isProfileCurrent,
    this.readDestinationBypass,
    bool? isAndroid,
  }) : isAndroid = isAndroid ?? Platform.isAndroid;

  final ProfilePathResolver profilePathResolver;
  final Future<DeviceIdentity> deviceIdentity;
  final NativeResumeConfigPublisher publisher;
  final NativeResumeSelectedTagResolver resolveSelectedTag;
  final FutureOr<String?> Function(ProfileEntity profile, List<String> tags, String rawConfig)?
  resolveSelectedTagFromConfig;
  final Future<bool> Function(ProfileEntity? profile)? isProfileCurrent;
  final bool isAndroid;
  final Future<DestinationBypass> Function(DestinationBypass subscription)? readDestinationBypass;

  TaskEither<ConnectionFailure, Unit> synchronize(ProfileEntity? activeProfile, {bool Function()? isCurrent}) {
    if (!isAndroid) return TaskEither.of(unit);
    final remainsCurrent = isCurrent ?? () => true;

    return TaskEither.tryCatch(
      () async {
        if (activeProfile == null) {
          await ProfileMutationCoordinator(profilePathResolver.directory).run(() async {
            if (!remainsCurrent() || (isProfileCurrent != null && !await isProfileCurrent!(null))) return;
            final cleared = await publisher.clear();
            if (!cleared) throw const ConnectionFailure.unexpected('failed to clear native resume config');
          });
          loggy.info('cleared native resume config because there is no active profile');
          return unit;
        }

        final encryptedFile = profilePathResolver.file(activeProfile.id);
        final plaintextFile = profilePathResolver.tempFile('${activeProfile.id}_native_resume_${const Uuid().v4()}');
        String? sourceSnapshot;
        String? selectedSnapshot;
        List<String>? sourceTags;
        ContinuityPreference? preferenceSnapshot;
        late final DestinationBypass subscriptionBypass;
        DestinationBypass? bypassSnapshot;
        Future<bool> currentProfile() async =>
            remainsCurrent() && (isProfileCurrent == null || await isProfileCurrent!(activeProfile));
        Future<DestinationBypass> currentBypass() async =>
            await readDestinationBypass?.call(subscriptionBypass) ?? subscriptionBypass;
        try {
          if (!await encryptedFile.exists()) {
            throw const ConnectionFailure.invalidConfig(missingProfileConfigFailureMessage);
          }
          final identity = await deviceIdentity;
          if (!remainsCurrent()) return unit;
          try {
            await ProfileCrypto.decryptToTemp(encryptedFile, plaintextFile, identity.clientSecret);
          } catch (error) {
            if (!ProfileCrypto.isMissingFileError(error)) rethrow;
            throw const ConnectionFailure.invalidConfig(missingProfileConfigFailureMessage);
          }
          if (!remainsCurrent()) return unit;

          final rawConfig = await plaintextFile.readAsString();
          final (config: coreConfig, :splitTunnel) = ProfileParser.separateMartenSubscriptionMetadata(rawConfig);
          subscriptionBypass = DestinationBypass.fromSubscriptionMetadata(splitTunnel);
          sourceSnapshot = rawConfig;
          final tags = selectableOutboundTagsFromConfig(coreConfig);
          final selectedTag =
              await resolveSelectedTagFromConfig?.call(activeProfile, tags, rawConfig) ??
              resolveSelectedTag(activeProfile, tags);
          sourceTags = tags;
          selectedSnapshot = selectedTag;
          preferenceSnapshot = await ContinuityPreferenceStore(profilePathResolver).read();
          final plan = selectedTag == null
              ? null
              : await SelectedConnectionPlan.resolveCanonical(
                  profileId: activeProfile.id,
                  generation: 0,
                  coreConfig: coreConfig,
                  metadataContent: rawConfig,
                  selectedTag: selectedTag,
                  origin: connectionPlanOrigin(activeProfile),
                  continuityPreference: preferenceSnapshot,
                );
          final preparedConfig = plan?.preparedConfig ?? coreConfig;
          bypassSnapshot = await currentBypass();
          await plaintextFile.writeAsString(
            bypassSnapshot.prepareConfig(
              preparedConfig,
              androidApps: ProfileParser.androidAppRouting(splitTunnel, activeProfile.profileOverride),
            ),
            flush: true,
          );
          if (!remainsCurrent()) return unit;

          Future<void> publish() async {
            final stored = await publisher.store(
              path: plaintextFile.path,
              name: notificationDisplayNameForSelectedOutbound(activeProfile, selectedTag),
            );
            if (!stored) throw const ConnectionFailure.unexpected('failed to store native resume config');
          }

          Future<bool> admit() async {
            if (!await currentProfile()) return false;
            if (!_sameBypass(await currentBypass(), bypassSnapshot!)) return false;
            if (!preferenceSnapshot!.matches(await ContinuityPreferenceStore(profilePathResolver).read())) return false;
            final latestTag =
                await resolveSelectedTagFromConfig?.call(activeProfile, tags, rawConfig) ??
                resolveSelectedTag(activeProfile, tags);
            if (latestTag != selectedSnapshot) return false;
            final latest = await ProfileCrypto.decryptFile(encryptedFile, (await deviceIdentity).clientSecret);
            return remainsCurrent() && latest == sourceSnapshot;
          }

          if (plan != null) {
            await ProtectedRouteIntentStore(
              profilePathResolver,
            ).usePlan(plan, isCurrent: remainsCurrent, admit: admit, operation: publish);
          } else {
            await ProfileMutationCoordinator(profilePathResolver.directory).run(() async {
              if (await admit()) await publish();
            });
          }
          loggy.info('synchronized native resume config for the active profile');
          return unit;
        } catch (error, stackTrace) {
          if (remainsCurrent()) {
            try {
              await ProfileMutationCoordinator(profilePathResolver.directory).run(() async {
                if (!await currentProfile()) return;
                if (preferenceSnapshot != null &&
                    !preferenceSnapshot.matches(await ContinuityPreferenceStore(profilePathResolver).read())) {
                  return;
                }
                if (sourceSnapshot != null && sourceTags != null) {
                  final latestTag =
                      await resolveSelectedTagFromConfig?.call(activeProfile, sourceTags, sourceSnapshot) ??
                      resolveSelectedTag(activeProfile, sourceTags);
                  if (latestTag != selectedSnapshot) return;
                }
                if (sourceSnapshot != null) {
                  if (bypassSnapshot != null && !_sameBypass(await currentBypass(), bypassSnapshot)) return;
                  final latest = await ProfileCrypto.decryptFile(encryptedFile, (await deviceIdentity).clientSecret);
                  if (latest != sourceSnapshot) return;
                }
                final cleared = await publisher.clear();
                if (!cleared) loggy.warning('failed to clear stale native resume config after sync failure');
              });
            } catch (clearError, clearStackTrace) {
              loggy.warning(
                'failed to clear stale native resume config after sync failure',
                clearError,
                clearStackTrace,
              );
            }
          }
          Error.throwWithStackTrace(error, stackTrace);
        } finally {
          if (await plaintextFile.exists()) await plaintextFile.delete();
        }
      },
      (error, stackTrace) {
        if (error is ContinuityUnavailableException) {
          return const ConnectionFailure.invalidConfig(protectedRouteUnavailableFailureMessage);
        }
        return error is ConnectionFailure ? error : ConnectionFailure.unexpected(error, stackTrace);
      },
    );
  }

  static bool _sameBypass(DestinationBypass current, DestinationBypass previous) =>
      listEquals(current.domains, previous.domains) && listEquals(current.ipCidrs, previous.ipCidrs);
}
