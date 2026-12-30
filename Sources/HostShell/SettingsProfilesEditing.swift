import AppKit

/// One change the Profiles pane makes, as the Settings window's undo manager holds it (ofs-ml8.26): the profile map's
/// entries and the stored tool switches it changes, each with what it was before and what it is after. Undo applies the
/// same change reversed, and redo the change again, through `ProfilesSettingsPane.apply(_:)`, the path the change took
/// the first time, so each writes profiles.json and settings.json at once.
struct ProfilesPaneChange: Equatable, Sendable {
    /// The action names the undo manager shows ("Undo Remove Folder" in the tables' context menu).
    enum Name {
        static let addFolder = "Add Folder"
        static let addFolders = "Add Folders"
        static let removeFolder = "Remove Folder"
        /// A folder given a profile that exists already (another folder, a session or stored switches use its name), or
        /// a profile when its entry had none.
        static let changeProfile = "Change Profile"
        /// A folder's profile given a name nothing else uses; its switches go with it.
        static let renameProfile = "Rename Profile"

        /// "Turn Off Evaluate", "Turn On Evaluate".
        static func toolSwitch(_ tool: String, on: Bool) -> String {
            "Turn \(on ? "On" : "Off") \(tool)"
        }
    }

    /// One folder's entry in the map; nil when the map has no entry for the folder.
    struct Folder: Equatable, Sendable {
        var folder: String
        var before: SettingsProfiles.MapRow?
        var after: SettingsProfiles.MapRow?
    }

    /// One profile's stored switches; nil when settings.json has no entry for it (every tool allowed).
    struct Switches: Equatable, Sendable {
        var storeKey: String
        var before: ProfileToolSettings?
        var after: ProfileToolSettings?
    }

    var actionName: String
    var folders: [Folder] = []
    var switches: [Switches] = []
    /// What the pane says when the change is made or redone, beyond what the tables show.
    var notice: String?
    /// What it says when the change is undone.
    var noticeWhenUndone: String?

    /// The same change in the other direction, as undo applies it.
    var reversed: ProfilesPaneChange {
        ProfilesPaneChange(
            actionName: actionName,
            folders: folders.map { Folder(folder: $0.folder, before: $0.after, after: $0.before) },
            switches: switches.map { Switches(storeKey: $0.storeKey, before: $0.after, after: $0.before) },
            notice: noticeWhenUndone, noticeWhenUndone: notice)
    }
}

// MARK: Applying a change, and its undo

extension ProfilesSettingsPane {
    /// How a change reaches `apply(_:)`: made in the pane, or undone or redone by the window's undo manager.
    enum ChangeKind {
        case change, undo, redo
    }

    /// Applies `change` and, when it was applied, registers its reversal with the window's undo manager under the change's
    /// action name: one step, whether the person made it, undid it or redid it. A change that could not be applied
    /// registers nothing, so a step whose undo fails leaves both stacks, and the pane says why.
    @discardableResult
    func perform(_ change: ProfilesPaneChange) -> Bool {
        guard apply(change) else { return false }
        guard let undoManager else { return true }
        // A step the person makes is a group of its own; an undo or redo registers in the group the manager opened for it.
        let grouped = !undoManager.isUndoing && !undoManager.isRedoing
        if grouped { undoManager.beginUndoGrouping() }
        let reversal = change.reversed
        undoManager.registerUndo(withTarget: self) { pane in
            MainActor.assumeIsolated { _ = pane.perform(reversal) }
        }
        undoManager.setActionName(change.actionName)
        if grouped { undoManager.endUndoGrouping() }
        return true
    }

