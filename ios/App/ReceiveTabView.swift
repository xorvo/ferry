import ImageIO
import Photos
import QuickLook
import SwiftUI

struct ReceiveTabView: View {
    @ObservedObject var store: FerryStore
    @ObservedObject var server: FerryServer

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @State private var previewURL: URL?
    @State private var browsingFolder: ReceivedRecord?
    @State private var savedPhotoIDs: Set<String> = []
    @State private var toast: FerryToast?
    @State private var pulse = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    beaconCard

                    if let incoming = server.incomingTransfer {
                        FerryProgressCard(
                            title: "Receiving from \(incoming.senderName)",
                            subtitle: incoming.totalItems > 1
                                ? "\(incoming.currentFile) (\(incoming.itemIndex + 1) of \(incoming.totalItems))"
                                : incoming.currentFile,
                            fraction: incoming.fraction,
                            detailLeft: "\(FerryValidation.humanBytes(UInt64(max(0, incoming.bytesReceived)))) / \(FerryValidation.humanBytes(UInt64(max(0, incoming.totalBytes))))",
                            detailRight: incoming.speedText
                        )
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    }

                    receivedSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
                .animation(reduceMotion ? .easeOut(duration: 0.16) : FerryTheme.uiSpring, value: server.incomingTransfer != nil)
            }
            .background(FerryTheme.canvas.ignoresSafeArea())
            .overlay(alignment: .top) {
                if let toast {
                    FerryToastView(toast: toast) {
                        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : FerryTheme.gestureSpring) {
                            self.toast = nil
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.16) : FerryTheme.gestureSpring, value: toast)
            .navigationTitle("Receive")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        FerryHaptics.tap()
                        openInFilesApp()
                    } label: {
                        Label("Files", systemImage: "folder")
                            .font(.subheadline.weight(.semibold))
                    }
                }
            }
            .quickLookPreview($previewURL)
            .sheet(item: $browsingFolder) { folder in
                FolderBrowserSheet(record: folder) { msg in
                    showToast(msg)
                }
            }
            .onAppear {
                if !reduceMotion {
                    withAnimation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true)) {
                        pulse = true
                    }
                }
            }
        }
    }

    // MARK: - Beacon Card

    private var beaconCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                ZStack {
                    if server.isRunning && !reduceMotion {
                        Circle()
                            .fill(FerryTheme.lime.opacity(pulse ? 0.08 : 0.24))
                            .frame(width: pulse ? 44 : 30, height: pulse ? 44 : 30)
                    }
                    Circle()
                        .fill(server.isRunning ? FerryTheme.lime.opacity(0.18) : Color.white.opacity(0.06))
                        .frame(width: 36, height: 36)
                    Circle()
                        .fill(server.isRunning ? FerryTheme.lime : FerryTheme.coral)
                        .frame(width: 11, height: 11)
                }
                .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 3) {
                    Text(server.isRunning ? "Ready to Receive" : "Receiver Paused")
                        .font(.headline)
                        .foregroundStyle(FerryTheme.ink)
                    Text(server.isRunning ? "Visible as \(store.deviceName) on port \(server.port)" : "Start to appear on nearby devices")
                        .font(.caption)
                        .foregroundStyle(FerryTheme.sub)
                }

                Spacer()

                Button {
                    FerryHaptics.tap()
                    if server.isRunning { server.stop() } else { server.start() }
                } label: {
                    Text(server.isRunning ? "Pause" : "Start")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(server.isRunning ? FerryTheme.ink : .black)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .background(
                            server.isRunning ? Color.white.opacity(0.10) : FerryTheme.lime,
                            in: Capsule()
                        )
                }
                .buttonStyle(FerryPressButtonStyle())
            }

            HStack(spacing: 8) {
                Menu {
                    ForEach(FerryPolicy.allCases) { pol in
                        Button {
                            FerryHaptics.selection()
                            store.setPolicy(pol)
                            server.refreshBonjour()
                        } label: {
                            if store.policy == pol {
                                Label(pol.displayName, systemImage: "checkmark")
                            } else {
                                Text(pol.displayName)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.caption2)
                        Text(store.policy.shortName)
                            .font(.caption.weight(.semibold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .foregroundStyle(FerryTheme.lime)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(FerryTheme.lime.opacity(0.14), in: Capsule())
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(server.localIPs, id: \.self) { ip in
                            let isTS = FerryValidation.isTailscaleIP(ip)
                            Button {
                                UIPasteboard.general.string = ip
                                showToast("Copied \(ip)")
                            } label: {
                                Text("\(isTS ? "TS" : "LAN") \(ip)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(isTS ? FerryTheme.cyan : FerryTheme.sub)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 6)
                                    .background(Color.white.opacity(0.06), in: Capsule())
                            }
                            .buttonStyle(FerryPressButtonStyle())
                        }
                    }
                }
            }

            if let err = server.lastError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(FerryTheme.coral)
            }
        }
        .padding(16)
        .background(FerryTheme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(server.isRunning ? FerryTheme.lime.opacity(0.24) : FerryTheme.hairline, lineWidth: 1)
        )
    }

    // MARK: - Received Feed

    private var receivedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("RECEIVED (\(store.state.received.count))")
                    .font(.caption.weight(.semibold))
                    .tracking(0.6)
                    .foregroundStyle(FerryTheme.sub)
                Spacer()
                Text("Saved in Files → Ferry")
                    .font(.caption2)
                    .foregroundStyle(FerryTheme.sub.opacity(0.8))
            }
            .padding(.horizontal, 4)

            if store.state.received.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.title2)
                        .foregroundStyle(FerryTheme.sub.opacity(0.7))
                    Text("No transfers yet")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(FerryTheme.sub)
                    Text("Keep Ferry open on your iPhone, then send from your Mac or Linux computer.")
                        .font(.caption)
                        .foregroundStyle(FerryTheme.sub.opacity(0.75))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .padding(.horizontal, 20)
                .background(FerryTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(FerryTheme.hairline, lineWidth: 1))
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(store.state.received) { rec in
                        receivedCard(rec)
                    }
                }
            }
        }
    }

    private func receivedCard(_ rec: ReceivedRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                receivedLeadingThumbnail(rec)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(rec.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(FerryTheme.ink)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        if let expLabel = rec.remainingExpiryLabel() {
                            Text(expLabel)
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(FerryTheme.amber.opacity(0.18), in: Capsule())
                                .foregroundStyle(FerryTheme.amber)
                        }
                    }

                    HStack(spacing: 5) {
                        Text("From \(rec.senderName)")
                        Text("·")
                        Text(FerryValidation.humanBytes(rec.size))
                            .monospacedDigit()
                        Text("·")
                        Text(rec.timestamp, style: .relative)
                    }
                    .font(.caption)
                    .foregroundStyle(FerryTheme.sub)
                    .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                handlePrimaryTap(rec)
            }

            // Action strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if let url = rec.detectedURL {
                        pillButton(label: "Open Link", icon: "safari", accent: true) {
                            openURL(url)
                        }
                    }
                    if let text = rec.textContent {
                        pillButton(label: "Copy", icon: "doc.on.doc", accent: rec.detectedURL == nil) {
                            UIPasteboard.general.string = text
                            showToast("Copied to clipboard")
                        }
                    }
                    if let fullURL = rec.fullURL {
                        if rec.kind == "folder" {
                            pillButton(label: "Browse Folder", icon: "folder.fill", accent: true) {
                                browsingFolder = rec
                            }
                        } else if rec.kind == "file" {
                            pillButton(label: "Preview", icon: "eye", accent: false) {
                                previewURL = fullURL
                            }
                            if rec.isMedia {
                                let saved = savedPhotoIDs.contains(rec.id)
                                pillButton(
                                    label: saved ? "Saved" : "Save to Photos",
                                    icon: saved ? "checkmark" : "square.and.arrow.down",
                                    accent: !saved
                                ) {
                                    saveToPhotos(url: fullURL, id: rec.id)
                                }
                            }
                            ShareLink(item: fullURL) {
                                HStack(spacing: 5) {
                                    Image(systemName: "square.and.arrow.up")
                                    Text("Share")
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(FerryTheme.ink)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.08), in: Capsule())
                            }
                        }
                    }
                    if rec.isTemporary {
                        pillButton(label: "Keep", icon: "pin.fill", accent: false) {
                            if store.keepTemporaryRecord(id: rec.id) {
                                showToast("Moved to permanent Inbox")
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(FerryTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(FerryTheme.hairline, lineWidth: 1))
        .contextMenu {
            if let text = rec.textContent {
                Button {
                    UIPasteboard.general.string = text
                    showToast("Copied to clipboard")
                } label: {
                    Label("Copy Text", systemImage: "doc.on.doc")
                }
            }
            if rec.isTemporary {
                Button {
                    if store.keepTemporaryRecord(id: rec.id) {
                        showToast("Moved to permanent Inbox")
                    }
                } label: {
                    Label("Keep Permanently", systemImage: "pin")
                }
            }
            Button(role: .destructive) {
                deleteRecord(rec)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func receivedLeadingThumbnail(_ rec: ReceivedRecord) -> some View {
        if rec.isImage, let url = rec.fullURL {
            AsyncPhotoThumbnail(url: url)
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(FerryTheme.hairline, lineWidth: 1)
                )
        } else {
            let icon: String = {
                if rec.detectedURL != nil { return "link" }
                switch rec.kind {
                case "folder": return "folder.fill"
                case "text": return "text.quote"
                default: return rec.isVideo ? "film.fill" : "doc.fill"
                }
            }()
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(FerryTheme.lime.opacity(0.12))
                .frame(width: 48, height: 48)
                .overlay(
                    Image(systemName: icon)
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(FerryTheme.lime)
                )
        }
    }

    private func pillButton(label: String, icon: String, accent: Bool, action: @escaping () -> Void) -> some View {
        Button {
            FerryHaptics.tap()
            action()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                Text(label)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(accent ? .black : FerryTheme.ink)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(accent ? FerryTheme.lime : Color.white.opacity(0.08), in: Capsule())
        }
        .buttonStyle(FerryPressButtonStyle(pressedScale: 0.96))
    }

    private func handlePrimaryTap(_ rec: ReceivedRecord) {
        FerryHaptics.tap()
        if let url = rec.detectedURL {
            openURL(url)
        } else if rec.kind == "folder" {
            browsingFolder = rec
        } else if let fullURL = rec.fullURL, rec.kind == "file" {
            previewURL = fullURL
        } else if let text = rec.textContent {
            UIPasteboard.general.string = text
            showToast("Copied to clipboard")
        }
    }

    private func deleteRecord(_ rec: ReceivedRecord) {
        FerryHaptics.tap()
        if let full = rec.fullURL {
            try? FileManager.default.removeItem(at: full)
        }
        store.removeReceived(id: rec.id)
    }

    private func openInFilesApp() {
        let path = FerryStore.inboxDirectory.path
        if let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
           let url = URL(string: "shareddocuments://\(encoded)") {
            openURL(url)
        }
    }

    private func showToast(_ msg: String) {
        FerryHaptics.success()
        let t = FerryToast(kind: .success, message: msg)
        toast = t
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) {
            if toast?.id == t.id { toast = nil }
        }
    }

    private func saveToPhotos(url: URL, id: String) {
        let ext = url.pathExtension.lowercased()
        let isVideo = ["mov", "mp4", "m4v"].contains(ext)
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in
                    FerryHaptics.error()
                    toast = FerryToast(kind: .error, message: "Photo Library permission denied")
                }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                if isVideo {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                } else {
                    PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
                }
            }) { ok, err in
                Task { @MainActor in
                    if ok {
                        savedPhotoIDs.insert(id)
                        showToast("Saved to Photos")
                    } else {
                        FerryHaptics.error()
                        toast = FerryToast(kind: .error, message: err?.localizedDescription ?? "Save failed")
                    }
                }
            }
        }
    }
}

