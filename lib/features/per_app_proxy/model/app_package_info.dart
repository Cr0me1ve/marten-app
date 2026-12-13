class AppPackageInfo {
  const AppPackageInfo({
    required this.packageName,
    required this.name,
    required this.isSystemApp,
    required this.hasLauncher,
  });

  final String packageName;
  final String name;
  final bool isSystemApp;
  final bool hasLauncher;

  bool isVisible({required bool showAll}) => showAll || (!isSystemApp && hasLauncher);
}
