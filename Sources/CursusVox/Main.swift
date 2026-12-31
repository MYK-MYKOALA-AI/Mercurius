import AppKit

@main enum CursusVoxMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        if CommandLine.arguments.contains("--verify-pill-presentation") {
            app.setActivationPolicy(.accessory)
            Task { let result = await NativeDiagnostics.verifyPillPresentation(); fflush(stdout); exit(result) }
            app.run(); return
        }
        if CommandLine.arguments.contains("--verify-permissions") {
            app.setActivationPolicy(.prohibited)
            NativeDiagnostics.verifyPermissions(); fflush(stdout); exit(0)
        }
        if let index = CommandLine.arguments.firstIndex(of: "--verify-live-preview"), index + 1 < CommandLine.arguments.count {
            app.setActivationPolicy(.prohibited)
            Task { let result = await NativeDiagnostics.verifyLivePreview(CommandLine.arguments[index + 1]); fflush(stdout); exit(result) }
            app.run(); return
        }
        // Self-test hooks post real key events and move files, so only debug builds have them.
        #if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--self-test-keys"), index + 1 < CommandLine.arguments.count {
            app.setActivationPolicy(.prohibited)
            let letter = CommandLine.arguments[index + 1]
            let report = index + 2 < CommandLine.arguments.count ? CommandLine.arguments[index + 2] : nil
            Task { await CaptureSelfTest.pressChord(letter, report: report); exit(0) }
            app.run(); return
        }
        // Test hook for remote checks over SSH: counts only, never page text.
        if let index = CommandLine.arguments.firstIndex(of: "--self-test-capture"), index + 1 < CommandLine.arguments.count {
            app.setActivationPolicy(.prohibited)
            let out = CommandLine.arguments[index + 1]
            let extra = Array(CommandLine.arguments.dropFirst(index + 2))
            Task { await CaptureSelfTest.run(writingTo: out, also: extra); exit(0) }
            app.run(); return
        }
        #endif
        if CommandLine.arguments.contains("--verify-capture") {
            app.setActivationPolicy(.prohibited)
            Task {
                let result = await NativeDiagnostics.verifyCapture()
                fflush(stdout)
                exit(result)
            }
            app.run()
            return
        }
        if let block = LaunchBlock.current {
            let blocked = BlockedLaunch(block)
            app.delegate = blocked
            withExtendedLifetime(blocked) { app.run() }
            return
        }
        let delegate = Application()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
