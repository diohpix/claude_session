import SwiftUI

struct ProjectRow: View {
    let project: Project
    let running: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "folder").foregroundStyle(.secondary).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name).font(.body.weight(.medium)).lineLimit(1)
                Text(abbreviatePath(project.directory.path))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if running { ProgressView().controlSize(.mini) }
            Text("\(project.documents.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.vertical, 2)
    }
}

struct UsageBar: View {
    let limit: UsageMonitor.Limit

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(limit.label).lineLimit(1)
                Spacer()
                Text("\(Int(limit.percent.rounded()))%").monospacedDigit().foregroundStyle(color)
                if let reset = limit.resetsAt {
                    Text("· \(UsageStatusItem.resetText(reset))").foregroundStyle(.tertiary)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            UsageMeter(percent: limit.percent)
        }
    }

    private var color: Color { UsageMeter.color(limit.percent) }
}

/// 가는 사용률 막대
struct UsageMeter: View {
    let percent: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(Self.color(percent))
                    .frame(width: max(2, geo.size.width * min(percent, 100) / 100))
            }
        }
        .frame(height: 4)
    }

    static func color(_ percent: Double) -> Color {
        percent >= 90 ? .red : percent >= 70 ? .orange : .green
    }
}

struct NewProjectSheet: View {
    @EnvironmentObject private var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    var onCreate: (UUID) -> Void
    @State private var name = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("새 프로젝트").font(.headline)
            TextField("프로젝트 이름", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(create)
            Text("폴더 위치: \(abbreviatePath(store.rootPath))/\(ProjectStore.sanitize(name.isEmpty ? "이름" : name))")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("만들기", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func create() {
        do {
            let id = try store.createProject(name: name)
            onCreate(id)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct RenameProjectSheet: View {
    @EnvironmentObject private var store: ProjectStore
    @EnvironmentObject private var monitor: ClaudeSessionMonitor
    @Environment(\.dismiss) private var dismiss
    let project: Project
    @State private var name = ""
    @State private var renameFolder = true
    @State private var error: String?

    private var liveSessions: Int {
        (project.workSessions ?? []).filter { monitor.live[$0.id] != nil }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("프로젝트 이름 변경").font(.headline)
            TextField("프로젝트 이름", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(rename)
            Toggle("폴더 이름도 바꾸기", isOn: $renameFolder)
            Group {
                if renameFolder {
                    Text("폴더: \(project.directory.lastPathComponent) → \(ProjectStore.sanitize(name.trimmingCharacters(in: .whitespaces)))")
                } else {
                    Text("폴더는 그대로: \(abbreviatePath(project.directory.path))")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
            if renameFolder && liveSessions > 0 {
                Label("진행 중인 작업 세션 \(liveSessions)개는 이전 폴더 경로로 실행 중입니다. 폴더를 바꾸면 그 세션에서는 문서 폴더를 찾지 못합니다.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("변경", action: rename)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { name = project.name }
    }

    private func rename() {
        do {
            try store.renameProject(project.id, to: name, renameFolder: renameFolder)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension Notification.Name {
    static let secretsChanged = Notification.Name("MyDog.secretsChanged")
}
