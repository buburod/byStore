import ByStoreDomain
import Combine
import Dispatch
import Foundation

enum ByStoreIcon: String, CaseIterable, Identifiable, Sendable {
    case primary = "AppIcon"
    case grayscale = "AppIconGrayscale"

    var id: Self { self }
    var alternateName: String? { self == .primary ? nil : rawValue }
    var title: String { self == .primary ? "Original" : "Grayscale" }

    init?(systemName: String?) {
        guard let systemName else { self = .primary; return }
        guard let icon = Self(rawValue: systemName), icon != .primary else { return nil }
        self = icon
    }
}

struct AppearanceIconPort: Sendable {
    let bundledAlternates: [String]
    let supportsChanges: @MainActor @Sendable () -> Bool
    let read: @MainActor @Sendable () -> String?
    let set: @MainActor @Sendable (M01AlternateIconSelection) async throws -> Void
}

enum AppearanceIconOutcome: Hashable, Sendable {
    case idle
    case pending(OperationID)
    case confirmed(OperationID)
    case failed(Failure)
    case needsReadback(Failure)
}

private struct AppearanceSystemClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) }
}

/// The process retains a single request until UIKit has returned and the current icon is read.
/// A dismissed view cannot stop an accepted native request or start a duplicate.
@MainActor
final class AppearanceIconController: ObservableObject {
    private struct Request {
        let id: OperationID
        let original: ByStoreIcon
        let target: ByStoreIcon
        let deadline: MonotonicDeadline
        var dispatched = false
    }

    @Published private(set) var selected: ByStoreIcon?
    @Published private(set) var outcome: AppearanceIconOutcome = .idle
    @Published private(set) var supportsChanges = false
    private let port: AppearanceIconPort
    private let clock: any MonotonicClock
    private let wait: @Sendable (UInt64) async throws -> Void
    private var request: Request?
    private var unresolved: Request?
    private var timer: Task<Void, Never>?

    init(port: AppearanceIconPort, clock: (any MonotonicClock)? = nil,
         wait: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        self.port = port
        self.clock = clock ?? AppearanceSystemClock()
        self.wait = wait
        readCurrent()
    }

    var choices: [ByStoreIcon] {
        ByStoreIcon.allCases.filter { $0 == .primary || port.bundledAlternates.contains($0.rawValue) }
    }

    var canChange: Bool {
        guard request == nil, supportsChanges, selected != nil else { return false }
        if case .needsReadback = outcome { return false }
        return true
    }

    var canReconcile: Bool { request == nil && unresolved != nil }

    func refresh() {
        guard request == nil else { return }
        readCurrent()
    }

    @discardableResult
    func select(_ icon: ByStoreIcon, isCurrent: @escaping @MainActor @Sendable () -> Bool) throws -> OperationID? {
        guard !Task.isCancelled else { throw iconFailure(.cancelled) }
        guard isCurrent() else { throw iconFailure(.staleGeneration) }
        refresh()
        guard canChange, let selected, choices.contains(icon) else {
            throw iconFailure(.unavailable)
        }
        if selected == icon { return nil }
        let selection = try M01Settings.alternateIconSelection(name: icon.alternateName,
            bundledAlternateIconNames: port.bundledAlternates)
        let duration: UInt64 = 30_000_000_000
        let id = OperationID(UUID())
        let deadline = try MonotonicDeadline.after(nanoseconds: duration, using: clock)
        request = Request(id: id, original: selected, target: icon, deadline: deadline)
        outcome = .pending(id)
        Task { await submit(selection, id: id, isCurrent: isCurrent) }
        return id
    }

    func cancelBeforeDispatch(_ id: OperationID) {
        guard request?.id == id, request?.dispatched == false else { return }
        request = nil
        outcome = .failed(iconFailure(.cancelled, operation: id))
    }

    /// Performs only a fresh system read. A timeout cannot settle an in-flight UIKit call.
    func reconcile(_ id: OperationID) throws {
        guard request == nil, let uncertain = unresolved, uncertain.id == id,
              case .needsReadback(let failure) = outcome, failure.operationID == id else {
            throw iconFailure(.unavailable, operation: id)
        }
        readCurrent()
        if selected == uncertain.target {
            outcome = .confirmed(id)
        } else if selected == uncertain.original {
            outcome = .failed(iconFailure(.backendFailure, operation: id, phase: .observing))
        } else {
            throw failure
        }
        unresolved = nil
    }

    private func submit(_ selection: M01AlternateIconSelection, id: OperationID,
                        isCurrent: @MainActor @Sendable () -> Bool) async {
        guard let current = request, current.id == id else { return }
        let now = clock.now()
        guard !current.deadline.isExpired(at: now), isCurrent(), port.supportsChanges(),
              ByStoreIcon(systemName: port.read()) == current.original else {
            request = nil
            readCurrent()
            let code: FailureCode = current.deadline.isExpired(at: now) ? .deadlineExceeded : .staleGeneration
            outcome = .failed(iconFailure(code, operation: id))
            return
        }
        let remaining = current.deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
        timer = Task {
            do { try await wait(remaining) } catch { return }
            guard !Task.isCancelled, request?.id == id else { return }
            outcome = .needsReadback(iconFailure(.deadlineExceeded, operation: id, phase: .observing,
                                                        certainty: .unknown))
        }
        request?.dispatched = true
        let acknowledged: Bool
        do {
            try await port.set(selection)
            acknowledged = true
        } catch {
            acknowledged = false
        }
        guard request?.id == id else { return }
        timer?.cancel()
        timer = nil
        request = nil
        readCurrent()
        if acknowledged, selected == current.target {
            outcome = .confirmed(id)
        } else if !acknowledged, selected == current.original {
            outcome = .failed(iconFailure(.backendFailure, operation: id, phase: .observing))
        } else {
            unresolved = current
            outcome = .needsReadback(iconFailure(.unknownOutcome, operation: id, phase: .observing,
                                                        certainty: .unknown))
        }
    }

