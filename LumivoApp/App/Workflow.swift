import CameraCore
import CryptoKit
import Foundation
import TransferCore
import TransferStore

extension Library {
  var folders: [SourceFolder] { directory.folders }
  var media: [MediaItem] { directory.media }
  var visibleItems: [MediaItem] { showPreviouslySynced ? media : directory.newMedia }
  var newItemCount: Int { directory.newMedia.count }
  var canNavigateBack: Bool { !currentFolderPath.isEmpty }
  var currentFolderName: String {
    if let folder = labFolder { return folder.number.map { "文件夹 \($0)" } ?? "当前页" }
    return currentFolderPath.split(separator: "/").last.map(String.init) ?? session?.model ?? "相机"
  }
  var pageOnly: Bool { labFolder != nil && labFolder?.number == nil }
  var scopeDescription: String {
    if let folder = labFolder {
      if folder.number == nil { return "文件夹编号未知，仅显示当前页" }
      if let galleryTotal { return "\(currentFolderName) · 共 \(galleryTotal) 项" }
    }
    return "仅当前文件夹 · \(currentFolderName)"
  }
  var currentFolderBreadcrumb: String {
    if pageOnly { return "无法识别文件夹编号" }
    if labFolder != nil, let galleryTotal { return "共 \(galleryTotal) 项" }
    return canNavigateBack ? currentFolderPath.replacingOccurrences(of: "/", with: "  ›  ") : "相机根目录"
  }
  var isPreparingDownloadIndex: Bool { indexTask != nil }
  var hasCompleteDownloadIndex: Bool {
    session != nil && galleryIssue == nil && next == nil && !isPreparingDownloadIndex
      && (galleryTotal == nil || galleryTotal == assets.count)
  }
  var downloadScopeItems: [MediaItem] {
    // The Lab driver exposes only the active folder. A real hierarchical
    // source may include children, as in CamSync, never sibling directories.
    hasCompleteDownloadIndex ? directory.recursive : media
  }
  private var filtered: [MediaItem] {
    downloadFormatFilter == .all ? downloadScopeItems : downloadScopeItems.filter(downloadFormatFilter.matches)
  }
  var downloadCounts: MediaCounts { hasCompleteDownloadIndex ? directory.recursiveCounts : directory.counts }
  var downloadScopeCount: Int { downloadFormatFilter.count(in: downloadCounts) }
  var downloadScopeNewCount: Int { downloadFormatFilter.count(in: downloadCounts, onlyNew: true) }
  func downloadCount(since date: Date) -> Int {
    let format = downloadFormatFilter
    return downloadScopeItems.lazy.filter { $0.createdAt >= date && !$0.synced && format.matches($0) }.count
  }
  func hasDownloadEligible(since date: Date) -> Bool {
    let format = downloadFormatFilter
    return downloadScopeItems.contains { $0.createdAt >= date && format.matches($0) }
  }

  func resetWorkflow() {
    completedIndex = nil
    indexPreview = nil
    catalog = []
    directory = SourceDirectory()
    settings = DeviceSettings()
    currentFolderPath = ""
    downloadFormatFilter = .all
    showPreviouslySynced = false
    completionMessage = nil
    current = []
    interruptions = 0
  }

  func refreshProfiles() async {
    guard let store else { return }
    do {
      profiles = try await store.configurations(key: "settings").compactMap { id, data in
        guard let value = try? JSONDecoder().decode(DeviceSettings.self, from: data),
              let name = value.model else { return nil }
        return CameraProfile(id: id, model: name, lastConnectedAt: value.lastConnectedAt)
      }.sorted { $0.lastConnectedAt > $1.lastConnectedAt }
    } catch { notice = tr("历史设备读取失败", "Unable to read camera history") }
  }

  func removeProfile(_ profile: CameraProfile) async {
    guard let store, !running, !busy, !updatingHistory else { return }
    busy = true
    defer { busy = false }
    do {
      try await store.clearHistory(device: profile.id, removeProfile: true)
      if session?.id == profile.id {
        busy = false
        disconnect()
      }
      replaceHistory(try await store.all())
      await refreshProfiles()
    } catch Fault.busy {
      notice = tr("请先处理这台相机的未完成任务和待核对记录。", "Resolve pending transfers and unconfirmed saves first.")
    } catch { notice = tr("设备记录删除失败", "Could not remove camera history") }
  }

