#if os(macOS)
import SwiftUI

private struct PairingDigits: View {
    @Binding var code: String
    let autoFocus: Bool
    @FocusState private var focused: Bool

    var body: some View {
        let digits = Array(code)
        ZStack {
            TextField("4 位配对码", text: $code)
                .textFieldStyle(.plain).focused($focused)
                .opacity(0.01).accessibilityLabel("设备上的四位配对码")
                .onChange(of: code) { _, value in
                    let clean = String(value.filter { $0.isASCII && $0.isNumber }.prefix(4))
                    if clean != value { code = clean }
                }
            HStack(spacing: 14) {
                ForEach(0..<4, id: \.self) { i in
                    let active = focused && i == digits.count
                    Text(i < digits.count ? String(digits[i]) : "")
                        .font(.system(size: 42, weight: .medium, design: .rounded).monospacedDigit())
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(white: 0.115), in: RoundedRectangle(cornerRadius: 16))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16)
                                .strokeBorder(
                                    active ? Color.orange : .white.opacity(0.16), lineWidth: active ? 2 : 1)
                            if active { Capsule().fill(.orange).frame(width: 2, height: 34) }
                        }
                }
            }.contentShape(Rectangle()).onTapGesture { focused = true }.accessibilityHidden(true)
        }.frame(maxWidth: 370).frame(height: 88)
            .onAppear { if autoFocus { focused = true } }
    }
}

private struct SyncPicker: View {
    let books: [URL]
    @Binding var selection: SyncSelection
    @Binding var policy: SyncPolicy
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let matches = books.filter {
            query.isEmpty || bookTitle($0).localizedStandardContains(query)
                || $0.lastPathComponent.localizedStandardContains(query)
        }
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("选择同步内容").font(.title2.bold())
                Spacer()
                Text("已选 \(selection.selected(from:books).count) / \(books.count) 部").foregroundStyle(.secondary)
            }
            TextField("搜索漫画名称或文件夹", text: $query).textFieldStyle(.roundedBorder)
            HStack {
                Button(query.isEmpty ? "全选" : "全选搜索结果") { selection.excluded.subtract(matches) }
                Button(query.isEmpty ? "清空选择" : "取消选择搜索结果") { selection.excluded.formUnion(matches) }
            }.disabled(matches.isEmpty)
            Picker("章节策略", selection: $policy.mode) {
                ForEach(SyncPolicy.modes, id: \.self) { Text($0) }
            }
            if policy.mode == "最近章节" || policy.mode == "阅读窗口" {
                Stepper(
                    (policy.mode == "阅读窗口" ? "当前话前后各 " : "最近 ") + "\(policy.count) 话", value: $policy.count,
                    in: 1...100)
            }
            List(matches, id: \.self) { folder in
                Toggle(
                    isOn: Binding(
                        get: { !selection.excluded.contains(folder) },
                        set: { checked in
                            if checked {
                                selection.excluded.remove(folder)
                            } else {
                                selection.excluded.insert(folder)
                            }
                        })
                ) {
                    let title = bookTitle(folder)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).lineLimit(2)
                        if title != folder.lastPathComponent {
                            Text(folder.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.toggleStyle(.checkbox).padding(.vertical, 5)
                if policy.mode == "手动选择", !selection.excluded.contains(folder) {
                    let entries = isSeries(folder) ? orderedFolders(folder) : [folder]
                    DisclosureGroup("选择章节 · \(policy.chapters(entries).count) / \(entries.count)") {
                        ForEach(entries, id: \.self) { item in
                            Toggle(
                                bookTitle(item),
                                isOn: Binding(
                                    get: { policy.manual.contains(item) },
                                    set: { yes in
                                        if yes { policy.manual.insert(item) } else { policy.manual.remove(item) }
                                    }))
                        }
                    }
                }
            }.overlay {
                if matches.isEmpty { Text("没有匹配的漫画").foregroundStyle(.secondary) }
            }
            Toggle("双向同步阅读位置和已读状态", isOn: $selection.includeReading)
            Text("按策略传输所选章节，保留其他章节。开启双向同步会合并收藏、书签和作品排版。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent).tint(.orange)
            }
        }.padding(22).frame(width: 500, height: 560).background(Color(white: 0.12))
    }
}

