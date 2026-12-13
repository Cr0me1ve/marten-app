import 'dart:io';

import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:marten/core/app_info/app_info_provider.dart';
import 'package:marten/utils/utils.dart';
import 'package:path/path.dart' as p;
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'auto_start_notifier.g.dart';

@Riverpod(keepAlive: true)
class AutoStartNotifier extends _$AutoStartNotifier with InfraLogger {
  @override
  Future<bool> build() async {
    if (!PlatformUtils.isDesktop) return false;
    final appInfo = ref.watch(appInfoProvider).requireValue;
    launchAtStartup.setup(appName: appInfo.name, appPath: Platform.resolvedExecutable, packageName: 'Marten');
    if (Platform.isWindows && await _windowsStartup('legacy')) {
      await _windowsStartup('enable');
    }
    return _isEnabled();
  }

  Future<void> enable() => _setEnabled(true);

  Future<void> disable() => _setEnabled(false);

  Future<void> _setEnabled(bool enabled) async {
    if (state.isLoading) return;
    state = const AsyncLoading();
    try {
      if (Platform.isWindows) {
        await _windowsStartup(enabled ? 'enable' : 'disable');
      } else if (Platform.isLinux) {
        await _setLinuxStartup(enabled);
      } else if (enabled) {
        await launchAtStartup.enable();
      } else {
        await launchAtStartup.disable();
      }
      final actual = await _isEnabled();
      if (actual != enabled) throw StateError('login startup setting did not take effect');
      state = AsyncData(actual);
    } catch (error, stackTrace) {
      state = AsyncError(error, stackTrace);
    }
  }

  Future<bool> _isEnabled() {
    if (Platform.isWindows) return _windowsStartup('query');
    if (Platform.isLinux) return _linuxStartupEnabled();
    return launchAtStartup.isEnabled();
  }

  Future<bool> _linuxStartupEnabled() async {
    final file = _linuxStartupFile;
    if (!await file.exists()) return false;
    final lines = await file.readAsLines();
    return !lines.contains('Hidden=true') && !lines.contains('X-GNOME-Autostart-enabled=false');
  }

  File get _linuxStartupFile {
    final configured = Platform.environment['XDG_CONFIG_HOME'];
    final home = Platform.environment['HOME'];
    if ((configured == null || !p.isAbsolute(configured)) && (home == null || !p.isAbsolute(home))) {
      throw StateError('desktop configuration directory unavailable');
    }
    final directory = configured != null && p.isAbsolute(configured) ? configured : p.join(home!, '.config');
    return File(p.join(directory, 'autostart', 'Marten.desktop'));
  }

  Future<void> _setLinuxStartup(bool enabled) async {
    final file = _linuxStartupFile;
    if (!enabled) {
      if (await file.exists()) await file.delete();
      return;
    }
    final executable = Platform.environment['APPIMAGE'] ?? Platform.resolvedExecutable;
    final escaped = executable
        .replaceAllMapped(RegExp(r'[\\"$`%]'), (match) {
          final char = match[0]!;
          return char == '%' ? '%%' : '\\$char';
        })
        .replaceAll(r'\', r'\\')
        .replaceAll('\n', r'\n')
        .replaceAll('\r', r'\r');
    await file.parent.create(recursive: true);
    final staging = File('${file.path}.$pid.tmp');
    try {
      await staging.writeAsString(
        '[Desktop Entry]\nType=Application\nName=Marten\nExec="$escaped"\nTerminal=false\n',
        flush: true,
      );
      await staging.rename(file.path);
    } finally {
      if (await staging.exists()) await staging.delete();
    }
  }

  Future<bool> _windowsStartup(String operation) async {
    final root = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final result = await Process.run(
      p.join(root, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe'),
      ['-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-Command', _startupTaskScript],
      environment: {'MARTEN_LOGIN_OPERATION': operation, 'MARTEN_LOGIN_EXECUTABLE': Platform.resolvedExecutable},
    );
    if (result.exitCode != 0) throw StateError('Windows login task operation failed');
    return (result.stdout as String).trim() == 'enabled';
  }
}

const _startupTaskScript = r'''
$ErrorActionPreference = 'Stop'
$user = [System.Security.Principal.WindowsIdentity]::GetCurrent()
$name = 'Marten Login ' + $user.User.Value
$exe = $env:MARTEN_LOGIN_EXECUTABLE
$tasks = @(Get-ScheduledTask -TaskPath '\' | Where-Object TaskName -eq $name)
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$approvedKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'
$configured = (Get-ItemProperty -LiteralPath $runKey -Name Marten -ErrorAction SilentlyContinue).Marten
$legacyRun = $configured -and $configured.Trim('"') -eq $exe
$approved = (Get-ItemProperty -LiteralPath $approvedKey -Name Marten -ErrorAction SilentlyContinue).Marten
$startup = [Environment]::GetFolderPath('Startup')
$shortcut = if ($startup) { Join-Path $startup 'Marten.lnk' }
$legacyLink = $false
if ($shortcut -and (Test-Path -LiteralPath $shortcut)) {
  $shell = New-Object -ComObject WScript.Shell
  $legacyLink = $shell.CreateShortcut($shortcut).TargetPath -eq $exe
}
function Remove-LegacyMartenStartup {
  if ($legacyRun) { Remove-ItemProperty -LiteralPath $runKey -Name Marten }
  if ($legacyLink) { Remove-Item -LiteralPath $shortcut }
}
switch ($env:MARTEN_LOGIN_OPERATION) {
  'enable' {
    # The elevated app uses an interactive task at this user's highest run level.
    $action = New-ScheduledTaskAction -Execute $exe -WorkingDirectory (Split-Path -LiteralPath $exe)
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user.Name
    $principal = New-ScheduledTaskPrincipal -UserId $user.Name -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero)
    Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    Remove-LegacyMartenStartup
  }
  'disable' {
    if ($tasks.Count -gt 0) { $tasks | Unregister-ScheduledTask -Confirm:$false }
    Remove-LegacyMartenStartup
  }
  'legacy' {
    if ($tasks.Count -eq 0 -and ($legacyLink -or ($legacyRun -and (!$approved -or ($approved[0] % 2 -eq 0))))) {
      'enabled'
    }
  }
  'query' {
    if ($tasks.Count -eq 1 -and $tasks[0].State -ne 'Disabled' -and
        $tasks[0].Actions.Count -eq 1 -and $tasks[0].Actions[0].Execute -eq $env:MARTEN_LOGIN_EXECUTABLE) {
      'enabled'
    }
  }
}
''';
