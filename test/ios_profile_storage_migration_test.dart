import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iOS migration moves only eligible cache files and preserves durable generations', () async {
    final source = '${Directory.current.path}/ios/Shared/FilePath.swift';
    final harnessRoot = await Directory.systemTemp.createTemp('marten-ios-profile-migration-');
    addTearDown(() async {
      if (await harnessRoot.exists()) await harnessRoot.delete(recursive: true);
    });

    final harness = File('${harnessRoot.path}/main.swift');
    final executable = '${harnessRoot.path}/migration-test';
    await harness.writeAsString(r'''
import Foundation

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError(message) }
}

func requireBytes(_ file: URL, _ expected: Data, _ message: String) throws {
    let actual = try Data(contentsOf: file)
    require(actual == expected, message)
}

let shared = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let manager = FileManager.default
let legacyConfigs = shared.appendingPathComponent("Library/Caches/Working/configs", isDirectory: true)
let durableRoot = shared.appendingPathComponent("Library/Application Support/Marten", isDirectory: true)
let durableConfigs = durableRoot.appendingPathComponent("configs", isDirectory: true)
try manager.createDirectory(at: legacyConfigs, withIntermediateDirectories: true)

let movableID = "11111111-1111-4111-8111-111111111111"
let conflictID = "22222222-2222-4222-8222-222222222222"
let nonProfileName = "legacy-not-a-profile.json"
let movableBytes = Data([0, 255, 17, 42, 128, 9])
let staleBytes = Data([3, 3, 3])
let durableBytes = Data([8, 0, 8, 0, 8])
let scratchBytes = Data("scratch plaintext".utf8)

let movableSource = legacyConfigs.appendingPathComponent("\(movableID).json")
let conflictSource = legacyConfigs.appendingPathComponent("\(conflictID).json")
let scratchSource = legacyConfigs.appendingPathComponent("\(movableID).tmp.json")
let unrelatedSource = legacyConfigs.appendingPathComponent(nonProfileName)
let directorySource = legacyConfigs.appendingPathComponent("33333333-3333-4333-8333-333333333333.json", isDirectory: true)
try movableBytes.write(to: movableSource)
try staleBytes.write(to: conflictSource)
try scratchBytes.write(to: scratchSource)
try Data("unrelated".utf8).write(to: unrelatedSource)
try manager.createDirectory(at: directorySource, withIntermediateDirectories: true)
try manager.createDirectory(at: durableConfigs, withIntermediateDirectories: true)
try durableBytes.write(to: durableConfigs.appendingPathComponent("\(conflictID).json"))

let firstRoot = try FilePath.prepareProfileStorage(in: shared)
require(firstRoot.standardizedFileURL == durableRoot.standardizedFileURL, "the returned canonical root must be durable")
try requireBytes(durableConfigs.appendingPathComponent("\(movableID).json"), movableBytes,
                 "migration must preserve the exact encrypted bytes")
try requireBytes(durableConfigs.appendingPathComponent("\(conflictID).json"), durableBytes,
                 "migration must not overwrite a newer canonical generation")
require(!manager.fileExists(atPath: movableSource.path), "a successful migration must move the eligible source")
try requireBytes(conflictSource, staleBytes, "a conflicting legacy source must remain available")
try requireBytes(scratchSource, scratchBytes, "temporary plaintext scratch must not be migrated")
try requireBytes(unrelatedSource, Data("unrelated".utf8), "non-profile JSON must remain in the cache")
require(manager.fileExists(atPath: directorySource.path), "a directory with a profile-shaped name must be skipped")
require(!manager.fileExists(atPath: durableConfigs.appendingPathComponent("\(movableID).tmp.json").path),
        "temporary files must not enter durable profile storage")

// Repeated startup is idempotent and never replaces the durable generation.
let secondRoot = try FilePath.prepareProfileStorage(in: shared)
require(secondRoot.standardizedFileURL == firstRoot.standardizedFileURL, "repeated startup must return the same root")
try requireBytes(durableConfigs.appendingPathComponent("\(movableID).json"), movableBytes,
                 "repeated migration must retain the moved profile")
try requireBytes(durableConfigs.appendingPathComponent("\(conflictID).json"), durableBytes,
                 "repeated migration must retain the canonical winner")

// Cache purging must not remove the durable profiles.
try manager.removeItem(at: shared.appendingPathComponent("Library/Caches", isDirectory: true))
try requireBytes(durableConfigs.appendingPathComponent("\(movableID).json"), movableBytes,
                 "the moved profile must survive cache removal")
try requireBytes(durableConfigs.appendingPathComponent("\(conflictID).json"), durableBytes,
                 "the existing canonical profile must survive cache removal")
''');

    final compile = await Process.run('swiftc', [source, harness.path, '-o', executable]);
    expect(compile.exitCode, 0, reason: '${compile.stderr}\n${compile.stdout}');

    final sharedContainer = await Directory.systemTemp.createTemp('marten-ios-shared-container-');
    addTearDown(() async {
      if (await sharedContainer.exists()) await sharedContainer.delete(recursive: true);
    });
    final result = await Process.run(executable, [sharedContainer.path]);
    expect(result.exitCode, 0, reason: '${result.stderr}\n${result.stdout}');
  }, skip: !Platform.isMacOS);
}