  func restoreWorkflow() async {
    guard let session, let store else { return }
    do {
      if let data = try await store.configuration(device: session.id, key: "settings") {
        settings = try JSONDecoder().decode(DeviceSettings.self, from: data)
      }
      interruptions = try await store.interruptions(device: session.id)
      settings.model = session.model
      settings.lastConnectedAt = Date()
      currentFolderPath = labFolder == nil ? settings.lastSourceFolderPath ?? "" : ""
      try await persistSettings()
      await refreshProfiles()
      if let target = settings.destination { try await adoptLegacyReceipts(for: target) }
    } catch { notice = tr("读取同步设置失败", "Cannot restore sync settings") }
    refreshCatalog()
  }

  func persistSettings() async throws {
    guard let session, let store else { throw Fault.disconnected }
    try await store.configure(device: session.id, key: "settings", value: JSONEncoder().encode(settings))
  }

  func refreshCatalog(appendedFrom prior: Int = 0) {
    guard let session else { return }
    let target = settings.destination
    let kind: Destination = target?.kind == .photoLibrary ? .photos : .files
    let key = try? target?.ledgerID()
    var start = 0
    if let cached = completedIndex, cached.device == session.id,
       cached.scope == session.scope, cached.target == key {
      start = min(prior, catalog.count)
    } else if let key {
      let index = ImportIndex(items, session: session, destination: kind, onlyNew: true,
                              targetID: key, completedOnly: true)
      completedIndex = (session.id, session.scope, key, index)
    } else {
      if completedIndex == nil { start = min(prior, catalog.count) }
      completedIndex = nil
    }
    let index = completedIndex?.index
    var updated = catalog
    for i in start..<updated.count {
      let file = updated[i]
      let synced = index?.excludes(file.asset, file.resource) == true
      if file.synced != synced { updated[i].synced = synced }
    }
    updated.sort {
      if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
      return $0.fileName < $1.fileName
    }
    catalog = updated
    directory = SourceDirectory(updated, path: currentFolderPath)
  }

  private func navigate(_ path: String) async {
    guard !running, !busy else { return }
    selection = []
    currentFolderPath = path
    settings.lastSourceFolderPath = path
    directory = SourceDirectory(catalog, path: path)
    do { try await persistSettings() } catch { notice = "目录偏好保存失败" }
  }
  func openFolder(_ folder: SourceFolder) async { await navigate(folder.relativePath) }
  func navigateToParentFolder() async {
    await navigate(currentFolderPath.split(separator: "/").dropLast().joined(separator: "/"))
  }

  private func countIndex() async -> LabCountIndex? {
    guard let folder = labFolder, let number = folder.number, let total = galleryTotal,
      let session, let store, galleryIssue == nil else { return nil }
    let target = settings.destination
    let destination: Destination = target?.kind == .photoLibrary ? .photos : .files
    let key = try? target?.ledgerID()
    let history = items
    let saved = try? await store.configuration(device: session.id, key: LabCountIndex.key(number))
    // Decoding the previous folder and matching its receipts must not
    // block presentation of the download menu.
    return await Task.detached(priority: .userInitiated) {
      LabCountIndex(number: number, end: folder.active.id, total: total, saved: saved,
                    session: session, history: history, destination: destination, target: key) {
        Data(SHA256.hash(data: $0))
      }
    }.value
  }

  private func updateCountPreview(_ counter: inout LabCountIndex?) {
    guard let offset = counter?.loaded, offset < assets.count else { return }
    counter?.append(assets[offset...])
    guard let counter else { return }
    let estimate = counter.estimate
    if indexPreview?.estimated != (estimate != nil) {
      bluetooth.trace("camera.gallery.count.preview estimated=\(estimate != nil) loaded=\(assets.count)")
    }
    indexPreview = (estimate ?? counter.verified, estimate != nil)
  }