    /// Applies `change` if the files still hold what it starts from: each folder's entry in profiles.json as `before`
    /// says (read again now, through the source), and each profile's stored switches. The map is written first, through
    /// the source's `saveMap` with the file's other entries as they are now, then the switches, through the store; then
    /// the tables refresh and the first folder the change leaves in the map is selected.
    ///
    /// When the files no longer hold what the change starts from (an entry changed by hand, a map that can no longer be
    /// used), or the map cannot be written, nothing is written, the tables show the files as they are, and the pane says
    /// why. Switches that cannot be written still apply in memory until Offstage quits, as every setting does.
    func apply(_ change: ProfilesPaneChange) -> Bool {
        let kind: ChangeKind = undoManager?.isUndoing == true ? .undo : undoManager?.isRedoing == true ? .redo : .change
        var current: SettingsProfiles.Map?
        if !change.folders.isEmpty {
            guard let source else { return false }
            current = source.map()
        }
        if let conflict = current.flatMap({ Self.mapConflict(change.folders, in: $0) }) ?? switchConflict(change.switches) {
            show(notice: nil)
            SettingsLayout.show(Self.refusal(kind, change.actionName, conflict), in: problem)
            log("settings: \(Self.word(kind))\(change.actionName) refused: the files changed since")
            refresh()
            return false
        }
        if let current, let source {
            let rows = Self.rows(current.rows, applying: change.folders)
            do {
                try source.saveMap(rows)
            } catch {
                show(notice: nil)
                SettingsLayout.show(Self.writeFailure(kind, change.actionName, error), in: problem)
                log("settings: cannot save the profile map: \(error)")
                refresh()
                return false
            }
            log("settings: \(Self.word(kind))\(change.actionName): profile map saved, \(rows.count) entries")
        }
        var saveProblem: String?
        if !change.switches.isEmpty {
            do {
                try store.update { settings in
                    for switches in change.switches { settings.profiles[switches.storeKey] = switches.after }
                }
                log("settings: \(Self.word(kind))\(change.actionName): tool switches saved for \(change.switches.count) profiles")
            } catch {
                saveProblem = "Offstage couldn't save this setting (\(error)). It applies until Offstage quits."
                log("settings: cannot save a tool switch: \(error)")
            }
        }
        SettingsLayout.show(saveProblem, in: problem)
        show(notice: change.notice)
        refresh()
        if !change.folders.isEmpty {
            select(folders: change.folders.filter { $0.after != nil }.map(\.folder))
        }
        return true
    }

    /// Shows `text` on the notice line, or hides the line for nil.
    func show(notice text: String?) {
        SettingsLayout.show(text, in: notice)
    }

    /// `rows` with each folder's entry as `folders` says after: replaced where it is, removed, or added at the end.
    static func rows(_ rows: [SettingsProfiles.MapRow], applying folders: [ProfilesPaneChange.Folder]) -> [SettingsProfiles.MapRow] {
        var result = rows
        for change in folders {
            let index = result.firstIndex { $0.folder == change.folder }
            switch (index, change.after) {
            case let (index?, row?): result[index] = row
            case let (index?, nil): result.remove(at: index)
            case let (nil, row?): result.append(row)
            case (nil, nil): break
            }
        }
        return result
    }

    /// What keeps `folders` from applying to `map`, in words, or nil when each folder's entry is as its `before` says.
    static func mapConflict(_ folders: [ProfilesPaneChange.Folder], in map: SettingsProfiles.Map) -> String? {
        guard map.lockedReason == nil else { return "the profile map can't be used now" }
        for change in folders {
            let now = map.rows.first { $0.folder == change.folder }
            guard now != change.before else { continue }
            let what = switch (change.before, now) {
            case (nil, _): "\(change.folder) is in it now"
            case (_, nil): "\(change.folder) is no longer in it"
            case (_, let now?):
                now.profile.map { "\(change.folder) has the profile \($0) now" } ?? "\(change.folder) has another profile now"
            }
            return "the profile map has changed (\(what))"
        }
        return nil
    }

    /// What keeps `switches` from applying to the stored switches, in words, or nil when each profile's are as `before`
    /// says.
    func switchConflict(_ switches: [ProfilesPaneChange.Switches]) -> String? {
        let stored = store.current.profiles
        guard let changed = switches.first(where: { stored[$0.storeKey] != $0.before }) else { return nil }
        return "the tool switches of \(changed.before?.name ?? changed.after?.name ?? "a profile") have changed"
    }

    static func refusal(_ kind: ChangeKind, _ actionName: String, _ conflict: String) -> String {
        switch kind {
        case .change: "Offstage couldn't make this change: \(conflict). Nothing was changed; the lists now show the files as they are."
        case .undo: "Offstage couldn't undo \(actionName): \(conflict). Nothing was changed."
        case .redo: "Offstage couldn't redo \(actionName): \(conflict). Nothing was changed."
        }
    }

    static func writeFailure(_ kind: ChangeKind, _ actionName: String, _ error: any Error) -> String {
        switch kind {
        case .change: "Offstage couldn't change the profile map (\(error))."
        case .undo: "Offstage couldn't undo \(actionName): the profile map couldn't be written (\(error)). Nothing was changed."
        case .redo: "Offstage couldn't redo \(actionName): the profile map couldn't be written (\(error)). Nothing was changed."
        }
    }

