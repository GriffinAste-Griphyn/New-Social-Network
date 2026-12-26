import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import MetricKit
import Network
import os
import SwiftUI
import UIKit

/// One decision for speculative network/decoder work. Visible playback and
/// submitted uploads are owned by their controllers and never enter these lanes.
struct MediaWorkBudget: Equatable {
    let players: Int
    let images: Int
    let stacks: Int
    let persistentVideos: Int
    let offlineHLS: Int

    static func resolve(uploading: Bool, connected: Bool, visiblePlayback: Bool,
        buffering: Bool, constrained: Bool, resourceLimited: Bool, throughput: Double?,
        configured: MediaWorkBudget, starting: Bool = false, bufferedAhead: Double = 0) -> MediaWorkBudget {
        guard connected else { return .zero }
        let players = StoryPreheatPolicy.concurrentUploadPlayerLimit(configured: configured.players,
            uploading: uploading, visiblePlayback: visiblePlayback, buffering: buffering,
            constrained: constrained, resourceLimited: resourceLimited, throughput: throughput)
        let suspendDistant = uploading || buffering || resourceLimited || constrained
        let nearest = StoryPreheatPolicy.startupPlayerLimit(configured: configured.players,
            starting: starting, uploading: uploading, constrained: constrained,
            resourceLimited: resourceLimited, throughput: throughput, bufferedAhead: bufferedAhead)
        return MediaWorkBudget(players: max(players, nearest),
            images: uploading || buffering ? 0 : max(0, configured.images),
            stacks: uploading || buffering ? 0 : max(0, configured.stacks),
            persistentVideos: suspendDistant ? 0 : max(0, configured.persistentVideos),
            offlineHLS: suspendDistant ? 0 : max(0, configured.offlineHLS))
    }
    static let zero = MediaWorkBudget(players: 0, images: 0, stacks: 0, persistentVideos: 0, offlineHLS: 0)
}

/// Uploads borrow bandwidth from speculative work, never from visible playback.
@MainActor
final class StoryUploadPriority {
    static let shared = StoryUploadPriority()
    private var tokens = Set<UUID>()
    var isUploading: Bool { !tokens.isEmpty }

    func begin() -> UUID {
        let token = UUID()
        let wasUploading = isUploading
        tokens.insert(token)
        if !wasUploading {
            MediaImageCache.shared.suspendSpeculativePreheats()
            NotificationCenter.default.post(name: NetworkQualityMonitor.playbackBudgetChanged, object: nil)
        }
        return token
    }

    func end(_ token: UUID) {
        guard tokens.remove(token) != nil, !isUploading else { return }
        MediaImageCache.shared.resumeSpeculativePreheats()
        NotificationCenter.default.post(name: NetworkQualityMonitor.playbackBudgetChanged, object: nil)
    }
}