  func prepareDownloadIndex() async {
    guard !Task.isCancelled, !hasCompleteDownloadIndex, !busy, !running,
      let session, !isPreparingDownloadIndex, next != nil || galleryIssue != nil else { return }
    busy = true
    phase = "browsing"
    let prior = catalog.count
    bluetooth.trace("camera.gallery.scan.begin loaded=\(assets.count) total=\(galleryTotal ?? 0)")
    let task = Task {
      do {
        var counter = await countIndex()
        try Task.checkCancellation()
        guard self.session?.scope == session.scope else { throw CancellationError() }
        updateCountPreview(&counter)
        while next != nil || galleryIssue != nil {
          try Task.checkCancellation()
          try await page(indexing: true)
          try Task.checkCancellation()
          guard self.session?.scope == session.scope else { throw CancellationError() }
          updateCountPreview(&counter)
        }
        phase = "ready"
        if let number = labFolder?.number, galleryTotal == assets.count, let store,
           let data = counter?.completedSnapshot() {
          try? await store.configure(device: session.id, key: LabCountIndex.key(number), value: data)
        }
      } catch {
        if Task.isCancelled || error is CancellationError {
          phase = galleryIssue == nil ? "ready" : "galleryBlocked"
        } else {
          phase = "galleryBlocked"
          galleryIssue = tr("目录扫描中断，已保留读取进度。", "Directory scan interrupted. Progress was retained.")
        }
      }
    }
    indexTask = task
    await task.value
    indexPreview = nil
    indexTask = nil
    busy = false
    refreshCatalog(appendedFrom: prior)
    let state = hasCompleteDownloadIndex ? "complete" : task.isCancelled ? "paused" : "incomplete"
    bluetooth.trace("camera.gallery.scan.\(state) loaded=\(assets.count)")
  }
  func cancelDownloadIndex() { indexTask?.cancel() }

  func toggleSelection(_ file: MediaItem) {
    if !selection.insert(file.id).inserted { selection.remove(file.id) }
  }
  func selectAll(_ files: [MediaItem]) {
    let ids = Set(files.map(\.id))
    if ids.isSubset(of: selection) { selection.subtract(ids) } else { selection.formUnion(ids) }
  }

  func fileDestination(for url: URL) throws -> FileDestination {
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    return FileDestination(bookmark: bookmark, displayName: url.lastPathComponent,
                           identity: SyncDestination.folderIdentity(url))
  }
  func photoCollections(inFolder id: String?) async throws -> [PhotoCollectionNode] {
    #if targetEnvironment(simulator)
    if session?.id == "fixture-v1", ProcessInfo.processInfo.arguments.contains("-LumivoTestFolder") { return [] }
    #endif
    return try await photoLibrary.collections(inFolder: id)
  }
  func createPhotoAlbum(named name: String, inFolder id: String?) async throws -> PhotoCollectionNode {
    try await photoLibrary.createAlbum(named: name, inFolder: id)
  }
  func createPhotoFolder(named name: String, inFolder id: String?) async throws -> PhotoCollectionNode {
    try await photoLibrary.createFolder(named: name, inFolder: id)
  }
  func setVerification(_ enabled: Bool) async {
    settings.verifyAfterCopy = enabled
    do { try await persistSettings() } catch { notice = "无法保存校验设置" }
  }

  func chooseDestination(_ target: SyncDestination) async throws {
    guard let session, let store, !running, !busy else { throw Fault.busy }
    busy = true
    defer { busy = false }
    switch target {
    case .photoLibrary(let album):
      try await photoLibrary.validate(album)
    case .files(let folder):
      try await Task.detached { try folder.validate() }.value
    }
    let key = try target.ledgerID()
    try await store.configure(device: session.id, key: key, value: JSONEncoder().encode(target))
    try await adoptLegacyReceipts(for: target)
    var updated = settings
    updated.destination = target
    try await store.configure(device: session.id, key: "settings", value: JSONEncoder().encode(updated))
    settings = updated
    refreshCatalog()
  }

