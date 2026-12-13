import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:marten/core/preferences/preferences_provider.dart';
import 'package:marten/features/routing/model/destination_bypass.dart';
import 'package:marten/features/settings/data/config_option_repository.dart';
import 'package:marten/singbox/model/singbox_config_option.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late SharedPreferences preferences;
  late ConfigOptionRepository repository;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await SharedPreferences.getInstance();
    container = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWith((_) => Future.value(preferences))],
    );
    await container.read(sharedPreferencesProvider.future);
    repository = ConfigOptionRepository(
      preferences: preferences,
      getConfigOptions: () => container.read(ConfigOptions.singboxConfigOptions),
    );
  });

  tearDown(() => container.dispose());

  test('missing, non-object, and malformed overrides return the current base options', () {
    final base = _baseOptions(repository);

    for (final override in <String?>[null, '', 'no JSON object here', '[]', 'true', '{not-json']) {
      final result = repository.fullOptionsOverrided(override).getOrElse((failure) => fail('$override: $failure'));
      expect(result.toJson(), base.toJson(), reason: 'override=$override');
    }
  });

  test('unknown or invalid top-level fields do not discard a valid sibling override', () {
    final base = _baseOptions(repository);
    final result = repository
        .fullOptionsOverrided('{"future-option":true,"mtu":"not-a-number","block-ads":true}')
        .getOrElse((failure) => fail('valid sibling should be retained: $failure'));

    expect(result.blockAds, isTrue);
    expect(result.mtu, base.mtu);
    expect(result.toJson().keys, base.toJson().keys);
  });

  test('nested override fields are applied independently and invalid siblings keep their base value', () {
    final base = _baseOptions(repository);
    final result = repository
        .fullOptionsOverrided(
          '{"tls-tricks":{"future-leaf":true,"enable-fragment":true,'
          '"fragment-size":"10-20","fragment-sleep":"not-a-range"},"block-ads":true}',
        )
        .getOrElse((failure) => fail('nested invalid leaves must be isolated: $failure'));

    expect(result.blockAds, isTrue);
    expect(result.tlsTricks.enableFragment, isTrue);
    expect(result.tlsTricks.fragmentSize.format(), '10-20');
    expect(result.tlsTricks.fragmentSleep.format(), base.tlsTricks.fragmentSleep.format());
  });

  test('destination bypass preferences are normalized, persisted, and attached to core options', () async {
    await container.read(ConfigOptions.bypassDomains.notifier).update([' Example.COM. ', '*.Sub.Example.com']);
    await container.read(ConfigOptions.bypassIpCidrs.notifier).update(['192.0.2.129/24', '2001:DB8::1/64']);

    final options = container.read(ConfigOptions.singboxConfigOptions);

    expect(options.bypassDomains, ['example.com', '*.sub.example.com']);
    expect(options.bypassIpCidrs, ['192.0.2.0/24', '2001:db8::/64']);
    expect(preferences.getString('bypass-domains'), 'example.com;*.sub.example.com');
    expect(preferences.getString('bypass-ip-cidrs'), '192.0.2.0/24;2001:db8::/64');
    expect(ConfigOptions.privatePreferencesKeys, containsAll(['bypass-domains', 'bypass-ip-cidrs']));
  });

  test('an override with the wrong nested shape cannot replace valid base options', () {
    final base = _baseOptions(repository);
    final result = repository
        .fullOptionsOverrided('{"tls-tricks":"invalid-shape","block-ads":true}')
        .getOrElse((failure) => fail('invalid nested shape must be ignored: $failure'));

    expect(result.blockAds, isTrue);
    expect(result.tlsTricks.toJson(), base.tlsTricks.toJson());
  });

  test('profile destination bypass arrays add to local options and filter invalid entries', () {
    final base = _baseOptions(
      repository,
    ).copyWith(bypassDomains: const ['local.example'], bypassIpCidrs: const ['192.0.2.0/24']);
    final repositoryWithLocalBypass = ConfigOptionRepository(preferences: preferences, getConfigOptions: () => base);

    final result = repositoryWithLocalBypass
        .fullOptionsOverrided(
          '{"bypass-domains":["SUB.Example.","local.example","https://bad.example"],'
          '"bypass-ip-cidrs":["2001:db8::1/64","192.0.2.128/24","host.example:443"],"block-ads":true}',
        )
        .getOrElse((failure) => fail('valid destination entries should be retained: $failure'));

    expect(result.bypassDomains, ['local.example', 'sub.example']);
    expect(result.bypassIpCidrs, ['192.0.2.0/24', '2001:db8::/64']);
    expect(result.blockAds, isTrue);
  });

  test('headless destination snapshot merges reloaded local preferences with locked subscription metadata', () async {
    await preferences.setString('bypass-domains', 'local.example;Shared.example;https://bad.example');
    await preferences.setString('bypass-ip-cidrs', '192.0.2.129/24;2001:db8::1/64;host.example:443');
    const subscription = '''
      {"split_tunnel":{"bypass_domains":["SHARED.EXAMPLE.","locked.example"],"bypass_subnets":["192.0.2.0/24","198.51.100.7"]}}
    ''';
    final subscriptionBypass = DestinationBypass.fromSubscriptionContent(subscription);

    final bypass = await repository.readDestinationBypass(subscriptionBypass);

    expect(bypass.domains, ['local.example', 'shared.example', 'locked.example']);
    expect(bypass.ipCidrs, ['192.0.2.0/24', '2001:db8::/64', '198.51.100.7']);

    await preferences.setString('bypass-domains', 'new-local.example');
    final reloaded = await repository.readDestinationBypass(subscriptionBypass);
    expect(reloaded.domains, ['new-local.example', 'shared.example', 'locked.example']);
    expect(reloaded.ipCidrs, bypass.ipCidrs, reason: 'changing local domains must not replace subscription IP entries');
  });

  test('a failure to build the base options remains an Either failure', () {
    final failingRepository = ConfigOptionRepository(
      preferences: preferences,
      getConfigOptions: () => throw StateError('base options unavailable'),
    );

    expect(failingRepository.fullOptions().isLeft(), isTrue);
    expect(failingRepository.fullOptionsOverrided('{"block-ads":true}').isLeft(), isTrue);
  });
}

SingboxConfigOption _baseOptions(ConfigOptionRepository repository) =>
    repository.fullOptions().getOrElse((failure) => fail('base options failed: $failure'));
