import ApplicationServices
import SwiftUI

@main
struct LumaLinkApp: App {
    @StateObject private var session = Session(persist: true)
    var body: some Scene {
        Window("LumaLink", id: "main") {
            Dashboard(s: session)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) {
                    _ in session.stop()
                }
        }.windowResizability(.contentSize)
            .commands { CommandGroup(after: .windowArrangement) { ShowWindow() } }
        MenuBarExtra("LumaLink", systemImage: session.active ? "display.2" : "display") {
            Text(session.status)
            if session.active {
                Text(session.detail)
                if !session.timing.isEmpty { Text(session.timing) }
            }
            if session.receiving {
                Toggle("Play sender audio", isOn: Binding(get: { session.sound }, set: session.receiveAudio))
            }
            ShowWindow()
            if session.active { Button("Disconnect") { session.stop() } }
            Divider()
            Button("Quit LumaLink") {
                session.stop()
                NSApp.terminate(nil)
            }
        }
    }
}
struct ShowWindow: View {
    @Environment(\.openWindow) var open
    var body: some View {
        Button("Show LumaLink") {
            open(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        .keyboardShortcut("1")
    }
}
struct Dashboard: View {
    @ObservedObject var s: Session
    @State private var options = false
    @State private var reveal = false
    private let mint = Color(red: 0.39, green: 0.94, blue: 0.82)
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                Image(systemName: "display.2").font(.system(size: 31, weight: .medium)).foregroundColor(mint)
                Text("LumaLink").font(.system(size: 26, weight: .bold, design: .rounded))
                Spacer()
                Button {
                    options = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .controlSize(.large).help("Connection settings").disabled(s.active)
            }
            Picker("", selection: Binding(get: { s.receiving }, set: s.setRole)) {
                Text("Send desktop").tag(false)
                Text("Use as display").tag(true)
            }.pickerStyle(.segmented).labelsHidden().controlSize(.large).disabled(s.active)
            if s.active {
                Spacer()
                VStack(spacing: 14) {
                    HStack(spacing: 7) {
                        Image(systemName: s.receiving ? "desktopcomputer" : "rectangle.connected.to.line.below")
                            .foregroundColor(mint)
                        Text(s.status).font(.title3.bold()).lineLimit(2)
                    }
                    VStack(spacing: 9) {
                        Text(s.detail).font(.headline).monospacedDigit()
                        if !s.timing.isEmpty {
                            Text(s.timing).monospacedDigit().font(.callout).foregroundStyle(.secondary)
                            Text("Video delay includes the return trip. Panel refresh adds time. Audio out estimates the receiver’s playback delay.")
                                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }
                    }.padding(14).frame(maxWidth: .infinity)
                        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
                    audioControls
                    if !s.pairingNotice.isEmpty { Text(s.pairingNotice).font(.callout).foregroundStyle(.secondary) }
                    if !s.audioStatus.isEmpty {
                        Text(s.audioStatus).font(.callout).foregroundColor(.orange).lineLimit(2)
                    }
                    if !s.receiving, s.brightness != nil {
                        Slider(
                            value: Binding(get: { s.brightness ?? 0.5 }, set: s.changeBrightness), in: 0.05...1
                        ) { Text("Brightness") }.frame(width: 300)
                    }
                    if !s.receiving {
                        Button("Arrange displays…") {
                            NSWorkspace.shared.open(
                                URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!)
                        }
                    }
                    Button("Disconnect", role: .destructive) { s.stop() }.controlSize(.large)
                }.frame(maxWidth: .infinity)
                Spacer()
            } else {
                if s.receiving { receiver } else { sender }
                Spacer(minLength: 0)
                if !s.pairingNotice.isEmpty { Text(s.pairingNotice).font(.callout).foregroundStyle(.secondary) }
                Divider()
                HStack {
                    Circle().fill(s.active || s.receiving ? mint : Color.secondary).frame(width: 7, height: 7)
                    Text(s.status).font(.callout).lineLimit(3).textSelection(.enabled)
                }
            }
        }
        .padding(26).frame(width: 550, height: 620)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.085, green: 0.135, blue: 0.17), Color(red: 0.059, green: 0.071, blue: 0.1),
                ], startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .preferredColorScheme(.dark).tint(mint)
        .sheet(isPresented: $options) { settings }
    }
    @ViewBuilder private var audioControls: some View {
        if s.receiving {
            Toggle("Play sender audio on this Mac", isOn: Binding(get: { s.sound }, set: s.receiveAudio))
        } else {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Picker("Send audio", selection: Binding(get: { s.audioChoice }, set: s.chooseAudio)) {
                        Text("Off").tag(":off")
                        Text("All Mac audio").tag(":all")
                        if let id = s.audioSourceID, !s.audioSources.contains(where: { $0.id == id }) {
                            Text("\(id) · unavailable").tag(id)
                        }
                        if !s.audioSources.isEmpty { Divider() }
                        ForEach(s.audioSources) { source in
                            Text(source.name).tag(source.id)
                        }
                    }
                    Button {
                        Task { await s.refreshAudioSources() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }.help("Refresh running apps")
                }
                if s.sound {
                    Text("This Mac still plays locally. Enable playback on the receiver.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.task { await s.refreshAudioSources() }
        }
    }
    private var receiver: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair this Mac").font(.title2.bold())
            Text(
                "Enter this private code on the sending Mac. Anyone with the code on your network can present here."
            ).foregroundStyle(.secondary)
            HStack {
                Text(reveal ? s.secret : "••••• ••••• ••••• •••••").font(.system(size: 18, design: .monospaced))
                    .textSelection(.enabled)
                Spacer()
                Button(reveal ? "Hide" : "Show") { reveal.toggle() }
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(s.secret, forType: .string)
                }
                Button {
                    s.rotate()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }.help("Generate a new code")
            }.padding(14).background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
            audioControls
            Text("Available displays").font(.headline)
            ScrollView {
                ForEach(s.screens, id: \.number) { screen in
                    HStack {
                        Image(systemName: "desktopcomputer").foregroundColor(mint)
                        Text(screen.localizedName)
                        Spacer()
                        Text("\(screen.pixels.width) × \(screen.pixels.height)")
                        if let port = s.ports[screen.number] {
                            Text("Port \(String(port))").foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 4)
                }
            }
            Text("Manual host · \(ProcessInfo.processInfo.hostName)   /   Esc ends a session").font(.callout)
                .foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
    private var sender: some View {
        VStack(alignment: .leading, spacing: 13) {
            Picker("Desktop", selection: $s.source) {
                Text("Extend desktop").tag(UInt32(0))
                ForEach(s.screens, id: \.number) { screen in
                    Text("Mirror · \(screen.localizedName)").tag(screen.number)
                }
            }.controlSize(.large)
            audioControls
            SecureField("Private code from the receiving Mac", text: $s.code).controlSize(.large)
            HStack {
                Toggle("Remember this display", isOn: $s.rememberPairing)
                    .toggleStyle(.checkbox)
                Spacer()
                if s.savedDisplay != nil {
                    Button("Forget pairing") { s.forgetSavedDisplay() }
                }
            }.font(.callout)
            Text("Nearby displays").font(.headline)
            if s.peers.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "dot.radiowaves.left.and.right").font(.title).foregroundColor(mint)
                    Text("Looking for displays…").bold()
                    Text("Open LumaLink on the other Mac and choose Use as display.").foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 148).background(
                    .white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
            } else {
                ScrollView {
                    ForEach(s.peers) { peer in
                        HStack {
                            Image(systemName: peer.wired ? "cable.connector" : "display")
                            VStack(alignment: .leading, spacing: 3) {
                                Text(peer.displayName).lineLimit(1)
                                if s.isSaved(peer) {
                                    Text("Paired").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("Connect") { s.connect(peer) }.controlSize(.large)
                        }.padding(10).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    }
                }.frame(height: 148)
            }
            HStack {
                TextField("Manual address · host:port", text: $s.manual)
                Button("Connect") { s.connect(nil) }.disabled(s.manual.isEmpty)
            }.controlSize(.large)
            Text(
                "\(s.maximum == 5120 ? "Up to 5K" : String(s.maximum)+" px")   /   \(s.fps) Hz target   /   \(s.lossless ? "Lossless" : "HEVC")   /   \(s.wiredOnly ? "Wired only" : "Automatic route")"
            ).foregroundStyle(.secondary)
        }
    }
    private var settings: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Connection settings").font(.title2.bold())
            if !s.receiving {
                Picker("Maximum width", selection: $s.maximum) {
                    Text("5K · finest detail").tag(5120)
                    Text("4K · smoother motion").tag(3840)
                    Text("2560 pixels").tag(2560)
                    Text("1920 pixels").tag(1920)
                }
                Picker("Refresh target", selection: $s.fps) {
                    Text("60 Hz").tag(60)
                    Text("30 Hz").tag(30)
                }
                Toggle("Lossless BGRA · fast Thunderbolt links only", isOn: $s.lossless)
                if !s.lossless {
                    Picker("HEVC target bitrate", selection: $s.ceiling) {
                        ForEach([20, 40, 80, 120, 180, 250, 400], id: \.self) { Text("\($0) Mb/s").tag($0) }
                    }
                }
                Toggle("Require a wired network", isOn: $s.wiredOnly)
                Text(
                    "Use a Thunderbolt Bridge or Ethernet address to choose a specific route. For Wi-Fi try 40 Mb/s at 1920 pixels."
                ).foregroundStyle(.secondary)
            }
            Toggle("Hold the display for 60 seconds during interruptions", isOn: $s.autoRetry)
            Toggle(
                s.receiving
                    ? "Forward keyboard and mouse to the sender" : "Allow the receiver to control this Mac",
                isOn: $s.control
            )
            .onChange(of: s.control) { enabled in
                if enabled && !s.receiving {
                    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(opts)
                }
            }
            Text(
                "Input requires both Macs to opt in and Accessibility on the sender. Use only with a trusted Mac."
            ).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Done") { options = false }.keyboardShortcut(.defaultAction)
            }
        }.padding(25).frame(width: 440)
    }
}
