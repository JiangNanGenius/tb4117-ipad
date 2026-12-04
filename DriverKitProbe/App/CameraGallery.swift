import AVKit
import SwiftUI
import UIKit

struct CameraGallery: View {
    let groups: [CameraCaptureGroup]
    @Environment(\.dismiss) private var dismiss
    @State private var selected: URL?
    @State private var export: Export?
    @State private var savedToFiles = false

    private struct Export: Identifiable {
        let id = UUID()
        let files: [URL]
    }

    var body: some View {
        NavigationStack {
            Group {
                if groups.isEmpty {
                    ContentUnavailableView("还没有拍摄文件", systemImage: "photo.on.rectangle")
                } else {
                    List(groups) { group in captureRow(group) }
                }
            }
            .navigationTitle("最近拍摄")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .navigationDestination(item: $selected) { file in CameraGalleryPreview(file: file) }
            .sheet(item: $export) { item in
                CameraFileExport(urls: item.files) { savedToFiles = true }
            }
            .alert("已存到文件", isPresented: $savedToFiles) { Button("好", role: .cancel) {} }
        }
    }

    private func captureRow(_ group: CameraCaptureGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(group.video ? "录像" : "照片", systemImage: group.video ? "film" : "photo")
                    .font(.headline)
                Spacer(minLength: 8)
                Text(group.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(group.files, id: \.self) { file in
                Button {
                    selected = file
                } label: {
                    HStack {
                        Label(CameraCaptureGroup.title(for: file), systemImage: group.video ? "play.circle" : "photo")
                        Spacer()
                        Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
            }
            Button(group.files.count > 1 ? "整组存到文件" : "存到文件", systemImage: "square.and.arrow.up") {
                export = Export(files: group.files)
            }
            .buttonStyle(.borderless)
            .frame(minHeight: 44)
        }
        .padding(.vertical, 5)
    }
}

private struct CameraGalleryPreview: View {
    let file: URL
    @State private var player: AVPlayer?
    @State private var photo: UIImage?
    @State private var unreadable = false

    var body: some View {
        Group {
            if let player { VideoPlayer(player: player) }
            else if let photo { Image(uiImage: photo).resizable().scaledToFit() }
            else if unreadable { ContentUnavailableView("无法打开照片", systemImage: "photo.badge.exclamationmark") }
            else { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .navigationTitle(CameraCaptureGroup.title(for: file))
        .toolbar { ShareLink(item: file) }
        .task(id: file) {
            if file.pathExtension == "mp4" { player = AVPlayer(url: file) }
            else {
                photo = UIImage(contentsOfFile: file.path)
                unreadable = photo == nil
            }
        }
        .onDisappear { player?.pause() }
    }
}