    /// The log's prefix for an undo or a redo.
    private static func word(_ kind: ChangeKind) -> String {
        switch kind {
        case .change: ""
        case .undo: "undo "
        case .redo: "redo "
        }
    }
}

// MARK: Adding folders, by + or by a drop

extension ProfilesSettingsPane {
    /// Adds each of `folders` (map keys: an absolute path, or one starting with `~/`) with a profile named after it, in one
    /// step ("Add Folder", or "Add Folders" for several), as + and a drop both do. A folder the map lists already, under
    /// any spelling of its path, is not added again: the notice line names it, and it is selected when nothing was added.
    /// Returns how many folders were added.
    @discardableResult
    func add(folders: [String]) -> Int {
        guard let source, canEditMap else { return 0 }
        let current = source.map()
        guard current.lockedReason == nil else {
            refresh()
            return 0
        }
        var added: [ProfilesPaneChange.Folder] = []
        var listed: [String] = []
        for folder in folders {
            if let row = current.rows.first(where: { Self.sameFolder($0.folder, folder) }) {
                if !listed.contains(row.folder) { listed.append(row.folder) }
            } else if !added.contains(where: { Self.sameFolder($0.folder, folder) }) {
                let name = source.validateName(Self.suggestedName(forFolder: folder)) ?? "profile"
                added.append(.init(folder: folder, before: nil, after: .init(folder: folder, profile: name)))
            }
        }
        let listedNotice = Self.alreadyListed(listed)
        guard !added.isEmpty else {
            refresh()
            SettingsLayout.show(nil, in: problem)
            show(notice: listedNotice)
            select(folders: listed)
            return 0
        }
        let name = added.count == 1 ? ProfilesPaneChange.Name.addFolder : ProfilesPaneChange.Name.addFolders
        guard perform(ProfilesPaneChange(actionName: name, folders: added)) else { return 0 }
        if let listedNotice { show(notice: listedNotice) }
        return added.count
    }

    /// The notice for folders a drop or + found in the map already, or nil for none.
    static func alreadyListed(_ folders: [String]) -> String? {
        switch folders.count {
        case 0: nil
        case 1: "\(folders[0]) is already in the list."
        default: "Already in the list: \(folders.joined(separator: ", "))."
        }
    }