// MARK: - Async Downsampled Photo Thumbnail

private struct AsyncPhotoThumbnail: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(Color.white.opacity(0.06))
                    .overlay(Image(systemName: "photo").foregroundStyle(FerryTheme.sub))
            }
        }
        .task(id: url) {
            image = await loadThumbnail(url: url, maxPixel: 144)
        }
    }

    private func loadThumbnail(url: URL, maxPixel: CGFloat) async -> UIImage? {
        await Task.detached(priority: .utility) {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ]
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
                return nil
            }
            return UIImage(cgImage: cg)
        }.value
    }
}

// MARK: - Received Folder Browser Sheet

private struct FolderBrowserSheet: View {
    let record: ReceivedRecord
    let onMessage: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var files: [URL] = []
    @State private var previewURL: URL?

    var body: some View {
        NavigationStack {
            List {
                if files.isEmpty {
                    Text("Folder is empty.")
                        .foregroundStyle(FerryTheme.sub)
                } else {
                    ForEach(files, id: \.self) { file in
                        let rel = relativeName(file)
                        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.uint64Value ?? 0
                        Button {
                            FerryHaptics.tap()
                            previewURL = file
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: isImage(file) ? "photo" : "doc")
                                    .foregroundStyle(FerryTheme.lime)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(rel)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(FerryTheme.ink)
                                    Text(FerryValidation.humanBytes(size))
                                        .font(.caption)
                                        .foregroundStyle(FerryTheme.sub)
                                }
                                Spacer()
                                ShareLink(item: file) {
                                    Image(systemName: "square.and.arrow.up")
                                        .foregroundStyle(FerryTheme.sub)
                                }
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(FerryTheme.canvas)
            .navigationTitle(record.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .quickLookPreview($previewURL)
            .onAppear { loadFiles() }
        }
    }

    private func loadFiles() {
        guard let root = record.fullURL else { return }
        var found: [URL] = []
        if let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let u as URL in e {
                if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    found.append(u)
                }
            }
        }
        files = found.sorted { $0.path < $1.path }
    }

    private func relativeName(_ url: URL) -> String {
        guard let root = record.fullURL else { return url.lastPathComponent }
        return url.path.replacingOccurrences(of: root.path + "/", with: "")
    }

    private func isImage(_ url: URL) -> Bool {
        ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp"].contains(url.pathExtension.lowercased())
    }
}
