import CameraCore
import SwiftUI

struct Picture: View {
  @Environment(Library.self) private var lib
  let asset: CameraAsset
  var large = false
  @State private var image: CGImage?
  var body: some View {
    ZStack {
      Color.secondary.opacity(0.12)
      if let image {
        Image(decorative: image, scale: 1).resizable().aspectRatio(
          contentMode: large ? .fit : .fill)
      } else {
        Image(systemName: "photo").foregroundStyle(.secondary)
      }
    }.clipped().task(id: "\(lib.session?.scope ?? "")-\(asset.id)-\(lib.running)") {
      guard let camera = lib.camera, let info = lib.session else { return }
      if let result = try? await lib.pictures.picture(
        asset, scope: info.scope, large: large, driver: camera, offline: lib.running)
      {
        image = result
      }
    }.onDisappear { image = nil }
  }
}
private struct Frames: PreferenceKey {
  static let defaultValue = [String: CGRect]()
  static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
    value.merge(nextValue()) { _, b in b }
  }
}
struct Gallery: View {
  @Environment(Library.self) private var lib
  @State private var filter: ResourceVariant?
  @State private var preview: CameraAsset?
  @State private var confirm = false
  @State private var swipe = false
  @State private var frames = [String: CGRect]()
  private var filtered: [CameraAsset] {
    lib.assets.filter { a in filter == nil || a.originals.contains(where: { $0.variant == filter })
    }
  }
  private var groups: [String: [CameraAsset]] {
    Dictionary(grouping: filtered) { String($0.captured.prefix(10)) }
  }
  var body: some View {
    NavigationStack {
      ScrollView {
        if let info = lib.session {
          VStack(alignment: .leading, spacing: 12) {
            Label(info.model + " · " + stateLabel(lib.phase), systemImage: "wifi").font(.headline)
            Picker(tr("类型", "Type"), selection: $filter) {
              Text(tr("全部", "All")).tag(nil as ResourceVariant?)
              Text("JPEG").tag(ResourceVariant.originalJPEG)
              Text("RAW").tag(ResourceVariant.originalRAW)
              Text(tr("视频", "Video")).tag(ResourceVariant.originalVideo)
            }.pickerStyle(.segmented)
            HStack {
              Button(tr("全选已加载筛选项", "Select loaded results")) {
                lib.selection.formUnion(filtered.map(\.id))
              }
              Spacer()
              Button(tr("清空", "Clear")) { lib.selection = [] }
            }.font(.subheadline)
            Toggle(tr("滑动多选", "Swipe to select"), isOn: $swipe).font(.subheadline)
            grid
            if lib.next != nil {
              Button(tr("加载更多", "Load more")) { Task { await lib.more() } }.disabled(
                lib.busy || lib.running)
            }
          }.padding(.horizontal)
        } else {
          Connection()
        }
      }.scrollDisabled(swipe).navigationTitle("Lumivo")
        .toolbar {
          if lib.session != nil {
            Button(tr("断开", "Disconnect")) {
              let old = lib.camera
              lib.session = nil
              lib.camera = nil
              lib.engine = nil
              lib.assets = []
              lib.selection = []
              swipe = false
              Task { await old?.disconnect() }
            }.disabled(lib.running || lib.busy)
          }
        }
        .safeAreaInset(edge: .bottom) {
          if !lib.selection.isEmpty {
            Button {
              confirm = true
            } label: {
              Text(tr("导入所选", "Import selected") + " · \(lib.selection.count)").frame(
                maxWidth: .infinity)
            }
            .accessibilityIdentifier("choose").buttonStyle(.borderedProminent).controlSize(.large)
            .padding().background(.bar).disabled(lib.running || lib.busy)
          }
        }
        .sheet(item: $preview) { asset in
          NavigationStack {
            VStack {
              Picture(asset: asset, large: true)
              Text(asset.dimensions + " · " + asset.captured).font(.caption)
            }
            .navigationTitle(asset.filename).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(tr("关闭", "Close")) { preview = nil } }
          }
        }
        .sheet(isPresented: $confirm) { ImportSheet() }
    }
  }
  private var grid: some View {
    let sections = groups
    return LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 4)], spacing: 4) {
      ForEach(sections.keys.sorted(by: >), id: \.self) { day in
        Section {
          ForEach(sections[day] ?? []) { a in cell(a) }
        } header: {
          Text(day.isEmpty ? "—" : day).font(.headline).frame(
            maxWidth: .infinity, alignment: .leading
          ).padding(.vertical, 6)
        }
      }
    }.coordinateSpace(name: "tiles")
      .onPreferenceChange(Frames.self) { frames = $0 }
      .simultaneousGesture(
        DragGesture(minimumDistance: 8, coordinateSpace: .named("tiles")).onChanged { v in
          if swipe, let id = frames.first(where: { $0.value.contains(v.location) })?.key {
            lib.selection.insert(id)
          }
        }, including: swipe ? .all : .subviews)
  }
  private func cell(_ a: CameraAsset) -> some View {
    let selected = lib.selection.contains(a.id)
    let imported = lib.items.contains {
      $0.state == .completed && $0.remote == a.id && $0.scope == lib.session?.scope
    }
    let sizes = a.originals.map { $0.size.map(sizeText) ?? "?" }.joined(separator: " + ")
    let label =
      (imported ? "✓ " : "")
      + a.originals.map { $0.variant.ext.uppercased() }.joined(separator: "+") + " " + sizes
    return Button {
      if selected { lib.selection.remove(a.id) } else { lib.selection.insert(a.id) }
    } label: {
      Color.clear.aspectRatio(1, contentMode: .fit)
        .overlay { Picture(asset: a) }.clipped()
        .overlay(alignment: .topTrailing) {
          Image(systemName: selected ? "checkmark.circle.fill" : "circle").foregroundStyle(
            .white, Color.accentColor
          ).shadow(radius: 2).padding(6)
        }
        .overlay(alignment: .bottomLeading) {
          Text(label).font(.caption2).foregroundStyle(.white).padding(4).background(
            .black.opacity(0.6))
        }
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .background(
          GeometryReader { geo in
            Color.clear.preference(key: Frames.self, value: [a.id: geo.frame(in: .named("tiles"))])
          })
    }.buttonStyle(.plain).accessibilityIdentifier("asset-" + a.id)
      .accessibilityLabel(a.filename + " " + sizes).accessibilityAddTraits(
        selected ? .isSelected : []
      )
      .contextMenu { Button(tr("预览", "Preview")) { preview = a } }
  }
}
struct Preferences: View {
  @Environment(Library.self) private var lib
  var body: some View {
    @Bindable var model = lib
    Picker(tr("保存到", "Destination"), selection: $model.destination) {
      Text(tr("文件", "Files")).tag(Destination.files)
      Text(tr("系统相册", "Photos")).tag(Destination.photos)
    }
    Picker(tr("照片格式", "Photo format"), selection: $model.preference) {
      Text("JPEG").tag(Choice.JPEG)
      Text("RAW").tag(Choice.RAW)
      Text("JPEG + RAW").tag(Choice.both)
    }
    Toggle(tr("仅导入新增", "Skip saved originals"), isOn: $model.onlyNew)
  }
}
struct ImportSheet: View {
  @Environment(Library.self) private var lib
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    let pending = lib.proposal
    let bytes = pending.compactMap(\.expected).reduce(Int64(0), +)
    let unknown = pending.contains { $0.expected == nil }
    NavigationStack {
      Form {
        Preferences()
        Text("\(pending.count) · " + sizeText(bytes) + (unknown ? tr(" + 未知", " + unknown") : ""))
        if lib.selection.contains(where: { id in
          lib.assets.first(where: { $0.id == id })?.originals.isEmpty == true
        }) {
          Text(
            tr(
              "部分项目没有可确认的原件，将跳过。", "Some selections have no confirmed original and will be skipped."
            )
          ).foregroundStyle(.orange)
        }
        Text(
          tr(
            "视频按原件保存。JPEG 和 RAW 分开保存。",
            "Videos are saved as originals. JPEG and RAW are saved separately.")
        ).font(.footnote)
        Button(tr("开始导入", "Start import")) {
          dismiss()
          lib.start(pending)
        }.disabled(pending.isEmpty).accessibilityIdentifier("start")
      }.navigationTitle(tr("导入原件", "Import originals"))
    }.presentationDetents([.medium, .large])
  }
}
