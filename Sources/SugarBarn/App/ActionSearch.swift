import AppKit
import FileCore
import SwiftUI

enum ActionSearchShortcut: String, CaseIterable, Codable, Identifiable {
    case commandShiftP = "⇧⌘P", commandOptionP = "⌥⌘P", controlOptionP = "⌃⌥P"
    var id: Self { self }
    var modifiers: EventModifiers {
        switch self {
        case .commandShiftP: [.command, .shift]
        case .commandOptionP: [.command, .option]
        case .controlOptionP: [.control, .option]
        }
    }
}

@MainActor
struct SearchableAction: Identifiable {
    let id: String
    let menu: String
    let command: FileCommand
    var aliases = ""
    var object: String {
        command.detail ?? ""
    }

    func matches(_ query: String) -> Bool {
        let tokens = query.split(whereSeparator: \.isWhitespace)
        let text = [command.title, menu, aliases, command.hint, object].joined(separator: " ")
        return tokens.allSatisfy { DirectoryReader.matches(text, query: String($0)) }
    }
}

extension Browser {
    func selectedPathsCommand(_ entries: [FileEntry], directory: URL?) -> FileCommand {
        FileCommand(title: "复制路径", icon: "link", reason: entries.isEmpty && directory == nil ? "当前无可用路径" : nil) {
            if !entries.isEmpty {
                guard self.check(entries) else { return }
                self.copyPaths(entries.map(\.url))
            } else if let directory { self.copyPaths([directory]) }
        }
    }

    func informationCommand(_ entries: [FileEntry]) -> FileCommand {
        FileCommand(title: "获取信息", icon: "info.circle", reason: entries.count == 1 ? nil : "请选择一个项目") {
            if let entry = entries.first, self.check([entry]) { self.info = entry }
        }
    }

