// NKScan — a tiny front end for the `nkscan` CLI (Coolscan IV, 35mm only).
// Build: ./build.sh   → produces NKScan.app

import SwiftUI
import AppKit
import ImageIO

let nkscanPath = "/usr/local/bin/nkscan"

enum Film: String, CaseIterable, Identifiable {
    case negative, positive, kodachrome, mono
    var id: String { rawValue }
    var label: String {
        switch self {
        case .negative: return "Color neg"
        case .positive: return "Slide"
        case .kodachrome: return "Kodachrome"
        case .mono: return "B&W neg"
        }
    }
}

// MARK: - Scan runner

final class ScanRunner: ObservableObject {
    @Published var previews: [Int: NSImage] = [:]   // frame number → thumbnail (current strip)
    @Published var savedNames: [Int: String] = [:]  // frame number → final filename (current strip)
    @Published var status = "Ready"
    @Published var log: [String] = []
    @Published var running = false
    @Published var scanner = "Not checked"
    @Published var detecting = false
    @Published var stepLabel = ""                   // e.g. "frame 3" from nkscan's progress bar
    @Published var stepProgress: Double? = nil      // 0...1, nil when nkscan shows no bar
    @Published var strip = 0

    private var proc: Process?
    private var readSource: DispatchSourceRead?
    private var timer: Timer?
    private var rollDir: URL?
    private var tmpPrefix = ""
    private var nextIndex = 1
    private var totalSaved = 0
    private var cancelled = false
    private var generation = 0                       // bumps per strip; stale previews are dropped
    private var sizes: [String: UInt64] = [:]
    private var loading = Set<Int>()
    private var written = Set<Int>()                 // frames nkscan has logged as written
    private var finalPaths: [Int: URL] = [:]
    private var lineBuffer = ""

