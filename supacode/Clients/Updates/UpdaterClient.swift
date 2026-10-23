import ComposableArchitecture
import Sparkle
import SupacodeSettingsShared

nonisolated struct UpdaterClient: Sendable {
  var configure: @MainActor @Sendable (_ checks: Bool, _ downloads: Bool, _ checkInBackground: Bool) -> Void
  var setUpdateChannel: @MainActor @Sendable (UpdateChannel) -> Void
  var checkForUpdates: @MainActor @Sendable () -> Void
}

@MainActor
class SparkleUpdateDelegate: NSObject, SPUUpdaterDelegate {
  var updateChannel: UpdateChannel = .stable

  nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
    MainActor.assumeIsolated {
      switch updateChannel {
      case .stable:
        []
      case .tip:
        ["tip"]
      }
    }
  }
}

/// Sparkle's controller is main-actor only, so it starts on first use rather than on key resolution.
@MainActor
private enum SparkleUpdater {
  static let delegate = SparkleUpdateDelegate()
  static let controller = SPUStandardUpdaterController(
    startingUpdater: true,
    updaterDelegate: delegate,
    userDriverDelegate: nil
  )
  static var updater: SPUUpdater { controller.updater }
}

nonisolated extension UpdaterClient: DependencyKey {
  static let liveValue = UpdaterClient(
    configure: { checks, downloads, checkInBackground in
      let updater = SparkleUpdater.updater
      updater.automaticallyChecksForUpdates = checks
      updater.automaticallyDownloadsUpdates = downloads
      if checkInBackground, checks {
        updater.checkForUpdatesInBackground()
      }
    },
    setUpdateChannel: { channel in
      let updater = SparkleUpdater.updater
      SparkleUpdater.delegate.updateChannel = channel
      updater.updateCheckInterval = channel == .tip ? 43200 : 259200
      if updater.automaticallyChecksForUpdates {
        updater.checkForUpdatesInBackground()
      }
    },
    checkForUpdates: {
      SparkleUpdater.updater.checkForUpdates()
    }
  )

  static let testValue = UpdaterClient(
    configure: { _, _, _ in },
    setUpdateChannel: { _ in },
    checkForUpdates: {}
  )
}

nonisolated extension DependencyValues {
  var updaterClient: UpdaterClient {
    get { self[UpdaterClient.self] }
    set { self[UpdaterClient.self] = newValue }
  }
}
