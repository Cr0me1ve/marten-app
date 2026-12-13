import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:marten/core/logger/logger.dart';
import 'package:marten/core/preferences/general_preferences.dart';
import 'package:marten/core/preferences/privacy_consent.dart';
import 'package:marten/core/router/adaptive_layout/my_adaptive_layout.dart';
import 'package:marten/core/router/bottom_sheets/bottom_sheets_notifier.dart';
import 'package:marten/core/router/go_router/helper/active_breakpoint_notifier.dart';
import 'package:marten/core/router/go_router/helper/custom_transition.dart';
import 'package:marten/core/router/go_router/refresh_listenable.dart';
import 'package:marten/features/about/widget/about_page.dart';
import 'package:marten/features/connection/notifier/connection_notifier.dart';
import 'package:marten/features/home/widget/home_page.dart';
import 'package:marten/features/intro/widget/intro_page.dart';
import 'package:marten/features/log/overview/logs_page.dart';
import 'package:marten/features/per_app_proxy/overview/per_app_proxy_page.dart';
import 'package:marten/features/per_app_proxy/overview/subscription_bypass_page.dart';
import 'package:marten/features/per_app_proxy/overview/windows_app_bypass_page.dart';
import 'package:marten/features/profile/details/profile_details_page.dart';
import 'package:marten/features/profile/notifier/active_profile_notifier.dart';
import 'package:marten/features/profile/overview/profiles_page.dart';
import 'package:marten/features/proxy/overview/proxies_overview_page.dart';
import 'package:marten/features/routing/overview/destination_bypass_page.dart';
import 'package:marten/features/settings/overview/sections/dns_options_page.dart';
import 'package:marten/features/settings/overview/sections/general_page.dart';
import 'package:marten/features/settings/overview/sections/inbound_options_page.dart';
import 'package:marten/features/settings/overview/sections/route_options_page.dart';
import 'package:marten/features/settings/overview/sections/tls_tricks_page.dart';
import 'package:marten/features/settings/overview/settings_page.dart';
import 'package:marten/utils/utils.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'routing_config_notifier.g.dart';

// each branch in go router has its own focus scope
final branchesScope = <String, FocusScopeNode>{
  'home': FocusScopeNode(),
  'profiles': FocusScopeNode(),
  'settings': FocusScopeNode(),
  'logs': FocusScopeNode(),
  'about': FocusScopeNode(),
};

// when the routing config is not yet initialized, this config is used
final loadingConfig = RoutingConfig(
  routes: <RouteBase>[GoRoute(name: 'home', path: '/home', builder: (context, state) => const Material())],
);

String getNameOfBranch(bool isMobileBreakpoint, bool showProfilesAction, int index) => isMobileBreakpoint
    ? ['home', 'settings'][index]
    : ['home', if (showProfilesAction) 'profiles', 'settings', 'logs', 'about'][index];

int getIndexOfBranch(bool isMobileBreakpoint, bool showProfilesAction, String name) => isMobileBreakpoint
    ? ['home', 'settings'].indexOf(name)
    : ['home', if (showProfilesAction) 'profiles', 'settings', 'logs', 'about'].indexOf(name);