@MainActor
final class NetworkQualityMonitor: ObservableObject {
    static let shared = NetworkQualityMonitor()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "ubeye.network-quality")
    @Published private(set) var isConnected = true
    @Published private(set) var isConstrained = false
    @Published private(set) var isCellular = false
    @Published private(set) var isExpensive = false
    static let playbackBudgetChanged = Notification.Name("ubeye.playbackBudgetChanged")
    private var throughputHistory = PlaybackThroughputHistory()
    private var recoveryHistory = PlaybackRecoveryHistory()
    private enum ActivePlaybackPhase { case starting, playing, buffering }
    private var activePlaybackIdentity: String?
    private var activePlaybackPhase: ActivePlaybackPhase?
    private var startupBufferedAhead: Double = 0
    var allowsNearestStartupPreparation: Bool { activePlaybackPhase == .starting && workBudget.players > 0 }

    func recordStartupBuffer(identity: String, seconds: Double) {
        guard activePlaybackIdentity == identity, activePlaybackPhase == .starting else { return }
        let previous = allowsNearestStartupPreparation
        startupBufferedAhead = seconds.isFinite ? max(0, seconds) : 0
        if previous != allowsNearestStartupPreparation {
            NotificationCenter.default.post(name: Self.playbackBudgetChanged, object: nil)
        }
    }
    var isActivePlaybackBuffering: Bool { activePlaybackPhase == .starting || activePlaybackPhase == .buffering }

    func beginActivePlayback(identity: String, recovering: Bool = false) {
        updateActivePlayback(identity: identity, phase: recovering ? .buffering : .starting)
    }

    func setActivePlayback(identity: String, buffering: Bool) {
        updateActivePlayback(identity: identity, phase: buffering ? .buffering : .playing)
    }

    private func updateActivePlayback(identity: String, phase: ActivePlaybackPhase) {
        let changed = activePlaybackPhase != phase || activePlaybackIdentity != identity
        if activePlaybackIdentity != identity || phase != .starting { startupBufferedAhead = 0 }
        activePlaybackIdentity = identity
        activePlaybackPhase = phase
        if changed { NotificationCenter.default.post(name: Self.playbackBudgetChanged, object: nil) }
    }

    func isStartingPlayback(identity: String) -> Bool {
        activePlaybackIdentity == identity && activePlaybackPhase == .starting
    }

    func isHealthyPlayback(identity: String) -> Bool {
        activePlaybackIdentity == identity && activePlaybackPhase == .playing
    }

    var preservesNearestPreparation: Bool {
        StoryPreheatPolicy.preservesNearestDuringStartup(starting: activePlaybackPhase == .starting,
            connected: isConnected, uploading: StoryUploadPriority.shared.isUploading,
            lowDataMode: isConstrained, resourceLimited: playerPreparationMode != .standard,
            throughput: measuredThroughputBitsPerSecond)
    }

    func clearActivePlayback(identity: String?) {
        guard identity == activePlaybackIdentity else { return }
        activePlaybackIdentity = nil
        activePlaybackPhase = nil
        startupBufferedAhead = 0
        NotificationCenter.default.post(name: Self.playbackBudgetChanged, object: nil)
    }

    var isLimitedPath: Bool {
        isConstrained || isCellular || isExpensive
    }

    var telemetryNetworkClass: String {
        if isConstrained {
            return "constrained"
        }
        if isCellular {
            return "cellular"
        }
        if isExpensive {
            return "expensive"
        }
        return "standard"
    }

    private var shouldLimitPreheating: Bool {
        isLimitedPath ||
            measuredThroughputBitsPerSecond.map { $0 < 2_500_000 } == true ||
            UBEYEResourceMonitor.shared.mode != .standard
    }

    private var shouldLimitStreamingQuality: Bool {
        VisibleVideoQualityPolicy.isRestricted(lowDataMode: isConstrained,
            resourceMode: UBEYEResourceMonitor.shared.mode)
    }

    var workBudget: MediaWorkBudget {
        let config = MediaControlConfig.shared
        return MediaWorkBudget.resolve(uploading: StoryUploadPriority.shared.isUploading,
            connected: isConnected, visiblePlayback: activePlaybackIdentity != nil,
            buffering: isActivePlaybackBuffering, constrained: isConstrained,
            resourceLimited: UBEYEResourceMonitor.shared.mode != .standard,
            throughput: measuredThroughputBitsPerSecond,
            configured: MediaWorkBudget(players: retainedPreparedPlayerLimit,
                images: UBEYEResourceMonitor.shared.mode == .critical ? 0 :
                    config.imagePreheatLimit(isLimited: shouldLimitPreheating),
                stacks: config.stackPreheatLimit(isLimited: shouldLimitPreheating),
                persistentVideos: config.persistentVideoPreheatLimit(isLimited: shouldLimitPreheating),
                offlineHLS: config.offlineHLSPreheatLimit(isLimited: shouldLimitPreheating)),
            starting: activePlaybackPhase == .starting, bufferedAhead: startupBufferedAhead)
    }

    var imagePreheatLimit: Int { workBudget.images }
    var stackPreheatLimit: Int { workBudget.stacks }
    var preparedPlayerLimit: Int { workBudget.players }
    var persistentVideoPreheatLimit: Int { workBudget.persistentVideos }
    var offlineHLSPreheatLimit: Int { workBudget.offlineHLS }

    var playerPreparationMode: UBEYEAdaptiveMode {
        let resources = UBEYEResourceMonitor.shared
        return StoryPreheatPolicy.preparationMode(lowDataMode: isConstrained,
            lowPowerMode: resources.isLowPowerModeEnabled, thermalState: resources.thermalState,
            memoryPressure: resources.hasRecentMemoryPressure, throughput: measuredThroughputBitsPerSecond)
    }

    // Retention is independent of permission to start speculative work.
    var retainedPreparedPlayerLimit: Int {
        let limited = playerPreparationMode != .standard
        let configured = MediaControlConfig.shared.preparedPlayerLimit(isLimited: limited)
        return min(configured, StoryPreheatPolicy.playerLimit(throughput: measuredThroughputBitsPerSecond,
            isLimited: limited, isMetered: isCellular || isExpensive))
    }

    var preparationConcurrencyLimit: Int {
        StoryPreparationAdmissionPolicy.concurrency(admitted: retainedPreparedPlayerLimit,
            throughput: measuredThroughputBitsPerSecond, metered: isCellular || isExpensive,
            uploading: StoryUploadPriority.shared.isUploading,
            resourceLimited: playerPreparationMode != .standard)
    }

    var offlineHLSCacheMaxAssets: Int {
        MediaControlConfig.shared.offlineHLSCacheMaxAssets
    }

    var startupStreamingPeakBitRate: Double {
        let configured = MediaControlConfig.shared.startupStreamingPeakBitRate(isLimited: shouldLimitStreamingQuality)
        guard MediaControlConfig.shared.usesAdaptiveStartup else { return configured }
        return PlaybackThroughputHistory.startupCap(configured: configured, throughput: measuredThroughputBitsPerSecond, recoveringFromStall: playbackRecoveryReserve > 0)
    }

    var startupStreamingMaximumResolution: CGSize {
        let configured = MediaControlConfig.shared.startupStreamingMaximumResolution(isLimited: shouldLimitStreamingQuality)
        return configured
    }

    var preparedStreamingPeakBitRate: Double {
        let configured = MediaControlConfig.shared.preparedStreamingPeakBitRate(isLimited: shouldLimitStreamingQuality)
        return PlaybackThroughputHistory.startupCap(configured: configured, throughput: measuredThroughputBitsPerSecond, recoveringFromStall: playbackRecoveryReserve > 0)
    }

    var preparedStreamingMaximumResolution: CGSize {
        let configured = MediaControlConfig.shared.preparedStreamingMaximumResolution(isLimited: shouldLimitStreamingQuality)
        return configured
    }

    var allowsStreamingHintRelaxation: Bool {
        !shouldLimitStreamingQuality
    }

    var preparedForwardBufferDuration: TimeInterval {
        VisibleVideoQualityPolicy.preparedBufferSeconds(restricted: shouldLimitStreamingQuality)
    }

    var activeForwardBufferDuration: TimeInterval {
        VisibleVideoQualityPolicy.activeBufferSeconds(restricted: shouldLimitStreamingQuality)
    }

    func recordPlaybackObservation(observedBitrate: Double, stalls: Int) {
        let previousLimit = workBudget
        let previousRetention = retainedPreparedPlayerLimit
        let previousConcurrency = preparationConcurrencyLimit
        let previouslyPreservedNearest = preservesNearestPreparation
        throughputHistory.record(bitsPerSecond: observedBitrate, stalls: stalls)
        // Starting playback has a zero admission budget, but a slowdown must
        // still revoke its retained transfer. Concurrency has a separate threshold
        // from retained depth and must adapt without waiting for another swipe.
        if previousLimit != workBudget || previousRetention != retainedPreparedPlayerLimit ||
            previousConcurrency != preparationConcurrencyLimit || previouslyPreservedNearest != preservesNearestPreparation {
            NotificationCenter.default.post(name: Self.playbackBudgetChanged, object: nil)
        }
    }

    func recordConfirmedPlaybackStall(identity: String) {
        guard identity == activePlaybackIdentity else { return }
        recoveryHistory.recordStall()
        setActivePlayback(identity: identity, buffering: true)
    }

    var playbackRecoveryReserve: TimeInterval { recoveryHistory.requiredReserve() }
    var playbackRecoveryCoolingDown: Bool { recoveryHistory.isCoolingDown() }

    var recentPlaybackThroughput: Double? { throughputHistory.recent() }

    var measuredThroughputBitsPerSecond: Double? {
        throughputHistory.recent()
    }

    init(startsMonitoring: Bool = true) {
        guard startsMonitoring else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let changed = self.isCellular != path.usesInterfaceType(.cellular) ||
                    self.isConstrained != path.isConstrained || self.isExpensive != path.isExpensive ||
                    self.isConnected != (path.status == .satisfied)
                if changed {
                    self.throughputHistory.reset()
                    self.recoveryHistory.reset()
                }
                self.isConnected = path.status == .satisfied
                self.isConstrained = path.isConstrained
                self.isCellular = path.usesInterfaceType(.cellular)
                self.isExpensive = path.isExpensive
                if changed { NotificationCenter.default.post(name: Self.playbackBudgetChanged, object: nil) }
            }
        }
        monitor.start(queue: queue)
    }
}
