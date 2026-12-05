import SwiftUI

struct SidebarView: View {
    @Environment(SessionStore.self) private var store
    @Environment(ProjectStore.self) private var projects
    @Binding var selection: SidebarItem?

    @State private var renaming: Project?
    @State private var newName = ""

    var body: some View {
        let looseFolders = store.projects().filter { projects.project(forPath: $0.path) == nil }
        List(selection: $selection) {
            Section("지금") {
                Label("실행 중", systemImage: "bolt.fill")
                    .badge(store.live.count)
                    .tag(SidebarItem.live)
                Label("입력 대기", systemImage: "exclamationmark.bubble")
                    .badge(store.live.values.count(where: \.needsInput))
                    .tag(SidebarItem.waiting)
                Label("전체 세션", systemImage: "tray.full")
                    .badge(store.sessions.count)
                    .tag(SidebarItem.all)
            }
            Section {
                ForEach(projects.projects) { project in
                    Label(project.name, systemImage: "square.stack.3d.up")
                        .badge(store.sessions.count { projects.project(forPath: $0.cwd)?.id == project.id })
                        .tag(SidebarItem.project(project.id))
                        .help(project.folders.map(abbreviateHome).joined(separator: "\n"))
                        .contextMenu { projectMenu(project) }
                }
                if projects.projects.isEmpty {
                    Text("+ 를 눌러 작업 디렉터리로 프로젝트를 만드세요")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("프로젝트")
                    Spacer()
                    Button("프로젝트 만들기", systemImage: "plus") { createProject(folders: nil) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("작업 디렉터리를 골라 프로젝트 만들기")
                }
            }
            Section("기타 폴더") {
                ForEach(looseFolders) { folder in
                    Label {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(folder.name)
                                .lineLimit(1)
                            Text(abbreviateHome(folder.path))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    } icon: {
                        Image(systemName: "folder")
                    }
                    .badge(folder.count)
                    .tag(SidebarItem.folder(folder.id))
                    .help(folder.path)
                    .contextMenu { folderMenu(folder) }
                }
            }
        }
        .listStyle(.sidebar)
        .alert("프로젝트 이름 변경", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("이름", text: $newName)
            Button("변경") {
                if let renaming { projects.rename(renaming.id, to: newName) }
                renaming = nil
            }
            Button("취소", role: .cancel) { renaming = nil }
        }
    }

    @ViewBuilder
    private func projectMenu(_ project: Project) -> some View {
        Button("이름 변경…") {
            newName = project.name
            renaming = project
        }
        Button("작업 디렉터리 추가…") {
            let folders = ProjectStore.pickFolders(message: "\(project.name)에 추가할 작업 디렉터리를 고르세요")
            projects.addFolders(folders, to: project.id)
        }
        Divider()
        Button("목록에서 제거", role: .destructive) {
            if selection == .project(project.id) { selection = .all }
            projects.remove(project.id)
        }
    }

    @ViewBuilder
    private func folderMenu(_ folder: ProjectGroup) -> some View {
        Button("이 폴더로 프로젝트 만들기") { createProject(folders: [folder.path]) }
        if !projects.projects.isEmpty {
            Menu("프로젝트에 추가") {
                ForEach(projects.projects) { project in
                    Button(project.name) {
                        projects.addFolders([folder.path], to: project.id)
                        selection = .project(project.id)
                    }
                }
            }
        }
        Button("Finder에서 보기") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.path)])
        }
    }

    /// 폴더를 고르거나(`folders` 가 nil) 주어진 폴더로 프로젝트를 만들고, 바로 이름을 고칠 수 있게 한다.
    private func createProject(folders: [String]?) {
        let picked = folders ?? ProjectStore.pickFolders(message: "프로젝트의 작업 디렉터리를 고르세요 (여러 개 가능)")
        guard let first = picked.first else { return }
        let project = projects.add(name: (first as NSString).lastPathComponent, folders: picked)
        selection = .project(project.id)
        newName = project.name
        renaming = project
    }
}