    func searchableActions(includeContext: Bool = true, openWindow: OpenWindowAction? = nil) -> [SearchableAction] {
        let pane = pane
        let entries = pane.selected
        let remoteLocation = pane.remoteLocation
        let localViewIssue = remoteLocation == nil ? nil : "远程位置使用远程列表"
        let activePath = remoteLocation?.path.absolute ?? pane.location?.url.path
        let itemSummary = entries.count == 1 ? entries.first?.url.path : entries.isEmpty ? nil : "选区 · \(entries.count) 项"
        var result: [SearchableAction] = []

        func add(_ id: String, _ menu: String, _ command: FileCommand, _ aliases: String = "",
                 object: String? = nil, hint: String? = nil) {
            var command = command
            if let hint { command.hint = hint }
            if settings.shortcuts?[id] != nil { command.hint = settings.shortcut(for: id).label }
            if command.detail == nil { command.detail = object }
            result.append(SearchableAction(id: id, menu: menu, command: command, aliases: aliases))
        }

        func addMenu(_ object: MenuObject, _ parts: MenuParts, target: String, detail: String, excluding: Set<String> = []) {
            for command in parts.all {
                guard let key = command.key, !excluding.contains(key) else { continue }
                add("\(object)·\(target)·\(key)", object.rawValue + " → 右键菜单", command, object: detail)
            }
        }

        add("open", "文件操作", FileCommand(title: "打开", icon: "arrow.up.forward.app", hint: settings.keys.openHint,
                                          reason: entries.isEmpty ? "请先选择项目" : nil) { self.open(entries) }, object: itemSummary)
        add("preview", "文件操作", previewCommand(entries), "预览 快速查看 Quick Look", object: itemSummary)
        add("rename", "文件操作", renameCommand(entries, pane: pane), "改名 批量重命名", object: itemSummary)
        add("folder", "文件操作", createCommand(pane.directory, folder: true), object: activePath, hint: "⇧⌘N")
        add("text", "文件操作", createCommand(pane.directory, folder: false), object: activePath)
        add("copy", "文件操作", copyCommand(entries), object: itemSummary)
        add("cut", "文件操作", copyCommand(entries, cut: true, showsSource: pane.showsSource), object: itemSummary)
        add("paste", "文件操作", pasteCommand(pane.directory), object: activePath)
        add("collect", "文件操作", stackCommand(entries), "收集 暂存区", object: itemSummary)
        add("compress", "文件操作", archiveCommand(entries, in: pane), "压缩 ZIP TAR 7z", object: itemSummary)
        add("extract", "文件操作", archiveCommand(entries, in: pane, extracting: true), "展开 ZIP TAR 7z", object: itemSummary)
        add("share", "文件操作", shareCommand(entries), "发送 系统共享", object: itemSummary)
        add("copyAcross", "文件操作", transferCommand(.copy, pane: pane, entries: entries), "传输 双窗格")
        add("moveAcross", "文件操作", transferCommand(.move, pane: pane, entries: entries), "传输 双窗格")
        add("compare", "文件操作", compareCommand(), "差异 同步 单向更新 比较")
        add("directorySync", "文件操作", directorySyncCommand(), "目录 镜像 双向同步 冲突")
        add("diskSurvey", "文件操作", diskSurveyCommand(), "磁盘 占用 大文件 重复项 清理", object: activePath)
        add("gitStatus", "文件操作 → 开发者工具", gitStatusCommand(), "暂存 仓库 分支 工作树", object: activePath)
        add("externalDiff", "文件操作 → 开发者工具", externalDiffCommand(), "比较 差异 对比 diff FileMerge")
        add("checksum", "文件操作 → 开发者工具", checksumCommand(), "散列 哈希 SHA256 SHA512", object: itemSummary)
        add("trash", "文件操作", trashCommand(entries), "删除", object: itemSummary)

        add("path", "文件操作 → 位置", selectedPathsCommand(entries, directory: pane.directory),
            "复制完整路径 复制当前路径", object: itemSummary ?? activePath)
        add("info", "文件操作 → 位置", informationCommand(entries), "属性 元数据", object: itemSummary)
        add("conditionalSelect", "编辑", selectByConditionCommand(), "匹配 选取 前缀 扩展名", object: activePath)
        add("undo", "编辑", FileCommand(title: operations.undoAction?.title ?? "撤销文件操作", icon: "arrow.uturn.backward",
                                         hint: "⌥⌘Z", reason: operations.undoAction == nil ? "没有可撤销的文件操作"
                                            : operations.running || operations.undoing ? "另有文件任务正在处理" : nil) {
            self.operations.undo()
        })

        add("newTab", "文件", .init(title: "新建标签", icon: "plus.square", hint: "⌘T") { self.newTab() }, object: activePath)
        add("closeTab", "文件", .init(title: "关闭标签", icon: "xmark.square", hint: "⇧⌘W") { self.closeTab(self.tab) }, object: activePath)
        add("workspaces", "文件", .init(title: "工作区…", icon: "rectangle.on.rectangle") { self.showingWorkspaces = true }, "保存 恢复")
        add("newLibrary", "文件", .init(title: "新建资料库…", icon: "books.vertical") { self.editResourceLibrary() }, "项目资料库")

        add("dualBrowse", "视图", browseModeCommand(.dualBrowse, key: "dualBrowse"), "文件夹 两栏")
        add("directoryTree", "视图", browseModeCommand(.directoryTree, key: "directoryTree"), "文件夹 层级")
        add("list", "视图", .init(title: "详情列表", icon: "list.bullet", hint: "⌘1", reason: localViewIssue, selected: remoteLocation == nil && pane.viewMode == .details) { pane.viewMode = .details; self.focusOrReport(.files) })
        add("icons", "视图", .init(title: "图标视图", icon: "square.grid.2x2", hint: "⌘2", reason: localViewIssue, selected: remoteLocation == nil && pane.viewMode == .icons) { pane.viewMode = .icons; self.focusOrReport(.files) })
        add("columns", "视图", .init(title: "分栏视图", icon: "rectangle.split.3x1", hint: "⌘3", reason: localViewIssue, selected: remoteLocation == nil && pane.viewMode == .columns) {
            pane.viewMode = .columns; self.focusOrReport(.files)
        }, "列视图 层级")
        add("hidden", "视图", hiddenCommand())
        add("extensions", "视图", .init(title: "显示扩展名", icon: "doc.text", selected: settings.extensions) { self.library.settings.extensions.toggle() })
        add("checkboxes", "视图", .init(title: "项目复选框", icon: "checkmark.square", selected: settings.checkboxes) { self.library.settings.checkboxes.toggle() })
        add("split", "视图", .init(title: tab.split ? "关闭双窗格" : "打开双窗格", icon: "rectangle.split.2x1",
                                  hint: "⇧⌘D", selected: tab.split) { self.toggleSplit() }, "左右 并排 两栏")
        add("switchPane", "视图", .init(title: "切换活动窗格", icon: "arrow.left.arrow.right", hint: "⌥⇥",
                                       reason: tab.split ? nil : "需要双窗格") { self.switchPane() }, "焦点 左右 并排")
        add("stack", "视图", .init(title: "显示暂存区", icon: "tray.full", selected: bottom == .stack) { self.toggleStack() }, "收集")
        add("inspector", "视图", inspectorCommand(), "属性 标签 权限", object: itemSummary)
        add("workspaceModules", "视图", .init(title: "工作区模块布局…", icon: "rectangle.3.group") {
            self.editingWorkspaceModules = true
        }, "预览 信息 终端 工作区布局")
        add("terminal", "视图", terminalCommand(pane.directory, targeted: false), "终端 Shell 命令行", object: activePath)
        add("systemTerminal", "前往", systemTerminalCommand(pane.directory), "独立终端 Terminal", object: activePath)
        add("tasks", "视图", .init(title: "任务中心", icon: "list.bullet.rectangle") { self.showingTasks = true }, "传输队列 进度 重试")
        add("editMenus", "视图", .init(title: "自定右键菜单…", icon: "slider.horizontal.3") {
            self.customizeMenu(.file)
        }, "菜单设置 自定义")
        add("editToolbar", "显示", .init(title: "自定工具栏…", icon: "slider.horizontal.3") {
            self.showingToolbarEditor = true
        }, "工具栏设置 自定义")
        add("recentFiles", "前往", .init(title: "最近访问", icon: "clock") { self.showRecentFiles() }, "Spotlight 最近使用文件")
        add("back", "前往", .init(title: "后退", icon: "chevron.left", hint: "⌘[", reason: pane.canBack ? nil : "没有更早的位置") {
            self.stepHistory(backward: true)
        })
        add("forward", "前往", .init(title: "前进", icon: "chevron.right", hint: "⌘]", reason: pane.canForward ? nil : "没有更后的位置") {
            self.stepHistory(backward: false)
        })
        add("parent", "前往", .init(title: "向上", icon: "arrow.up",
                                   reason: canGoUp ? nil : "没有可用的上级目录") { self.goUp() }, "父目录")
        add("address", "前往", .init(title: "编辑地址", icon: "pencil.line", hint: settings.keys.addressHint) { self.focus(.address) }, "路径", object: activePath)
        add("search", "前往", .init(title: "搜索当前目录", icon: "magnifyingglass", hint: "⌘F",
                                   reason: pane.directory == nil && !pane.filtersCurrentItemsOnly ? "当前无可用目录" : nil) { self.focus(.search) }, object: activePath)
        add("advancedSearch", "前往", .init(title: "高级搜索…", icon: "line.3.horizontal.decrease.circle",
                                           reason: pane.resourceLibraryID != nil ? "请选择实际目录" : pane.directory == nil ? "当前无可用目录" : nil) {
            self.editAdvancedSearch()
        }, "搜索结果集 已保存搜索 标签 内容", object: activePath)
        add("pairRemote", "前往", pairRemoteCommand(), "双窗格 SSH SFTP 目录配对")
        add("actionSearch", "视图", .init(title: "查找操作…", icon: "magnifyingglass") { self.showingActionSearch = true })
        add("previousTab", "文件", .init(title: "上一个标签", icon: "chevron.left") { self.cycleTab(-1) })
        add("nextTab", "文件", .init(title: "下一个标签", icon: "chevron.right") { self.cycleTab(1) })
        add("focusSidebar", "前往", .init(title: "聚焦侧栏", icon: "sidebar.left") { self.focus(.sidebar) })
        add("focusFiles", "前往", .init(title: "聚焦文件列表", icon: "list.bullet") { self.focusOrReport(.files) })
        let visibleRemoteRows = remoteLocation == nil ? [] : pane.visibleRemoteRows(showHidden: settings.hidden)
        let canSelectAll = remoteLocation == nil ? !pane.rows.isEmpty : !visibleRemoteRows.isEmpty
        add("selectAll", "编辑", .init(title: "选择所有文件", icon: "checkmark.square", reason: canSelectAll ? nil : "当前无项目") {
            if remoteLocation != nil { pane.remoteSelection.formUnion(visibleRemoteRows.map(\.path)) }
            else { pane.selection.formUnion(pane.rows.map(\.id)) }
        })
        add("clearSearch", "前往", .init(title: "清除搜索", icon: "xmark.circle", reason: pane.hasSearch ? nil : "当前没有搜索") {
            pane.applySearch("")
        })
        add("refresh", "前往", .init(title: "刷新", icon: "arrow.clockwise", reason: pane.isHome ? "当前为主页" : nil) { pane.reload() })
        add("currentPath", "前往", .init(title: "复制完整地址", icon: "link",
                                      reason: editableAddress.isEmpty ? "当前无可用路径" : nil) { self.copyAddress() })
        add("addressLeaf", "前往", .init(title: "复制末级目录名", icon: "doc.on.doc",
                                      reason: addressLeaf.isEmpty ? "当前无可用路径" : nil) { self.copyText(self.addressLeaf) })
        add("pin", "前往", .init(title: "固定此目录", icon: "pin", reason: pane.directory == nil ? "当前无可用目录" : nil) {
            if let url = pane.directory { self.library.addQuickAccessFolder(url) }
        })
        add("addQuickAccess", "前往", .init(title: "增加到快速访问…", icon: "pin") {
            self.library.chooseQuickAccessFolder(startingAt: pane.directory)
        })
        add("previewModule", "视图", .init(title: "显示预览模块", icon: "eye",
            reason: workspaceModules.placement(of: .preview) == .none ? "当前未配置预览模块" : nil) {
            if self.isWorkspaceModuleVisible(.preview) { self.hideWorkspaceModule(.preview) }
            else { self.hiddenWorkspaceModules.remove(.preview) }
        })
        add("manageRemoteActions", "文件操作 → 远程动作",
            .init(title: "管理远程动作…", icon: "list.bullet") { self.showingRemoteActions = true }, "SFTP SCP 自动化")
        guard includeContext else { return result }
        for action in library.remoteActions {
            add("remoteAction.\(action.id)", "文件操作 → 远程动作",
                .init(title: action.name, icon: "arrow.left.arrow.right") { self.remoteActionPreview = action }, "SFTP SCP 自动化")
        }
        for workspace in library.namedWorkspaces {
            add("workspace.\(workspace.id)", "文件 → 打开工作区", .init(title: workspace.name, icon: "rectangle.on.rectangle") {
                guard let current = self.library.namedWorkspaces.first(where: { $0.id == workspace.id }) else { return }
                self.openWorkspace(current)
            }, "恢复工作区")
        }
        for collection in library.resourceLibraries {
            addMenu(.resourceLibrary, resourceLibraryMenu(collection), target: collection.id.uuidString, detail: collection.name)
        }
        for targetTab in [tab] + tabs.filter({ $0.id != activeID }) {
            addMenu(.tab, tabCommands(targetTab, open: openWindow), target: targetTab.id.uuidString, detail: targetTab.label,
                    excluding: targetTab.id == activeID ? ["closeTab"] : [])
        }
        if bottom == .stack {
            for item in operations.stack {
                addMenu(.stack, stackMenu(item), target: item.id.uuidString, detail: item.location.url.path)
            }
        }
        addMenu(.location, quickAccessControls, target: "quickAccess", detail: "快速访问", excluding: ["addQuickAccess"])
        let controls = Set(quickAccessControls.primary.compactMap(\.key))
        for item in library.visibleQuickAccessItems {
            addMenu(.location, quickAccessMenu(item), target: "pin·" + item.id, detail: item.url?.path ?? item.name,
                    excluding: controls)
        }
        for volume in library.knownVolumes {
            addMenu(.location, volumeMenu(volume), target: "local·" + volume.id, detail: volume.url.path)
        }
        for volume in library.networkVolumes {
            addMenu(.location, volumeMenu(volume, network: true), target: "network·" + volume.id, detail: volume.url.path)
        }
        if let remoteLocation {
            let (object, parts) = remoteContextCommands(pane: pane, location: remoteLocation, selection: pane.remoteSelection)
            let detail = pane.remoteSelection.count == 1 ? pane.remoteSelection.first?.absolute
                : pane.remoteSelection.isEmpty ? remoteLocation.path.absolute : "选区 · \(pane.remoteSelection.count) 项"
            addMenu(object, parts, target: "current", detail: detail ?? remoteLocation.path.absolute)
            return result
        }
        if pane.resourceLibraryID == nil, let path = pane.directory {
            for segment in breadcrumbSegments(path).dropLast() {
                addMenu(.breadcrumb, breadcrumbMenu(segment), target: segment.path, detail: segment.path)
            }
        }
        if !entries.isEmpty {
            let ids = Set(result.map(\.id))
            addMenu(.background, contextCommands(pane: pane, entries: []).1, target: "current", detail: activePath ?? "", excluding: ids)
        }
        if pane.viewMode != .icons, !pane.isHome {
            addMenu(.column, columnMenu(pane), target: "current", detail: activePath ?? "",
                    excluding: Set((sortCommands(pane) + groupCommands(pane)).compactMap(\.key)))
        }
        let (object, contextual) = contextCommands(pane: pane, entries: entries)
        for command in contextual.all {
            guard let key = command.key else { continue }
            let id = "context.\(key)"
            let namesDifferentTargets = entries.count == 1 && entries.first?.browsable == true
                && ["paste", "newTab", "terminal", "systemTerminal"].contains(key)
            guard !result.contains(where: { $0.id == id }),
                  namesDifferentTargets || !result.contains(where: { $0.id == key }) else { continue }
            add(id, object.rawValue + " → 右键菜单", command, object: itemSummary ?? activePath)
        }
        return result
    }

    func runSearchedAction(_ id: String) {
        searchedActionID = id
        showingActionSearch = false
    }

    func finishActionSearch(openWindow: OpenWindowAction) {
        guard let id = searchedActionID else { return }
        searchedActionID = nil
        if let action = searchableActions(openWindow: openWindow).first(where: { $0.id == id }), action.command.enabled { action.command.perform() }
    }
}
