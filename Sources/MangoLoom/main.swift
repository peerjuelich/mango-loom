import AppKit

// Hidden test hook: --export-test <screen.mov> <camera.mov> <out.mov>
let _args = CommandLine.arguments
if let i = _args.firstIndex(of: "--export-test"), _args.count >= i + 4 {
    let screen = URL(fileURLWithPath: _args[i + 1])
    let camera = URL(fileURLWithPath: _args[i + 2])
    let out = URL(fileURLWithPath: _args[i + 3])
    let sem = DispatchSemaphore(value: 0)
    var failure: Error?
    let kf = [
        Keyframe(t: 0, layout: BubbleLayout(centerX: 0.18, centerY: 0.80, diameter: 0.20, cornerRatio: 0.5, mirrored: true)),
        Keyframe(t: 8, layout: BubbleLayout(centerX: 0.85, centerY: 0.30, diameter: 0.20, cornerRatio: 0.5, mirrored: true)),
    ]
    Task {
        do { try await PiPExporter.export(screen: screen, camera: camera, keyframes: kf, to: out) }
        catch { failure = error }
        sem.signal()
    }
    sem.wait()
    if let failure {
        FileHandle.standardError.write("export error: \(failure)\n".data(using: .utf8)!)
        exit(1)
    }
    print("export ok: \(out.path)")
    exit(0)
}

@MainActor
private func runApp() {
    let app = NSApplication.shared
    // A normal app: Dock icon + a real main window. (AppDelegate also adds a
    // menu-bar status item for quick start/stop, and the recording overlays —
    // camera bubble, control pill — still float over every Space while recording.)
    app.setActivationPolicy(.regular)

    let delegate = AppDelegate()
    app.delegate = delegate

    // Minimal main menu so ⌘Q / ⌘W / clipboard shortcuts behave.
    let mainMenu = NSMenu()

    let appMenuItem = NSMenuItem()
    mainMenu.addItem(appMenuItem)
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "About Mango Loom",
                    action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "Hide Mango Loom",
                    action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "Quit Mango Loom",
                    action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appMenuItem.submenu = appMenu

    let fileMenuItem = NSMenuItem()
    mainMenu.addItem(fileMenuItem)
    let fileMenu = NSMenu(title: "File")
    fileMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    fileMenuItem.submenu = fileMenu

    let editMenuItem = NSMenuItem()
    mainMenu.addItem(editMenuItem)
    let editMenu = NSMenu(title: "Edit")
    editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    editMenuItem.submenu = editMenu

    let windowMenuItem = NSMenuItem()
    mainMenu.addItem(windowMenuItem)
    let windowMenu = NSMenu(title: "Window")
    windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
    windowMenuItem.submenu = windowMenu
    app.windowsMenu = windowMenu

    app.mainMenu = mainMenu
    app.run()
}

MainActor.assumeIsolated {
    runApp()
}