  // Only migrate old generic .files / .photos successes with positive evidence
  // that this particular target already contains the exported original.
  private func adoptLegacyReceipts(for target: SyncDestination) async throws {
    guard let session, let store, let root else { return }
    let legacy = items.filter { $0.device == session.id && $0.targetID == nil && $0.state == .completed }
    guard !legacy.isEmpty else { return }
    let key = try target.ledgerID()
    var matches: [Item]
    switch target {
    case .photoLibrary(let album):
      let candidates = legacy.filter { $0.destination == .photos }
      let ids = await photoLibrary.verifiedIdentifiers(in: album.albumIdentifier, candidates: Set(candidates.compactMap(\.photoID)))
      matches = candidates.filter { $0.photoID.map(ids.contains) == true }
    case .files(let folder):
      guard folder.bookmark.isEmpty else { return }
      matches = try await Task.detached {
        let base = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        return legacy.filter { item in
          guard item.destination == .files, let hash = item.sha else { return false }
          let url = base.appendingPathComponent(item.path(root).lastPathComponent)
          return fileSize(url) == item.done && (try? digest(file: url)) == hash
        }
      }.value
    }
    guard !matches.isEmpty else { return }
    for i in matches.indices {
      matches[i].targetID = key
      matches[i].targetName = target.displayName
      if matches[i].destination == .files { matches[i].fileReceipt = matches[i].path(root).lastPathComponent }
    }
    try await store.save(matches)
    applyUpdates(matches)
  }

  func inspectReceipt(_ item: Item) async {
    guard let root, item.state == .importUnknown, item.destination == .photos else { return }
    let sidecar = item.path(root).appendingPathExtension("photo")
    guard let id = try? String(contentsOf: sidecar, encoding: .utf8), !id.isEmpty else {
      notice = "未找到相册回执，请手动核对。"
      return
    }
    let album = item.targetID.flatMap { $0.hasPrefix("photos:") ? String($0.dropFirst(7)) : nil }
    let matches = await photoLibrary.verifiedIdentifiers(in: album, candidates: [id])
    notice = matches.contains(id)
      ? "已在目标中找到这条回执。请核对照片后点“确认已保存”。"
      : "当前权限下无法核实回执，请在照片中手动核对。"
  }

  // Resolve originals from the current authorized session, after the destination
  // is confirmed. Never turn an interrupted whole-folder scan into a partial one.
  func downloadFiles(for request: DownloadRequest) -> [MediaItem] {
    guard !request.needsCompleteDirectory || hasCompleteDownloadIndex else { return [] }
    switch request {
    case .selected: return media.filter { selection.contains($0.id) }
    case .all, .new: return filtered
    case .since(let date): return filtered.filter { $0.createdAt >= date }
    }
  }

  func sync(_ request: DownloadRequest) {
    guard let session, !running, !busy, let target = settings.destination,
      let key = try? target.ledgerID() else { return }
    guard !request.needsCompleteDirectory || hasCompleteDownloadIndex else {
      notice = "请先完成当前目录扫描"
      return
    }
    let files = downloadFiles(for: request)
    let kind: Destination = target.kind == .photoLibrary ? .photos : .files
    let index = ImportIndex(items, session: session, destination: kind, onlyNew: request.onlyNew, targetID: key)
    let job = UUID()
    let queue = MediaItem.ordered(files).compactMap { file -> Item? in
      guard !index.excludes(file.asset, file.resource) else { return nil }
      var item = Item(job: job, session: session, asset: file.asset, resource: file.resource, destination: kind)
      if kind == .files, let number = labFolder?.number, file.asset.directory.isEmpty {
        item.exportDirectory = String(number)
      }
      item.targetID = key
      item.targetName = target.displayName
      item.verifyAfterCopy = settings.verifyAfterCopy
      return item
    }
    guard !queue.isEmpty else {
      if request.onlyNew && files.allSatisfy(\.synced) {
        completionMessage = "当前范围内没有可传输的照片或视频"
        return
      }
      notice = tr("没有可传输的原件。已在队列中或待核对的项目请到记录中查看。", "No eligible originals. Check pending transfers in History.")
      return
    }
    start(queue)
  }

  private func inCurrentFolder(_ item: Item) -> Bool {
    if let folder = labFolder {
      if let number = folder.number {
        return LabFolder.number(id: item.remote, filename: item.filename) == number
      }
      return assets.contains { $0.id == item.remote }
    }
    let path = item.directory ?? ""
    return currentFolderPath.isEmpty || path == currentFolderPath || path.hasPrefix(currentFolderPath + "/")
  }

