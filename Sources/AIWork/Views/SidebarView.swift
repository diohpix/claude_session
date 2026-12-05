import SwiftUI

struct SidebarView: View {
    @Environment(SessionStore.self) private var store
    @EnvironmentObject private var projects: ProjectStore
    @Binding var selection: SidebarItem?

    @State private var showNewProject = false
    @State private var renaming: Project?
    @State private var deleting: Project?
    @State private var errorMessage: String?
    /// 기타 폴더 접기 상태와 즐겨찾기(폴더 경로, 줄바꿈으로 구분)
    @AppStorage("sidebar.otherFoldersExpanded") private var otherFoldersExpanded = true
    @AppStorage("sidebar.favoriteFolders") private var favoriteFoldersRaw = ""

    private var favoritePaths: [String] {
        favoriteFoldersRaw.split(separator: "\n").map(String.init)
    }

    var body: some View {
        let looseFolders = store.projects().filter { projects.project(forPath: $0.path) == nil }
        let favorites = favoritePaths
        let favoriteFolders = favorites.compactMap { path in looseFolders.first { $0.path == path } }
        let otherFolders = looseFolders.filter { !favorites.contains($0.path) }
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
                    ProjectProgressRow(project: project)
                        .tag(SidebarItem.project(project.id))
                        .help(([abbreviatePath(project.directory.path)] + (project.workDirectoryPaths ?? []).map(abbreviateHome))
                            .joined(separator: "\n"))
                        .contextMenu { projectMenu(project) }
                }
                if projects.projects.isEmpty {
                    Text("+ 버튼으로 프로젝트를 만들거나, 기타 폴더를 오른쪽 클릭해 프로젝트로 만드세요")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("프로젝트")
                    Spacer()
                    Button("새 프로젝트", systemImage: "plus") { showNewProject = true }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("새 프로젝트")
                }
            }
            if !favoriteFolders.isEmpty {
                Section("즐겨찾기") {
                    ForEach(favoriteFolders) { folder in
                        folderRow(folder, icon: "star.fill")
                    }
                    .onMove { from, to in
                        var paths = favoriteFolders.map(\.path)
                        paths.move(fromOffsets: from, toOffset: to)
                        // 지금 목록에 없는 즐겨찾기(세션 기록이 사라진 폴더 등)는 뒤에 그대로 남긴다
                        favoriteFoldersRaw = (paths + favorites.filter { !paths.contains($0) }).joined(separator: "\n")
                    }
                }
            }
            Section("기타 폴더", isExpanded: $otherFoldersExpanded) {
                ForEach(otherFolders) { folder in
                    folderRow(folder, icon: "folder")
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let error = projects.loadError {
                Text(error).font(.caption).foregroundStyle(.red).padding(8)
            }
        }
        .sheet(isPresented: $showNewProject) {
            NewProjectSheet { id in selection = .project(id) }
        }
        .sheet(item: $renaming) { project in
            RenameProjectSheet(project: project)
        }
        .confirmationDialog("프로젝트를 삭제할까요?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { project in
            Button("삭제", role: .destructive) { delete(project) }
            Button("취소", role: .cancel) { deleting = nil }
        } message: { project in
            Text("\(project.name)\n\n목록에서 빼고 프로젝트 폴더(문서·계획·작업 기록)를 휴지통으로 옮깁니다. 작업 디렉터리의 소스코드와 세션 기록은 그대로 남습니다.")
        }
        .alert("오류", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    @ViewBuilder
    private func projectMenu(_ project: Project) -> some View {
        Button("이름 변경…") { renaming = project }
        Button("작업 디렉터리 추가…") {
            for path in pickFolders(message: "\(project.name)에 추가할 작업 디렉터리를 고르세요") {
                attempt { try projects.addWorkDirectory(URL(fileURLWithPath: path, isDirectory: true), to: project.id) }
            }
        }
        Button("Finder에서 프로젝트 폴더 열기") { projects.revealInFinder(project.directory) }
        Divider()
        Button("삭제…", role: .destructive) { deleting = project }
    }

    private func folderRow(_ folder: ProjectGroup, icon: String) -> some View {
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
            if icon == "star.fill" {
                Image(systemName: icon).foregroundStyle(.yellow)
            } else {
                Image(systemName: icon)
            }
        }
        .badge(folder.count)
        .tag(SidebarItem.folder(folder.id))
        .help(folder.path)
        .contextMenu { folderMenu(folder) }
    }

    private func toggleFavorite(_ folder: ProjectGroup) {
        var paths = favoritePaths
        if let i = paths.firstIndex(of: folder.path) { paths.remove(at: i) } else { paths.append(folder.path) }
        favoriteFoldersRaw = paths.joined(separator: "\n")
    }

    @ViewBuilder
    private func folderMenu(_ folder: ProjectGroup) -> some View {
        if favoritePaths.contains(folder.path) {
            Button("즐겨찾기에서 빼기") { toggleFavorite(folder) }
        } else {
            Button("즐겨찾기에 추가") { toggleFavorite(folder) }
        }
        Divider()
        Button("이 폴더로 프로젝트 만들기") { createProject(from: folder) }
        if !projects.projects.isEmpty {
            Menu("프로젝트에 추가") {
                ForEach(projects.projects) { project in
                    Button(project.name) {
                        attempt {
                            try projects.addWorkDirectory(URL(fileURLWithPath: folder.path, isDirectory: true), to: project.id)
                            selection = .project(project.id)
                        }
                    }
                }
            }
        }
        Button("Finder에서 보기") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.path)])
        }
    }

    /// 폴더 이름으로 프로젝트를 만들고 그 폴더를 작업 디렉터리로 넣는다.
    private func createProject(from folder: ProjectGroup) {
        attempt {
            let id = try projects.createProject(name: folder.name)
            try projects.addWorkDirectory(URL(fileURLWithPath: folder.path, isDirectory: true), to: id)
            selection = .project(id)
        }
    }

    private func delete(_ project: Project) {
        deleting = nil
        attempt {
            try projects.deleteProject(project.id)
            if selection == .project(project.id) { selection = .live }
        }
    }

    private func attempt(_ body: () throws -> Void) {
        do { try body() } catch { errorMessage = error.localizedDescription }
    }

    private func pickFolders(message: String) -> [String] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = message
        panel.prompt = "추가"
        guard panel.runModal() == .OK else { return [] }
        return panel.urls.map(\.path)
    }
}

extension ProjectStore {
    /// 작업 폴더가 속한 프로젝트. 여러 프로젝트의 작업 디렉터리에 걸치면 더 깊은(긴) 쪽.
    func project(forPath path: String?) -> Project? {
        guard let path else { return nil }
        var best: (project: Project, length: Int)?
        for project in projects {
            for dir in project.workDirectoryPaths ?? [] {
                let prefix = dir.hasSuffix("/") ? dir : dir + "/"
                guard path == dir || path.hasPrefix(prefix), dir.count > (best?.length ?? -1) else { continue }
                best = (project, dir.count)
            }
        }
        return best?.project
    }
}