    func start(dest: URL, roll: String, frames: [Int], batch: Bool, film: Film,
               ir: Bool, clean: Bool, eject: Bool, lockAE: Bool, lockWB: Bool) {
        let fm = FileManager.default
        let dir = dest.appendingPathComponent(roll, isDirectory: true)
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        catch { status = "Can't create folder: \(error.localizedDescription)"; return }

        rollDir = dir
        tmpPrefix = ".nkscan-\(Int(Date().timeIntervalSince1970))"
        nextIndex = Self.nextFreeIndex(in: dir)
        log = []; totalSaved = 0; strip = 0
        cancelled = false; lineBuffer = ""
        resetStrip()

        var args = ["scan", "--format", "135", "--film", film.rawValue,
                    "--basename", dir.appendingPathComponent(tmpPrefix).path]
        // Naming frames makes nkscan stop after one holder; leaving them out makes it batch.
        if !batch { args += ["--frames", frames.map(String.init).joined(separator: ",")] }
        if ir { args.append("--ir") }
        if clean { args.append("--clean") }
        if !eject { args.append("--no-eject") }
        if lockAE { args.append("--lock-ae") }
        if lockWB { args.append("--lock-wb") }

        // Run nkscan on a pseudo-terminal so it draws its progress bars.
        var master: Int32 = 0, slave: Int32 = 0
        var ws = winsize(ws_row: 50, ws_col: 200, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &ws) == 0 else {
            status = "Couldn't open a pseudo-terminal"; return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: nkscanPath)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["NO_COLOR"] = "1"
        env["TERM"] = "xterm"
        p.environment = env
        let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        p.standardOutput = slaveHandle
        p.standardError = slaveHandle
        p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.finish(code: proc.terminationStatus) }
        }

        appendLog("$ nkscan " + args.joined(separator: " "))
        do { try p.run() } catch {
            close(master); close(slave)
            status = "Failed to launch nkscan: \(error.localizedDescription)"; return
        }
        close(slave)   // child keeps its copy; master sees EOF when nkscan exits

        let src = DispatchSource.makeReadSource(fileDescriptor: master, queue: .global(qos: .utility))
        src.setEventHandler { [weak self] in
            var buf = [UInt8](repeating: 0, count: 16384)
            let n = read(master, &buf, buf.count)
            if n <= 0 { src.cancel(); return }
            let text = String(decoding: buf[0..<n], as: UTF8.self)
            DispatchQueue.main.async { self?.ingest(text) }
        }
        src.setCancelHandler { close(master) }
        src.resume()
        readSource = src

        proc = p
        running = true
        status = "Scanning into \(dir.path) starting at \(Self.name(nextIndex))"
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.poll(final: false)
        }
    }

    private func resetStrip() {
        generation += 1
        previews = [:]; savedNames = [:]; finalPaths = [:]
        sizes = [:]; loading = []; written = []
        stepLabel = ""; stepProgress = nil
    }

    /// Runs `nkscan list` and shows what it finds.
    func detect() {
        guard !detecting else { return }
        detecting = true
        scanner = "Looking…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (code, out) = Self.run(["list"], timeout: 15)
            let found = out.split(separator: "\n")
                .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ") }
                .filter { !$0.isEmpty && !$0.hasPrefix("Attached scanners") }
            let result = code == nil ? "nkscan list timed out"
                : found.isEmpty ? "No scanner found" : found.joined(separator: ", ")
            DispatchQueue.main.async {
                self?.scanner = result
                self?.detecting = false
            }
        }
    }

    /// Runs `nkscan eject` on its own, giving up after 60 s so a stuck eject can't hold the scanner.
    func eject() {
        guard !running else { return }
        running = true
        status = "Ejecting…"
        appendLog("$ nkscan eject")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (code, out) = Self.run(["eject"], timeout: 60)
            DispatchQueue.main.async {
                guard let self else { return }
                self.running = false
                out.split(separator: "\n").forEach { self.appendLog(String($0)) }
                switch code {
                case 0?: self.status = "Ejected."
                case nil: self.status = "Eject didn't finish within 60 s and was stopped. Try power-cycling the scanner."
                case let c?: self.status = "Eject failed (code \(c)). " + (self.log.last ?? "")
                }
            }
        }
    }

    func stop() {
        cancelled = true
        proc?.terminate()
        status = "Stopping…"
    }

    // MARK: output

    private static let ansi = try! NSRegularExpression(pattern: "\u{1B}\\[[0-9;?]*[A-Za-z]")
    // "frame 1   [=>     ] 4.71 MiB/70.94 MiB  957.69 KiB/s  eta 71s"
    private static let bar = try! NSRegularExpression(
        pattern: #"^(.+?)\s+\[[^\]]*\]\s+([\d.]+)\s*([KMG]?i?B)/([\d.]+)\s*([KMG]?i?B)"#)

    private func ingest(_ s: String) {
        lineBuffer += s
        let parts = lineBuffer.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
        lineBuffer = parts.last ?? ""
        for raw in parts.dropLast() {
            let ns = raw as NSString
            let t = Self.ansi.stringByReplacingMatches(in: raw, range: NSRange(location: 0, length: ns.length),
                                                       withTemplate: "")
                .trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { continue }
            if let m = Self.bar.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) {
                func g(_ i: Int) -> String { String(t[Range(m.range(at: i), in: t)!]) }
                let done = (Double(g(2)) ?? 0) * Self.unit(g(3))
                let total = (Double(g(4)) ?? 0) * Self.unit(g(5))
                stepLabel = g(1)
                stepProgress = total > 0 ? min(1, done / total) : nil
                continue
            }
            appendLog(t); status = t
            if t.contains("film loaded") {
                strip += 1
                if strip > 1 { resetStrip() }
            }
            // "... wrote /path_1.tiff, /path_1_IR.tiff frame=1"
            if t.contains(" wrote "), let r = t.range(of: "frame=", options: .backwards),
               let n = Int(t[r.upperBound...].prefix { $0.isNumber }) {
                written.insert(n)
                stepProgress = nil; stepLabel = ""
                poll(final: false)
            }
        }
    }

    private static func unit(_ u: String) -> Double {
        switch u.first { case "K": return 1024; case "M": return 1024 * 1024; case "G": return 1024 * 1024 * 1024; default: return 1 }
    }

    private func appendLog(_ l: String) {
        log.append(l)
        if log.count > 300 { log.removeFirst(log.count - 300) }
    }

    private func finish(code: Int32) {
        timer?.invalidate(); timer = nil
        readSource?.cancel(); readSource = nil
        if !lineBuffer.isEmpty { ingest("\n") }
        poll(final: true)
        running = false
        proc = nil
        stepLabel = ""; stepProgress = nil
        let saved = "Saved \(totalSaved) frame(s)" + (strip > 1 ? " from \(strip) strips" : "")
        if cancelled { status = "Stopped. \(saved)." }
        else if code == 0 { status = "Done. \(saved) to \(rollDir?.path ?? "")." }
        else { status = "nkscan exited with code \(code). \(saved). " + (log.last ?? "") }
    }

    // MARK: file watching

    /// Frame n is finished once nkscan logs it as written, a higher-numbered file appears, or nkscan exits.
    /// Renamed files leave the temp prefix, so only unfinished/unrenamed files are seen here.
    private func poll(final: Bool) {
        guard let dir = rollDir else { return }
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        var frames: [Int: (main: String?, ir: String?)] = [:]
        let head = tmpPrefix + "_"
        for name in names where name.hasPrefix(head) {
            var rest = String(name.dropFirst(head.count))
            if rest.hasSuffix(".tiff") { rest.removeLast(5) }
            else if rest.hasSuffix(".tif") { rest.removeLast(4) }
            else { continue }
            let isIR = rest.hasSuffix("_IR")
            if isIR { rest.removeLast(3) }
            guard let n = Int(rest) else { continue }   // skips _thumbnail etc.
            var e = frames[n] ?? (nil, nil)
            if isIR { e.ir = name } else { e.main = name }
            frames[n] = e
        }

        let maxN = frames.keys.max() ?? 0
        for n in frames.keys.sorted() {
            let f = frames[n]!
            let isLast = n == maxN
            if final && cancelled && isLast && !written.contains(n) {
                // Only a frame nkscan never reported as written is partial; drop it.
                for name in [f.main, f.ir].compactMap({ $0 }) {
                    try? fm.removeItem(at: dir.appendingPathComponent(name))
                }
                continue
            }
            if final || !isLast || written.contains(n) { rename(n, f, in: dir) }
        }
        for (n, url) in finalPaths where previews[n] == nil { loadPreview(n, url) }
    }

    private func rename(_ n: Int, _ f: (main: String?, ir: String?), in dir: URL) {
        guard let main = f.main else { return }
        let fm = FileManager.default
        var idx = nextIndex
        while fm.fileExists(atPath: dir.appendingPathComponent(Self.name(idx)).path) { idx += 1 }
        let dst = dir.appendingPathComponent(Self.name(idx))
        do { try fm.moveItem(at: dir.appendingPathComponent(main), to: dst) }
        catch { appendLog("Rename failed: \(error.localizedDescription)"); return }
        if let ir = f.ir {
            try? fm.moveItem(at: dir.appendingPathComponent(ir),
                             to: dir.appendingPathComponent(Self.name(idx, ir: true)))
        }
        finalPaths[n] = dst
        savedNames[n] = dst.lastPathComponent
        nextIndex = idx + 1
        totalSaved += 1
    }

    private func loadPreview(_ n: Int, _ url: URL) {
        guard !loading.contains(n) else { return }
        loading.insert(n)
        let gen = generation
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let img = Self.thumbnail(url)
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                self.loading.remove(n)
                if let img { self.previews[n] = img }
            }
        }
    }

    // MARK: helpers

    /// Runs nkscan to completion; returns nil exit code if it had to be killed after `timeout` seconds.
    static func run(_ args: [String], timeout: TimeInterval) -> (Int32?, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: nkscanPath)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "Can't run nkscan: \(error.localizedDescription)") }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let timedOut = !killer.isCancelled && p.terminationReason == .uncaughtSignal
        killer.cancel()
        return (timedOut ? nil : p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func name(_ i: Int, ir: Bool = false) -> String {
        String(format: ir ? "img_%03d_IR.tif" : "img_%03d.tif", i)
    }

    static func nextFreeIndex(in dir: URL) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        var maxI = 0
        for n in names where n.hasPrefix("img_") && n.hasSuffix(".tif") {
            let digits = n.dropFirst(4).prefix { $0.isNumber }
            if let i = Int(digits) { maxI = max(maxI, i) }
        }
        return maxI + 1
    }

    static func thumbnail(_ url: URL) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 360,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