  var pending: [Item] {
    guard let id = session?.id else { return [] }
    return SyncHistory.lastPendingBatch(items) { $0.device == id && inCurrentFolder($0) }
  }
  var pendingTransferCount: Int { pending.count }
  func resumePendingTransfer() async { await resume(pending) }
  func resume(_ queue: [Item]) async {
    guard let session, !busy, !running, !queue.isEmpty else { return }
    // A single explicit retry from History may save a verified local file without
    // accessing the camera. A remote retry must stay inside the visible folder.
    guard queue.allSatisfy({ $0.state == .readyToImport || inCurrentFolder($0) }) else {
      notice = "请先切换到这项任务的相机文件夹。"
      return
    }
    let available = Set(assets.map(\.id))
    if queue.contains(where: { !available.contains($0.remote) && $0.state != .readyToImport }) {
      await prepareDownloadIndex()
      guard hasCompleteDownloadIndex else { return }
      let loaded = Set(assets.map(\.id))
      guard queue.allSatisfy({ $0.state == .readyToImport || loaded.contains($0.remote) }) else {
        notice = "部分未完成的原件不在当前文件夹，请切换到对应文件夹后重试。"
        return
      }
    }
    guard self.session?.scope == session.scope else { return }
    if let key = queue.first?.targetID, let store {
      do {
        guard let data = try await store.configuration(device: session.id, key: key) else { throw Fault.denied }
        let original = try JSONDecoder().decode(SyncDestination.self, from: data)
        guard try original.ledgerID() == key, self.session?.scope == session.scope else { throw Fault.changed }
        // Legacy direct-library and local sandboxes are still valid for existing jobs.
        if key != "photos" && key != "documents" { try await chooseDestination(original) }
      } catch {
        notice = "无法访问上次保存的位置。请检查相册或文件夹权限后重试。"
        return
      }
    }
    guard self.session?.scope == session.scope else { return }
    start(queue)
  }

  func cancelSync() { isCancellingSync = true; pause() }

  func updateProgress() {
    let snapshot = items, lookup = positions, sample = rates
    var value = SyncProgress(total: current.count)
    var known = true, saving: Destination?, firstActive: Stage?
    for id in current {
      guard let position = lookup[id] else { known = false; continue }
      let item = snapshot[position]
      switch item.state {
      case .completed: value.succeeded += 1
      case .failed: value.failed += 1
      case .resolving, .downloading, .verifying, .importing:
        if firstActive == nil { firstActive = item.state }
        if item.state == .importing, saving == nil { saving = item.destination }
        value.currentFileNames.append(item.outputName)
      default: break
      }
      if let expected = item.expected { value.totalBytes += expected } else { known = false }
      value.transferredBytes += (sample?.active == id && item.state == .downloading) ? sample?.offset ?? item.done : item.done
    }
    value.completed = value.succeeded + value.failed
    if !known { value.totalBytes = 0 }
    value.bytesPerSecond = (sample?.average ?? 0) * 1e6
    if let saving {
      value.phase = saving == .photos ? "保存到相册中" : "提交目标文件中"
    } else if let firstActive {
      value.phase = stateLabel(firstActive.rawValue)
    }
    progress = value
    background.update(value.succeeded, current.count)
  }

  func refreshHistory() async {
    guard let store, !running, !busy, !updatingHistory else { return }
    updatingHistory = true
    defer { updatingHistory = false }
    do {
      replaceHistory(try await store.all())
      if let session { interruptions = try await store.interruptions(device: session.id) }
      refreshCatalog()
    } catch { notice = "读取同步记录失败" }
  }

  func clearHistory() async {
    guard let session, let store, !running, !busy, !updatingHistory else { return }
    updatingHistory = true
    defer { updatingHistory = false }
    do {
      try await store.clearHistory(device: session.id)
      replaceHistory(try await store.all())
      interruptions = try await store.interruptions(device: session.id)
      current = []
      completionMessage = nil
      refreshCatalog()
    } catch { notice = "清除记录失败" }
  }
}
