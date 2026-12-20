import AppIntents

/// Lets Camera Control, the Action button and Shortcuts open Auri.
///
/// iOS only offers the app for Camera Control if this type exists in both the app and the Lock Screen extension, so
/// `Sources/LockCapture` links to this file. iOS finds it through `Metadata.appintents`, which Apple's tools can only
/// generate on macOS: after renaming the type or changing its texts, update `scripts/package_ipa.py` too.
/// `public` because the optimiser deletes internal types that no code refers to; see also `keep()` in Package.swift.
@available(iOS 18.0, *)
public struct OpenCameraIntent: CameraCaptureIntent {
    public static let title: LocalizedStringResource = "Open Auri Camera"
    public static let description = IntentDescription("Opens the Auri camera.")

    public init() {}

    /// iOS brings the app to the front by itself.
    @MainActor
    public func perform() async throws -> some IntentResult { .result() }
}