// MARK: - nkscan update check

/// Compares the installed nkscan with the latest GitHub release that ships an Apple-silicon binary.
final class UpdateChecker: ObservableObject {
    static let repo = "activexray/nkscan"
    static let asset = "nkscan-aarch64-apple-darwin"
    static let releasesPage = URL(string: "https://github.com/\(repo)/releases/latest")!

    enum State: Equatable {
        case idle
        case missing                                         // no nkscan at nkscanPath
        case available(installed: String, latest: String, download: URL, notes: URL)
    }
    @Published var state = State.idle

    func check() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard FileManager.default.isExecutableFile(atPath: nkscanPath) else {
                DispatchQueue.main.async { self?.state = .missing }
                return
            }
            // "nkscan 0.21.0\n\n<notice>…" → "0.21.0"
            let (code, out) = ScanRunner.run(["--version"], timeout: 10)
            guard code == 0,
                  let installed = out.split(separator: "\n").first?
                      .split(separator: " ").last.map(String.init)
            else { return }
            self?.fetchLatest(installed: installed)
        }
    }

    private func fetchLatest(installed: String) {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("NKScan", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 15
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            struct Asset: Decodable { let name: String; let browser_download_url: URL }
            struct Release: Decodable { let tag_name: String; let html_url: URL; let assets: [Asset] }
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let data,
                  let rel = try? JSONDecoder().decode(Release.self, from: data),
                  let asset = rel.assets.first(where: { $0.name == Self.asset })
            else { return }   // offline, rate-limited, or no arm64 build in this release: stay quiet
            let latest = rel.tag_name.hasPrefix("v") ? String(rel.tag_name.dropFirst()) : rel.tag_name
            guard Self.isNewer(latest, than: installed) else { return }
            DispatchQueue.main.async {
                self?.state = .available(installed: installed, latest: latest,
                                         download: asset.browser_download_url, notes: rel.html_url)
            }
        }.resume()
    }

    /// Numeric dotted compare; ignores any "-suffix" (e.g. 0.22.0-rc1 → 0.22.0).
    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.split(separator: "-").first.map { $0.split(separator: ".").map { Int($0) ?? 0 } } ?? []
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }
}

