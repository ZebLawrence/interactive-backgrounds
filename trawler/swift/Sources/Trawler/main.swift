import AppKit

// Developer check: compile every shader and stop (the Metal source is only compiled at launch).
if CommandLine.arguments.contains("--compile-shaders") {
    _ = GPU.shared
    print("shaders ok")
    exit(0)
}

// Developer check: the web version's own tests against the Swift ports, and the sea on the GPU
// against the sea the hull rides.
if CommandLine.arguments.contains("--selftest") {
    exit(SelfTest.run() ? 0 : 1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
// Menu-bar only: no Dock icon, no app switcher entry.
app.setActivationPolicy(.accessory)
app.run()