struct SendPanel: View {
    @ObservedObject var transfer: Transfer
    let syncing: Bool
    let books: [URL]
    @Binding var selected: URL?
    let close: () -> Void

    @State private var selection = SyncSelection()
    @State private var picking = false
    private var chosen: [URL] { selection.selected(from: books) }

    private var ready: Bool {
        !picking && (!syncing || !chosen.isEmpty)
            && (transfer.manual ? !transfer.address.isEmpty : transfer.devices.contains(transfer.selectedDevice))
            && (transfer.paired || transfer.code.count == 4)
    }
    private var hasTarget: Bool { transfer.manual || !transfer.devices.isEmpty }

    private func send() {
        guard ready && !transfer.busy else { return }
        if syncing {
            transfer.sendBatch(chosen, sync: true, includeReading: selection.includeReading)
        } else if let selected {
            transfer.send(selected)
        }
    }
    private func selector(_ label: String, icon: String, choices: [String], pick: @escaping (Int) -> Void)
        -> some View
    {
        Menu {
            ForEach(choices.indices, id: \.self) { i in Button(choices[i]) { pick(i) } }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: icon).foregroundStyle(.orange)
                Text(label).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.body).foregroundStyle(.secondary)
            }.font(.system(size: 18, weight: .medium)).padding(.horizontal, 20).frame(height: 60)
                .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 15))
        }.buttonCursor().menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize(
            horizontal: false, vertical: true)
    }
    @ViewBuilder private var setup: some View {
        if syncing {
            Button {
                picking = true
            } label: {
                HStack {
                    Image(systemName: "checklist").foregroundStyle(.orange)
                    Text(transfer.policy.mode).fontWeight(.medium)
                    Spacer()
                    Text("已选 \(chosen.count)/\(books.count) 部").foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                }.padding(18).background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 15))
            }.buttonStyle(.plain).buttonCursor()
                .sheet(isPresented: $picking) {
                    SyncPicker(books: books, selection: $selection, policy: $transfer.policy)
                }
        } else if let selectedBook = selected {
            selector(bookTitle(selectedBook), icon: "books.vertical", choices: books.map(bookTitle)) {
                selected = books[$0]
            }
        }
        if transfer.manual {
            TextField("设备 IP 地址", text: $transfer.address)
                .font(.title2).textFieldStyle(.plain).padding(18)
                .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 15))
        } else if transfer.devices.isEmpty {
            VStack(spacing: 16) {
                ProgressView()
                Text("正在查找 Apple TV、iPhone 或 iPad…").font(.title2)
                Text("在设备上打开「接收漫画」或「设备信息」").foregroundStyle(.secondary)
            }.padding(.vertical, 14)
        } else {
            selector(transfer.selectedDevice, icon: "appletv", choices: transfer.devices) { i in
                if transfer.devices.indices.contains(i) { transfer.selectedDevice = transfer.devices[i] }
            }
        }
        if transfer.paired {
            HStack {
                Label("已配对", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Spacer()
                Button("重新配对") { transfer.forget() }.buttonStyle(.plain).buttonCursor().foregroundStyle(.secondary)
            }
        } else if hasTarget && (!transfer.manual || !transfer.address.isEmpty) {
            VStack(spacing: 16) {
                Text("输入设备上的 4 位配对码").font(.system(size: 17)).foregroundStyle(.secondary)
                PairingDigits(code: $transfer.code, autoFocus: !transfer.manual)
            }.padding(.vertical, 6)
        }
        if !transfer.status.isEmpty {
            Text(transfer.status).foregroundStyle(.orange).multilineTextAlignment(.center).fixedSize(
                horizontal: false, vertical: true)
        }
        if hasTarget {
            Button(action: send) {
                Text(syncing ? "检查更新" : "发送漫画").font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.black).frame(maxWidth: .infinity).frame(height: 56)
                    .background(Color.orange.opacity(ready ? 1 : 0.46), in: RoundedRectangle(cornerRadius: 15))
            }.buttonStyle(.plain).buttonCursor().keyboardShortcut(.defaultAction).disabled(!ready)
        }
        Button(transfer.manual ? "自动发现设备" : "手动输入 IP") {
            transfer.manual.toggle()
            transfer.code = ""
            transfer.status = ""
        }.buttonStyle(.plain).buttonCursor().foregroundStyle(.secondary)
    }

    var body: some View {
        GeometryReader { box in
            ScrollView {
                VStack(spacing: 26) {
                    Image(systemName: transfer.completed ? "checkmark.circle" : "tv.and.hifispeaker.fill")
                        .font(.system(size: 54, weight: .medium)).foregroundStyle(.orange)
                    VStack(spacing: 10) {
                        Text(transfer.completed ? (syncing ? "同步完成" : "发送完成") : (syncing ? "同步到设备" : "发送到设备"))
                            .font(.system(size: 38, weight: .bold)).lineLimit(1).minimumScaleFactor(0.65)
                        if syncing && !transfer.completed {
                            Text(
                                "\(transfer.busy ? transfer.plannedCount : chosen.count) 部漫画 · "
                                    + (selection.includeReading ? "双向同步阅读记录" : "不同步阅读记录")
                            )
                            .foregroundStyle(.secondary)
                        }
                    }
                    if !transfer.inventory.isEmpty { Text(transfer.inventory).foregroundStyle(.secondary) }
                    if transfer.paired,
                        let date = UserDefaults.standard.object(
                            forKey: "lastSync." + (transfer.manual ? transfer.address : transfer.selectedDevice))
                            as? Date
                    {
                        Text("上次同步 · " + date.formatted()).foregroundStyle(.secondary)
                    }
                    if !transfer.preview.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(transfer.preview) { summary in
                                HStack {
                                    Text(summary.title).font(.headline)
                                    Spacer()
                                    if summary.bytes > 0 {
                                        Text(
                                            ByteCountFormatter.string(
                                                fromByteCount: summary.bytes, countStyle: .file)
                                        ).monospacedDigit()
                                    }
                                }
                                Text(summary.detail).foregroundStyle(.secondary)
                                Divider()
                            }
                            let total = transfer.preview.reduce(Int64(0)) { $0 + $1.bytes }
                            let files = transfer.preview.reduce(0) { $0 + $1.files }
                            Text(
                                "待传输 \(files) 个文件 · "
                                    + ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                            HStack {
                                Button("取消", action: close).keyboardShortcut(.cancelAction)
                                Spacer()
                                Button("确认同步") { transfer.preview = [] }.buttonStyle(.borderedProminent).tint(
                                    .orange
                                ).buttonCursor()
                            }.controlSize(.large)
                        }
                    } else if transfer.busy || transfer.completed {
                        if transfer.busy {
                            if let progress = transfer.progress {
                                ProgressView(value: progress).tint(.orange)
                                Text(transfer.speed).monospacedDigit()
                                Button(transfer.paused ? "继续传输" : "暂停传输") { transfer.paused.toggle() }
                            } else {
                                ProgressView()
                            }
                        }
                        Text(transfer.status).font(.title3).multilineTextAlignment(.center)
                        Button(transfer.busy ? "取消传输" : "返回图库", action: close).controlSize(.large)
                            .keyboardShortcut(.cancelAction)
                    } else {
                        setup
                    }
                }.font(.system(size: 16)).frame(maxWidth: 460).padding(.horizontal, 28).padding(.vertical, 42)
                    .frame(maxWidth: .infinity, minHeight: max(0, box.size.height - 60))
            }.safeAreaInset(edge: .top) {
                HStack {
                    if !transfer.busy && !transfer.completed {
                        Button(action: close) { Label("图库", systemImage: "chevron.left") }
                            .buttonStyle(.plain).buttonCursor().font(.system(size: 16, weight: .medium))
                            .keyboardShortcut(.cancelAction)
                    }
                    Spacer()
                }.padding(.horizontal, 26).frame(height: 60)
            }
        }
        .onAppear { transfer.discover() }
        .onChange(of: transfer.selectedDevice) { _, _ in transfer.code = "" }
        .onSubmit { send() }
    }
}
#endif