// MARK: - UI

struct ContentView: View {
    @StateObject private var runner = ScanRunner()
    @StateObject private var updates = UpdateChecker()
    @State private var hideUpdate = false
    @AppStorage("destPath") private var destPath = ""
    @AppStorage("film") private var film = Film.negative.rawValue
    @AppStorage("ir") private var ir = false
    @AppStorage("clean") private var clean = false
    @AppStorage("eject") private var eject = true
    @AppStorage("lockAE") private var lockAE = false
    @AppStorage("lockWB") private var lockWB = false
    @AppStorage("invertPreview") private var invertPreview = false
    @AppStorage("batch") private var batch = false
    @State private var roll = ""
    @State private var frames: Set<Int> = Set(1...6)
    @State private var showLog = false
    @State private var banner: String?

    private var safeRoll: String {
        roll.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
    }
    private var canScan: Bool {
        !runner.running && !safeRoll.isEmpty && !destPath.isEmpty && (batch || !frames.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !hideUpdate { updateBar }
            HStack {
                Spacer()
                if runner.detecting { ProgressView().controlSize(.small) }
                Button("Detect Scanner") { runner.detect() }
                    .disabled(runner.detecting || runner.running)
            }

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Text("Roll").gridColumnAlignment(.trailing)
                    TextField("e.g. 2026-11 Portra 400", text: $roll)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Save to")
                    HStack {
                        Text(destPath.isEmpty ? "No folder chosen" : destPath)
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(destPath.isEmpty ? .secondary : .primary)
                        Spacer()
                        Button("Choose…", action: chooseFolder)
                    }
                }
                GridRow {
                    Text("Mode")
                    Picker("", selection: $batch) {
                        Text("Single strip").tag(false)
                        Text("Batch (continue with next strips)").tag(true)
                    }
                    .pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden()
                }
                GridRow {
                    Text("Frames")
                    HStack(spacing: 4) {
                        ForEach(1...6, id: \.self) { n in
                            Toggle("\(n)", isOn: Binding(
                                get: { frames.contains(n) },
                                set: { if $0 { frames.insert(n) } else { frames.remove(n) } }))
                            .toggleStyle(.button)
                        }
                        Button("All") { frames = Set(1...6) }.padding(.leading, 6)
                        Button("None") { frames = [] }
                    }
                    .disabled(batch)
                    .help(batch ? "Batch mode scans every detected frame on each strip" : "")
                }
                GridRow {
                    Text("Film")
                    Picker("", selection: $film) {
                        ForEach(Film.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    .pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden()
                }
                GridRow {
                    Text("Options")
                    HStack(spacing: 16) {
                        Toggle("Save IR pass", isOn: $ir)
                        Toggle("IR dust removal", isOn: $clean)
                        Toggle("Eject when done", isOn: $eject)
                        Toggle("Lock exposure", isOn: $lockAE)
                            .help("Autoexpose the first frame and reuse it for every frame (--lock-ae)")
                        Toggle("Keep orange mask", isOn: $lockWB)
                            .help("Expose the channels together, keeping the film's cast (--lock-wb). Color negative only; the other film types do this already.")
                            .disabled(film != Film.negative.rawValue)
                    }
                }
            }
            .disabled(runner.running)

            HStack {
                if runner.running {
                    Button("Stop", role: .cancel) { runner.stop() }
                    if let p = runner.stepProgress {
                        ProgressView(value: p).frame(width: 180)
                        Text("\(runner.stepLabel)  \(Int(p * 100))%")
                            .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    if batch && runner.strip > 0 {
                        Text("Strip \(runner.strip)").font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    Button("Scan", action: scan)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canScan)
                    Button("Eject") { runner.eject() }
                }
                Spacer()
                Toggle("Invert preview", isOn: $invertPreview)
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(slots, id: \.self) { n in previewCell(n) }
            }

            Text(runner.status)
                .font(.callout).foregroundStyle(.secondary)
                .lineLimit(2).textSelection(.enabled)

            DisclosureGroup("Log", isExpanded: $showLog) {
                ScrollView {
                    Text(runner.log.joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 140)
            }
        }
        .padding(16)
        .frame(minWidth: 560)
        .overlay(alignment: .top) {
            if let text = banner {
                Text(text)
                    .font(.callout)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.bar, in: RoundedRectangle(cornerRadius: 4))
                    .padding(.top, 8)
                    .transition(.opacity)
            }
        }
        .onChange(of: runner.detecting) { busy in
            guard !busy else { return }
            let text = runner.scanner
            withAnimation { banner = text }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if banner == text { withAnimation { banner = nil } }
            }
        }
        .onAppear { runner.detect(); updates.check() }
    }

