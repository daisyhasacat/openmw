import Foundation

// Run inside OpenMW's application wrapper, which sets up the crash catcher and buffers log output until
// Launcher.start opens launcher.log, as for the other OpenMW executables.
let status = lc_run(CommandLine.argc, CommandLine.unsafeArgv) { _, _ in
    // launcher.cfg keeps the window's frame, as for the Qt launcher. The system's window restoration, whose state
    // the game shares through the bundle identifier, could otherwise keep the window from opening.
    UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
    LauncherApp.main()
    return 0
}
exit(status)