    private func readCurrent() {
        supportsChanges = port.supportsChanges()
        selected = ByStoreIcon(systemName: port.read()).flatMap { choices.contains($0) ? $0 : nil }
    }
}

private func iconFailure(
    _ code: FailureCode, operation: OperationID? = nil, phase: FailurePhase = .validating,
    certainty: EffectCertainty = .unavailable
) -> Failure {
    let needsReadback = certainty == .unknown
    return Failure(classification: FailureClassification(domain: code == .cancelled ? .cancellation : .system,
        code: code, phase: phase, retry: needsReadback ? .afterReconciliation : .userAction,
        effectCertainty: certainty, recoveryAction: needsReadback ? .reconcileEffect : .none), operationID: operation)
}

#if os(iOS)
import SwiftUI
import UIKit

@MainActor
extension AppearanceIconPort {
    static func application(bundle: Bundle = .main) -> Self {
        Self(bundledAlternates: registeredAlternates(in: bundle),
             supportsChanges: { UIApplication.shared.supportsAlternateIcons },
             read: { UIApplication.shared.alternateIconName },
             set: { selection in try await UIApplication.shared.setAlternateIconName(selection.name) })
    }

    static func registeredAlternates(in bundle: Bundle) -> [String] {
        let family = UIDevice.current.userInterfaceIdiom == .pad ? "CFBundleIcons~ipad" : "CFBundleIcons"
        let icons = (bundle.object(forInfoDictionaryKey: family) ?? bundle.object(forInfoDictionaryKey: "CFBundleIcons"))
            as? [String: Any]
        guard let alternates = icons?["CFBundleAlternateIcons"] as? [String: [String: Any]],
              alternates.count <= M01AlternateIconSelection.maximumBundledIconCount else { return [] }
        return alternates.keys.sorted()
    }

    static func preview(_ icon: ByStoreIcon, in bundle: Bundle = .main) -> UIImage? {
        if icon == .grayscale {
            // The alternate's app-icon rendition is compiled for the OS. The app target
            // also bundles the same source file so UIKit can load it as a preview.
            guard registeredAlternates(in: bundle).contains(icon.rawValue),
                  let url = bundle.url(forResource: "byStore-grayscale-1024", withExtension: "png") else { return nil }
            return UIImage(contentsOfFile: url.path)
        }
        let family = UIDevice.current.userInterfaceIdiom == .pad ? "CFBundleIcons~ipad" : "CFBundleIcons"
        let icons = (bundle.object(forInfoDictionaryKey: family) ?? bundle.object(forInfoDictionaryKey: "CFBundleIcons"))
            as? [String: Any]
        let record = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        let files = record?["CFBundleIconFiles"] as? [String] ?? []
        return files.reversed().lazy.compactMap { UIImage(named: $0, in: bundle, compatibleWith: nil) }.first
    }
}

@MainActor
struct AlternateAppIconPicker: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var icons: AppearanceIconController
    let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    @State private var iconAttempt: OperationID?
    @State private var iconError: String?

    var body: some View {
        Section("App Icon") {
            ForEach(icons.choices) { icon in
                Button { selectIcon(icon) } label: {
                    HStack(spacing: 12) {
                        if let image = AppearanceIconPort.preview(icon) {
                            Image(uiImage: image).resizable().scaledToFit()
                                .frame(width: 40, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 9))
                                .accessibilityHidden(true)
                        }
                        Text(icon.title).foregroundStyle(.primary)
                        Spacer()
                        if icons.selected == icon {
                            Image(systemName: "checkmark").foregroundStyle(.primary)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityAddTraits(icons.selected == icon ? .isSelected : [])
                }
                .disabled(!icons.canChange || icons.selected == icon)
                .accessibilityIdentifier("appearance-icon-\(icon.rawValue)")
            }
            if let iconError {
                Text(iconError).foregroundStyle(.secondary)
            }
            switch icons.outcome {
            case .idle, .confirmed:
                if !icons.supportsChanges || icons.selected == nil {
                    Text("Icon changes are unavailable on this device or build.").foregroundStyle(.secondary)
                }
            case .pending:
                ProgressView("Changing app icon")
            case .failed(let failure):
                Text(message(for: failure)).foregroundStyle(.secondary)
            case .needsReadback(let failure):
                Text("The icon change is awaiting a system readback.").foregroundStyle(.secondary)
                if let operation = failure.operationID {
                    Button("Check Current Icon") {
                        do { try icons.reconcile(operation); iconError = nil }
                        catch { iconError = message(for: error) }
                    }
                    .disabled(!icons.canReconcile)
                }
            }
        }
        .onAppear { icons.refresh() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { icons.refresh() }
        }
        .onDisappear {
            if let iconAttempt { icons.cancelBeforeDispatch(iconAttempt) }
        }
    }

    private func selectIcon(_ icon: ByStoreIcon) {
        guard let active = scene() else { return }
        iconError = nil
        do { iconAttempt = try icons.select(icon, isCurrent: { scene() == active }) }
        catch { iconError = message(for: error) }
    }

    private func message(for error: any Error) -> String {
        switch (error as? Failure)?.code {
        case .cancelled: "The icon change was cancelled."
        case .staleGeneration: "The active scene or icon changed. Check the current selection."
        case .deadlineExceeded, .unknownOutcome, .partialEffect: "Check the current icon before trying again."
        default: "The app icon could not be changed."
        }
    }
}
#endif