@Riverpod(keepAlive: true)
class RoutingConfigNotifier extends _$RoutingConfigNotifier {
  @override
  RoutingConfig build() {
    final isMobileBreakpoint = ref.watch(isMobileBreakpointProvider);
    final bool showProfilesAction;
    if (isMobileBreakpoint == true) {
      showProfilesAction = false;
    } else {
      showProfilesAction = ref.watch(hasAnyProfileProvider).value ?? false;
    }
    if (isMobileBreakpoint == null) return loadingConfig;
    return RoutingConfig(
      redirect: (context, state) {
        final introCompleted =
            ref.read(Preferences.introCompleted) && ref.read(Preferences.privacyDisclosure) == privacyDisclosureVersion;
        final isIntro = state.matchedLocation == '/intro';
        // fix path-parameters for deep link
        String? url;
        var connectFromNotification = _isNotificationConnectLink(state.uri);
        if (!connectFromNotification && newUrlFromAppLink.isNotEmpty) {
          final appLink = newUrlFromAppLink;
          newUrlFromAppLink = '';
          final appLinkUri = Uri.tryParse(appLink);
          if (_isNotificationConnectLink(appLinkUri)) {
            connectFromNotification = true;
          } else {
            url = appLink;
          }
        }

        if (connectFromNotification) {
          if (introCompleted) {
            WidgetsBinding.instance.addPostFrameCallback((_) async {
              try {
                await ref.read(Preferences.startedByUser.notifier).update(true);
                final connectionNotifier = ref.read(connectionNotifierProvider.notifier);
                if (PlatformUtils.isIOS) {
                  // A cold notification/deep-link can arrive before the iOS
                  // foreground core publishes its first authoritative status.
                  // Retain that one-shot intent until mayConnect can observe
                  // Disconnected instead of silently dropping it in loading.
                  await ref.read(connectionNotifierProvider.future);
                }
                await connectionNotifier.mayConnect();
              } catch (error, stackTrace) {
                Logger.app.warning("error handling notification connect link", error, stackTrace);
              }
            });
            return state.matchedLocation == '/home' ? null : '/home';
          }
          return '/intro';
        }

        if (url == null && LinkParser.protocols.contains(state.uri.scheme)) {
          url = state.uri.toString();
        } else if (url == null && newUrlFromAppLink.isNotEmpty) {
          url = newUrlFromAppLink;
          newUrlFromAppLink = '';
        } else if (state.uri.queryParameters['url'] != null) {
          url = state.uri.scheme.toLowerCase() == 'marten' && state.uri.queryParameters['push'] != null
              ? state.uri.toString()
              : state.uri.queryParameters['url'];
        }

        if (!introCompleted) {
          return url != null ? '/intro?url=$url' : '/intro';
        } else if (isIntro) {
          if (url != null) {
            _showAddProfileAfterFrame(url);
          }
          return '/home';
        } else if (url != null) {
          _showAddProfileAfterFrame(url);
          return '/home';
        }
        return null;
      },
      routes: <RouteBase>[
        StatefulShellRoute.indexedStack(
          builder: (_, _, navigationShell) => MyAdaptiveLayout(
            navigationShell: navigationShell,
            isMobileBreakpoint: isMobileBreakpoint,
            showProfilesAction: showProfilesAction,
          ),
          branches: <StatefulShellBranch>[
            StatefulShellBranch(
              routes: <GoRoute>[
                GoRoute(
                  name: 'home',
                  path: '/home',
                  builder: (_, _) => FocusScope(node: branchesScope['home'], child: const HomePage()),
                  routes: <GoRoute>[
                    GoRoute(
                      name: 'proxies',
                      path: '/proxies',
                      pageBuilder: (_, state) =>
                          customTransition(TransitionType.fade, state.pageKey, const ProxiesOverviewPage()),
                    ),
                    if (isMobileBreakpoint)
                      GoRoute(
                        name: 'profileDetails',
                        path: '/profile-details/:id',
                        pageBuilder: (_, state) => customTransition(
                          TransitionType.fade,
                          state.pageKey,
                          ProfileDetailsPage(id: state.pathParameters['id']!),
                        ),
                      ),
                  ],
                ),
              ],
            ),
            if (showProfilesAction)
              StatefulShellBranch(
                routes: <GoRoute>[
                  GoRoute(
                    name: 'profiles',
                    path: '/profiles',
                    builder: (_, _) => FocusScope(node: branchesScope['profiles'], child: const ProfilesPage()),
                    routes: <GoRoute>[
                      GoRoute(
                        name: 'profileDetails',
                        path: '/profiles/:id',
                        pageBuilder: (_, state) => customTransition(
                          TransitionType.fade,
                          state.pageKey,
                          ProfileDetailsPage(id: state.pathParameters['id']!),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            StatefulShellBranch(
              routes: <GoRoute>[
                GoRoute(
                  name: 'settings',
                  path: '/settings',
                  builder: (_, _) => FocusScope(node: branchesScope['settings'], child: const SettingsPage()),
                  routes: <GoRoute>[
                    GoRoute(
                      name: 'general',
                      path: '/general',
                      pageBuilder: (_, state) =>
                          customTransition(TransitionType.slide, state.pageKey, const GeneralPage()),
                    ),
                    GoRoute(
                      name: 'routeOptions',
                      path: '/route-options',
                      pageBuilder: (_, state) =>
                          customTransition(TransitionType.slide, state.pageKey, const RouteOptionsPage()),
                      routes: <GoRoute>[
                        if (PlatformUtils.isWindows)
                          GoRoute(
                            name: 'windowsAppBypass',
                            path: '/windows-app-bypass',
                            pageBuilder: (_, state) =>
                                customTransition(TransitionType.slide, state.pageKey, const WindowsAppBypassPage()),
                          ),
                        GoRoute(
                          name: 'destinationBypass',
                          path: '/destination-bypass',
                          pageBuilder: (_, state) =>
                              customTransition(TransitionType.slide, state.pageKey, const DestinationBypassPage()),
                        ),
                        GoRoute(
                          name: 'perAppProxy',
                          path: '/per-app-proxy',
                          pageBuilder: (_, state) =>
                              customTransition(TransitionType.slide, state.pageKey, const PerAppProxyPage()),
                          routes: <GoRoute>[
                            GoRoute(
                              name: 'subscriptionBypass',
                              path: '/subscription-bypass',
                              pageBuilder: (_, state) =>
                                  customTransition(TransitionType.slide, state.pageKey, const SubscriptionBypassPage()),
                            ),
                          ],
                        ),
                      ],
                    ),
                    GoRoute(
                      name: 'dnsOptions',
                      path: '/dns-options',
                      pageBuilder: (_, state) =>
                          customTransition(TransitionType.slide, state.pageKey, const DnsOptionsPage()),
                    ),
                    GoRoute(
                      name: 'inboundOptions',
                      path: '/inbound-options',
                      pageBuilder: (_, state) =>
                          customTransition(TransitionType.slide, state.pageKey, const InboundOptionsPage()),
                    ),
                    GoRoute(
                      name: 'tlsTricks',
                      path: '/tls-tricks',
                      pageBuilder: (_, state) =>
                          customTransition(TransitionType.slide, state.pageKey, const TlsTricksPage()),
                    ),
                    if (isMobileBreakpoint) ...[
                      GoRoute(
                        name: 'logs',
                        path: '/logs',
                        pageBuilder: (_, state) =>
                            customTransition(TransitionType.slide, state.pageKey, const LogsPage()),
                      ),
                      GoRoute(
                        name: 'about',
                        path: '/about',
                        pageBuilder: (_, state) =>
                            customTransition(TransitionType.slide, state.pageKey, const AboutPage()),
                      ),
                    ],
                  ],
                ),
              ],
            ),
            if (!isMobileBreakpoint) ...[
              StatefulShellBranch(
                routes: <GoRoute>[
                  GoRoute(
                    name: 'logs',
                    path: '/logs',
                    builder: (_, _) => FocusScope(node: branchesScope['logs'], child: const LogsPage()),
                  ),
                ],
              ),
              StatefulShellBranch(
                routes: <GoRoute>[
                  GoRoute(
                    name: 'about',
                    path: '/about',
                    builder: (_, _) => FocusScope(node: branchesScope['about'], child: const AboutPage()),
                  ),
                ],
              ),
            ],
          ],
        ),
        GoRoute(name: 'intro', path: '/intro', builder: (_, _) => const IntroPage()),
      ],
    );
  }

  void _showAddProfileAfterFrame(String url) {
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await ref.read(bottomSheetsNotifierProvider.notifier).showAddProfile(url: url);
      } catch (error, stackTrace) {
        Logger.app.warning("error handling profile import link", error, stackTrace);
      }
    });
  }
}

bool _isNotificationConnectLink(Uri? uri) {
  return uri != null && uri.scheme == 'marten' && uri.host == 'connect';
}
