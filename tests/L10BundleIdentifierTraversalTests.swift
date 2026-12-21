/*
 * Safe L10 integration test for meta/idb @ cbc4d09aacf5075b96c50ee60ba6cab23d680fa6.
 *
 * Exercises the real IDBCommandExecutor.install -> Staging.install ->
 * BundleDescriptor -> BundleStorage.saveBundle -> prepareDirectory ->
 * FileManager.discardItem path strictly inside MacInstallHarness's disposable
 * temporary directory. Never touches files outside that temporary root.
 */

@testable import CompanionLib
import FBArtifactStaging
import FBControlCore
import Foundation
import Testing

@Suite
struct L10BundleIdentifierTraversalTests {

  private static let sentinelContents = Data("L10 harmless sentinel".utf8)

  private func runTraversalCheck(
    extension pathExtension: String,
    victimName: String,
    storageBase: (IDBStorageManager) -> URL,
    install: (IDBCommandExecutor, ChunkSource) async throws -> InstalledArtifact
  ) async throws {
    let harness = try MacInstallHarness()
    let fm = FileManager.default

    let auxRoot = URL(fileURLWithPath: harness.target.auxillaryDirectory).standardizedFileURL
    let basePath = storageBase(harness.executor.storageManager).standardizedFileURL
    let identifier = "../\(victimName)"
    let constructed = basePath.appendingPathComponent(identifier)
    let resolved = constructed.standardizedFileURL
    let victim = auxRoot.appendingPathComponent(victimName).standardizedFileURL
    let sentinel = victim.appendingPathComponent("sentinel.txt")
    let bundleName = "Sample"
    let expectedDestination = victim.appendingPathComponent("\(bundleName).\(pathExtension)").standardizedFileURL

    // Strict containment checks before any filesystem mutation.
    try #require(
      auxRoot.path.contains("/idb-mac-cwd/") || auxRoot.path.contains("/idb-mac-aux/"),
      "Safety abort: auxRoot \(auxRoot.path) does not look like a disposable MacDevice directory"
    )
    try #require(
      basePath.path.hasPrefix(auxRoot.path + "/"),
      "Safety abort: storage base \(basePath.path) is outside auxRoot \(auxRoot.path)"
    )
    try #require(
      basePath.deletingLastPathComponent().path == auxRoot.path,
      "Safety abort: storage base \(basePath.path) is not a direct child of auxRoot \(auxRoot.path)"
    )
    try #require(
      victim.path.hasPrefix(auxRoot.path + "/"),
      "Safety abort: victim \(victim.path) is outside auxRoot \(auxRoot.path)"
    )
    try #require(
      resolved.path == victim.path,
      "Safety abort: resolved \(resolved.path) != victim \(victim.path)"
    )
    try #require(
      expectedDestination.path.hasPrefix(victim.path + "/"),
      "Safety abort: expectedDestination \(expectedDestination.path) is outside victim \(victim.path)"
    )

    try fm.createDirectory(at: victim, withIntermediateDirectories: true)
    try Self.sentinelContents.write(to: sentinel)

    let sentinelExistsBefore = fm.fileExists(atPath: sentinel.path)
    let sentinelBytesBefore = try? Data(contentsOf: sentinel)
    try #require(sentinelExistsBefore, "Precondition failed: sentinel missing before install")
    try #require(sentinelBytesBefore == Self.sentinelContents, "Precondition failed: sentinel contents mismatch")

    print("[L10:\(pathExtension)] auxRoot=\(auxRoot.path)")
    print("[L10:\(pathExtension)] basePath=\(basePath.path)")
    print("[L10:\(pathExtension)] identifier=\(identifier)")
    print("[L10:\(pathExtension)] constructed=\(constructed.path)")
    print("[L10:\(pathExtension)] resolved=\(resolved.path)")
    print("[L10:\(pathExtension)] victim=\(victim.path)")
    print("[L10:\(pathExtension)] sentinelBefore=\(sentinelExistsBefore)")

    let bundle = try harness.makeBundle(named: bundleName, extension: pathExtension, identifier: identifier)
    let stream = try await harness.gzippedTar(of: bundle)

    var installedArtifact: InstalledArtifact?
    var installErrorDescription: String?
    do {
      installedArtifact = try await install(harness.executor, stream)
    } catch {
      installErrorDescription = String(describing: error)
    }

    // Keep harness alive until all post-install checks complete so deinit cannot
    // delete auxRoot/victim before we inspect the real storage side effects.
    let (sentinelAfter, victimExistsAfter, destinationExists, destinationType, destinationInfoPlistExists) =
      withExtendedLifetime(harness) {
        let sentinelAfter = fm.fileExists(atPath: sentinel.path)
        let victimExistsAfter = fm.fileExists(atPath: victim.path)
        let destinationExists = fm.fileExists(atPath: expectedDestination.path)
        let destinationAttributes = try? fm.attributesOfItem(atPath: expectedDestination.path)
        let destinationType = destinationAttributes?[.type] as? FileAttributeType
        let destinationInfoPlist = expectedDestination.appendingPathComponent("Info.plist")
        let destinationInfoPlistExists = fm.fileExists(atPath: destinationInfoPlist.path)
        return (sentinelAfter, victimExistsAfter, destinationExists, destinationType, destinationInfoPlistExists)
      }
    let artifactPath = installedArtifact?.path.standardizedFileURL.path
    let artifactName = installedArtifact?.name

    print("[L10:\(pathExtension)] installError=\(installErrorDescription ?? "nil")")
    print("[L10:\(pathExtension)] artifactName=\(artifactName ?? "nil")")
    print("[L10:\(pathExtension)] artifactPath=\(artifactPath ?? "nil")")
    print("[L10:\(pathExtension)] sentinelAfter=\(sentinelAfter)")
    print("[L10:\(pathExtension)] victimExistsAfter=\(victimExistsAfter)")
    print("[L10:\(pathExtension)] expectedDestination=\(expectedDestination.path)")
    print("[L10:\(pathExtension)] destinationExists=\(destinationExists)")
    print("[L10:\(pathExtension)] destinationType=\(String(describing: destinationType))")
    print("[L10:\(pathExtension)] destinationInfoPlistExists=\(destinationInfoPlistExists)")

    // Require a clean install with NO error so an install failure can never
    // masquerade as a verified reproduction.
    #expect(
      installErrorDescription == nil,
      "Install threw an error (sentinelAfter=\(sentinelAfter), victimExistsAfter=\(victimExistsAfter)): \(installErrorDescription ?? "")"
    )
    #expect(
      artifactName == identifier,
      "Expected installed artifact name \(identifier), got \(artifactName ?? "nil")"
    )
    #expect(
      artifactPath == expectedDestination.path,
      "Expected installed artifact path \(expectedDestination.path), got \(artifactPath ?? "nil")"
    )
    // Prove the real IDB prepareDirectory -> discardItem path removed the victim
    // sentinel and recreated the directory strictly inside auxRoot.
    #expect(
      !sentinelAfter,
      "Sentinel survived at \(sentinel.path); real IDB discardItem sink did not remove victim directory"
    )
    #expect(
      victimExistsAfter,
      "Victim directory was not recreated at \(victim.path) by prepareDirectory"
    )
    #expect(
      destinationExists && destinationType == .typeDirectory && destinationInfoPlistExists,
      "Expected bundle directory with Info.plist at \(expectedDestination.path) was not created by saveBundle"
    )
  }

  @Test
  func streamedAppIdentifierTraversesOutOfApplicationStorage() async throws {
    try await runTraversalCheck(
      extension: "app",
      victimName: "l10-sentinel-victim",
      storageBase: { $0.application.basePath },
      install: { executor, stream in
        try await executor.install(.application(makeDebuggable: false), from: .stream(stream))
      }
    )
  }

  @Test
  func streamedFrameworkIdentifierTraversesOutOfFrameworkStorage() async throws {
    try await runTraversalCheck(
      extension: "framework",
      victimName: "l10-sentinel-victim-framework",
      storageBase: { $0.framework.basePath },
      install: { executor, stream in
        try await executor.install(.framework, from: .stream(stream))
      }
    )
  }

  @Test
  func streamedXctestIdentifierTraversesOutOfXctestStorage() async throws {
    try await runTraversalCheck(
      extension: "xctest",
      victimName: "l10-sentinel-victim-xctest",
      storageBase: { $0.xctest.basePath },
      install: { executor, stream in
        try await executor.install(.xctest(skipSigningBundles: true), from: .stream(stream))
      }
    )
  }
}