    /// Whether two map keys name the same folder: `~` expanded, then the path resolved on disk as far as `realpath(3)`
    /// can (symbolic links, `..`, a trailing `/`, the on-disk spelling of each name), or else lexically for a folder
    /// that does not exist. The profile map's own comparison (MCPHost's `CanonicalFolder`) goes further; this one is
    /// for telling the person a folder is listed already.
    static func sameFolder(_ first: String, _ second: String) -> Bool {
        func standard(_ key: String) -> String {
            let path = ((key as NSString).expandingTildeInPath as NSString).standardizingPath
            guard let resolved = realpath(path, nil) else { return path }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return standard(first) == standard(second)
    }

    // MARK: The drop

    /// The operation a drag onto `tableView` gets: none (no highlight, and the drag image slides back) unless it is the map
    /// table, the map can be changed, and every item dragged is a folder (`droppedFolders(in:)`); otherwise copy, or the
    /// first of link and generic the drag's source allows.
    func dragOperation(for info: any NSDraggingInfo, on tableView: NSTableView) -> NSDragOperation {
        guard tableView === mapTable, canEditMap, Self.droppedFolders(in: info.draggingPasteboard) != nil else { return [] }
        let allowed = info.draggingSourceOperationMask
        return [NSDragOperation.copy, .link, .generic].first { allowed.contains($0) } ?? []
    }

    /// Adds the folders a drop carries as + adds a chosen one, all in one step, and tells VoiceOver what happened. False,
    /// with nothing changed, when the drag holds anything but folders or nothing could be added.
    func acceptDrop(_ pasteboard: NSPasteboard) -> Bool {
        guard canEditMap, let folders = Self.droppedFolders(in: pasteboard) else { return false }
        let count = add(folders: folders.map { ($0.path as NSString).abbreviatingWithTildeInPath })
        let outcome = count == 0 ? nil : count == 1 ? "Added 1 folder." : "Added \(count) folders."
        let lines = [outcome, notice.isHidden ? nil : notice.stringValue, problem.isHidden ? nil : problem.stringValue]
        announce(lines.compactMap { $0 }.joined(separator: " "), mapTable)
        return count > 0
    }

    /// The folders `pasteboard` carries as file URLs, or nil unless every item is one. A file, a package (an app, a
    /// bundle, as the folder chooser treats them), a path that is not on disk, or an item that is not a file at all (text,
    /// a web address) refuses the whole drag, since the chooser offers folders only.
    static func droppedFolders(in pasteboard: NSPasteboard) -> [URL]? {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else { return nil }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard urls.count == items.count else { return nil }
        let folders = urls.map { ($0 as NSURL).filePathURL ?? $0 }
        return folders.allSatisfy(isFolder) ? folders : nil
    }

    /// Whether `url` is a folder on disk, through a symbolic link too, and not a package.
    static func isFolder(_ url: URL) -> Bool {
        guard let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else {
            return false
        }
        return values.isDirectory == true && values.isPackage != true
    }

    /// Asks VoiceOver to say `text`, while the window is on screen: a drop's outcome is otherwise only seen.
    static func announceToVoiceOver(_ text: String, from element: NSView) {
        guard !text.isEmpty, element.window?.isVisible == true else { return }
        NSAccessibility.post(element: element, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

// MARK: Renaming a profile keeps its switches (ofs-m15)

extension ProfilesSettingsPane {
    /// The step that gives `entry`'s folder the profile `name`, with what it does to the stored tool switches, which are
    /// keyed by the profile's identity and so by its name:
    ///
    /// - When nothing else uses `name` (no other folder in the map, no session, no stored switches of its own), the
    ///   folder's profile is renamed ("Rename Profile") and its stored switches go with it to the new name.
    /// - When something does, the folder joins that profile and shares its logins and switches ("Change Profile"): the
    ///   profile keeps its switches, and the folder's old ones do not carry over. When that changes what the folder's
    ///   sessions may do, the notice line says so.
    /// - Either way the old name keeps its switches while another folder or a session still uses it (a session keeps the
    ///   profile it attached with until it reconnects); otherwise they are removed.
    ///
    /// Undo restores the old name and the switches of both names as they were.
    func renameChange(of entry: SettingsProfiles.MapRow, to name: String) -> ProfilesPaneChange {
        var change = ProfilesPaneChange(
            actionName: ProfilesPaneChange.Name.renameProfile,
            folders: [.init(folder: entry.folder, before: entry, after: .init(folder: entry.folder, profile: name))])
        guard let source else { return change }
        guard let oldName = entry.profile.flatMap(source.validateName) else {
            change.actionName = ProfilesPaneChange.Name.changeProfile
            return change
        }
        guard oldName != name else { return change }
        let settings = store.current
        let listed = source.profiles()
        let otherNames = source.map().rows.filter { $0.folder != entry.folder }.compactMap { $0.profile.flatMap(source.validateName) }
        let oldKey = source.storeKey(oldName), newKey = source.storeKey(name)
        let usedBySession = { (storeKey: String) in listed.contains { $0.storeKey == storeKey && $0.isUsedBySession } }
        if otherNames.contains(name) || usedBySession(newKey) || settings.profiles[newKey] != nil {
            change.actionName = ProfilesPaneChange.Name.changeProfile
            let had = settings.allowsEvaluate(storeKey: oldKey), has = settings.allowsEvaluate(storeKey: newKey)
            if had != has {
                change.notice = "\(entry.folder) now uses the profile \(name), which keeps its own tool switches "
                    + "(\(Self.switchWords(allowsEvaluate: has))). The switches it had as \(oldName) "
                    + "(\(Self.switchWords(allowsEvaluate: had))) were not carried over."
            }
        } else if var carried = settings.profiles[oldKey] {
            carried.name = name
            change.switches.append(.init(storeKey: newKey, before: nil, after: carried))
        }
        if !otherNames.contains(oldName), !usedBySession(oldKey), let old = settings.profiles[oldKey] {
            change.switches.append(.init(storeKey: oldKey, before: old, after: nil))
        }
        return change
    }

    /// A profile's switches in the Tools table's words.
    static func switchWords(allowsEvaluate: Bool) -> String {
        allowsEvaluate ? "Evaluate on" : "Evaluate off"
    }
}