    @ViewBuilder private var updateBar: some View {
        switch updates.state {
        case .idle:
            EmptyView()
        case .missing:
            notice("nkscan isn't installed at \(nkscanPath).") {
                Button("Get nkscan") { NSWorkspace.shared.open(UpdateChecker.releasesPage) }
            }
        case let .available(installed, latest, download, notes):
            notice("nkscan \(latest) is available. You have \(installed).") {
                Button("Download") { NSWorkspace.shared.open(download) }
                Button("Release notes") { NSWorkspace.shared.open(notes) }
            }
        }
    }

    private func notice<B: View>(_ text: String, @ViewBuilder buttons: () -> B) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle").foregroundStyle(.tint)
            Text(text).font(.callout)
            Spacer()
            buttons()
            Button { hideUpdate = true } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless).help("Hide until next launch")
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }

    private var slots: [Int] {
        let maxKey = max(6, runner.previews.keys.max() ?? 0, runner.savedNames.keys.max() ?? 0)
        return Array(1...maxKey)
    }

    @ViewBuilder private func previewCell(_ n: Int) -> some View {
        VStack(spacing: 3) {
            ZStack {
                RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.85))
                if let img = runner.previews[n] {
                    let image = Image(nsImage: img).resizable().interpolation(.medium).scaledToFit()
                    if invertPreview { image.colorInvert() } else { image }
                } else {
                    Text("\(n)").font(.title2).foregroundStyle(.gray)
                }
            }
            .aspectRatio(1.5, contentMode: .fit)
            Text(runner.savedNames[n] ?? (batch || frames.contains(n) || n > 6 ? " " : "skip"))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        if !destPath.isEmpty { panel.directoryURL = URL(fileURLWithPath: destPath) }
        if panel.runModal() == .OK, let url = panel.url { destPath = url.path }
    }

    private func scan() {
        guard canScan else { return }
        guard FileManager.default.fileExists(atPath: destPath) else {
            runner.status = "Destination not found — is the drive connected?"; return
        }
        runner.start(dest: URL(fileURLWithPath: destPath), roll: safeRoll,
                     frames: frames.sorted(), batch: batch, film: Film(rawValue: film) ?? .negative,
                     ir: ir, clean: clean, eject: eject, lockAE: lockAE,
                     lockWB: lockWB && film == Film.negative.rawValue)
    }
}

@main
struct NKScanApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        WindowGroup("NKScan") { ContentView() }
            .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
}
