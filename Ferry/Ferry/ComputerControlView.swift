import SwiftUI

struct PhoneControlHub: View {
    let computers: [SavedComputer]
    @Environment(\.dismiss) private var dismiss
    @AppStorage("ferry.lastControlTarget") private var last = ""
    @AppStorage("ferry.controlExtras") private var extras = Data()
    @State private var adding = false
    @State private var ip = ""
    @State private var name = ""
    private var local: [SavedComputer] {
        (try? JSONDecoder().decode([SavedComputer].self, from: extras)) ?? []
    }
    private var targets: [SavedComputer] {
        computers + local.filter { extra in !computers.contains { $0.origin == extra.origin } }
    }
    private var address: String { ip.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validIP: Bool {
        let parts = address.components(separatedBy: ".").compactMap { UInt8($0) }
        guard parts.count == 4, parts.map({ String($0) }).joined(separator: ".") == address else { return false }
        return parts[0] == 10 || (parts[0] == 192 && parts[1] == 168) ||
            (parts[0] == 172 && (16...31).contains(parts[1]))
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let target = targets.first(where: { $0.origin == last }) ?? targets.first {
                    HStack(spacing: 6) {
                        ScrollViewReader { reader in
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(targets) { pc in
                                        Button { last = pc.origin } label: {
                                            Text(pc.name).font(.subheadline.weight(.medium))
                                                .padding(.horizontal, 14).padding(.vertical, 8)
                                                .background(pc == target ? Color.accentColor : Color.secondary.opacity(0.14), in: Capsule())
                                                .foregroundStyle(pc == target ? Color.white : Color.primary)
                                                .frame(minHeight: 44)
                                        }.id(pc.origin)
                                        .contextMenu {
                                            if local.contains(pc) && !computers.contains(pc) {
                                                Button("从控制列表移除", role: .destructive) {
                                                    if let data = try? JSONEncoder().encode(local.filter { $0 != pc }) {
                                                        extras = data
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }.onAppear { reader.scrollTo(target.origin, anchor: .center) }
                            .onChange(of: last) { _, value in reader.scrollTo(value, anchor: .center) }
                        }
                        Button { adding = true } label: {
                            Image(systemName: "plus.circle").frame(width: 44, height: 44)
                        }.accessibilityLabel("添加控制电脑")
                    }.padding(.leading, 16).padding(.trailing, 8)
                    ComputerControlView(computer: target).id(target.origin)
                } else {
                    ContentUnavailableView {
                        Label("还没有电脑", systemImage: "desktopcomputer")
                    } actions: {
                        Button("添加控制电脑") { adding = true }
                    }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("电脑控制").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
            }
            .alert("添加控制电脑", isPresented: $adding) {
                TextField("名称，如 Y7000", text: $name)
                TextField("局域网 IPv4 地址", text: $ip).keyboardType(.decimalPad)
                Button("取消", role: .cancel) {}
                Button("添加") {
                    if let pc = targets.first(where: { URL(string: $0.origin)?.host == address }) {
                        last = pc.origin
                    } else {
                        let pc = SavedComputer(origin: "http://" + address, name: name.isEmpty ? address : name)
                        if let data = try? JSONEncoder().encode(local + [pc]) { extras = data; last = pc.origin }
                    }
                    ip = ""; name = ""
                }.disabled(!validIP)
            } message: { Text("仅用于局域网控制，不切换互传连接。") }
        }
    }
}

struct ComputerControlView: View {
    let computer: SavedComputer
    @Environment(\.scenePhase) private var scene
    @AppStorage("ferry.wakeShortcut") private var shortcut = "远程开机"
    @State private var control = PhoneControl()
    @State private var pairCode = ""
    @State private var powerCode = ""
    @State private var jobCode = ""
    @State private var status = "检测中"
    @State private var error = ""
    @State private var notice = ""
    @State private var busy = false
    @State private var settings = false
    @State private var online: Bool?
    @State private var editing = false
    @State private var jobs: [PhoneJob] = []
    @State private var selected = ""
    @State private var log = ""
    @State private var pending: ControlAction?
    @State private var draft = PhoneTaskSpec()
    @State private var editID = ""
    @State private var saving = false
    private var host: String { URL(string: computer.origin)?.host ?? "" }
    private var current: PhoneJob? { jobs.first { $0.id == selected } }

    private struct ControlAction: Identifiable {
        let title: String
        let op: String
        var job: PhoneJob? = nil
        var id: String { op }
    }

    var body: some View {
        List {
            Section {
                HStack {
                    Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(status).font(.subheadline.weight(.semibold))
                        Text(host).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if busy { ProgressView() }
                    Circle().fill(online == true ? Color.green : Color.secondary).frame(width: 9, height: 9)
                }
                if online == false, let url = URLComponents(string: "shortcuts://run-shortcut") {
                    Link(destination: wakeURL(url)) {
                        Label("唤醒电脑", systemImage: "power").frame(maxWidth: .infinity, minHeight: 44)
                    }
                } else if online == true {
                    if !control.power.isEmpty {
                        HStack {
                            powerButton("睡眠", "moon", "sleep")
                            powerButton("重启", "arrow.clockwise", "restart")
                            powerButton("关机", "power", "shutdown")
                        }.buttonStyle(.borderless).disabled(busy)
                    }
                    if control.power.isEmpty || control.jobs.isEmpty {
                        Button { settings = true } label: {
                            Label(control.peer.isEmpty ? "配对这台电脑" : (control.power.isEmpty ? "设置电源授权" : "设置任务授权"), systemImage: "key")
                        }
                    }
                }
            }
            feedback
            if online == true && !control.jobs.isEmpty { taskPanel }
        }
        .contentMargins(.top, 8, for: .scrollContent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { settings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("控制设置")
            }
        }
        .sheet(isPresented: $settings) {
            NavigationStack {
                Form {
                    Section(computer.name) { LabeledContent("局域网地址", value: host) }
                    feedback
                    pairingPanel
                    Section("唤醒设置") {
                        TextField("快捷指令名称", text: $shortcut)
                        if let url = URLComponents(string: "shortcuts://run-shortcut") {
                            Link("打开快捷指令并选择电脑", destination: wakeURL(url))
                        }
                    }
                }
                .navigationTitle("控制设置").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { settings = false }.disabled(busy) }
            }
        }
        .refreshable { await check() }
        .task(id: scene) {
            guard scene == .active else { return }
            do { control = try PhoneControl.load(computer.origin) }
            catch { self.error = error.localizedDescription; return }
            while !Task.isCancelled {
                if !busy && !editing && !settings && pending == nil { await check() }
                do { try await Task.sleep(for: .seconds(online == true && !control.jobs.isEmpty ? 4 : 10)) }
                catch { return }
            }
        }
        .alert(item: $pending) { item in
            Alert(title: Text(item.title + " · " + computer.name),
                  message: Text(item.job?.Spec.Name ?? "将中断远程连接，未保存的工作可能丢失。"),
                  primaryButton: .destructive(Text("确认")) {
                      Task { await run {
                          if let job = item.job {
                              try await refresh(item.op, id: job.id)
                          } else {

                              notice = try await control.sendPower(host, action: item.op)
                              online = nil; status = "等待重新检测"
                          }
                      } }
                  }, secondaryButton: .cancel(Text("取消")))
        }
        .sheet(isPresented: $editing) { editor }
    }

    private func wakeURL(_ input: URLComponents) -> URL {
        var url = input
        url.queryItems = [URLQueryItem(name: "name", value: shortcut)]
        return url.url ?? URL(string: "shortcuts://")!
    }

    @ViewBuilder private var pairingPanel: some View {
        Section {
            DisclosureGroup("局域网配对与授权", isExpanded: $showPairing) {
                Text("在可信 Wi-Fi 下，打开电脑 Ferry 的电脑管理页，输入六位配对码。聊天绑定保持不变。").font(.footnote)
                SecureField("六位配对码", text: $pairCode).keyboardType(.numberPad)
                Button(control.peer.isEmpty ? "配对" : "重新配对") {
                    Task { await run {
                        let next = try await control.paired(host, code: pairCode)
                        try next.save(computer.origin)
                        control = next
                        pairCode = ""
                        notice = "配对成功，请在电脑上为 Ferry iPhone 授权。"
                    } }
                }.disabled(pairCode.count != 6 || busy)
                if !control.peer.isEmpty {
                    Text("在目标电脑选择 Ferry iPhone，分别生成电源或任务授权码。留空保留原授权。").font(.footnote)
                    SecureField("电源授权码", text: $powerCode)
                    SecureField("任务授权码", text: $jobCode)
                    Button("保存授权") {
                        Task { await run {
                            var next = control
                            if !powerCode.isEmpty { _ = try PhoneControl.key(powerCode); next.power = powerCode }
                            if !jobCode.isEmpty { _ = try PhoneControl.key(jobCode); next.jobs = jobCode }
                            try next.save(computer.origin)
                            control = next
                            powerCode = ""; jobCode = ""
                            jobs = []; log = ""; selected = ""
                            settings = false
                            notice = "已在本机保存授权码"
                            if !control.jobs.isEmpty { try await refresh("list") }
                        } }
                    }.disabled(busy || (powerCode.isEmpty && jobCode.isEmpty))
                    Button("清除此手机的控制授权", role: .destructive) {
                        Task { await run {
                            var next = control
                            next.jobs = ""; next.power = ""
                            try next.save(computer.origin)
                            control = next
                            selected = ""; jobs = []; log = ""
                            notice = "已清除本地授权。彻底撤销请在电脑上操作。"
                        } }
                    }.disabled(busy)
                }
            }
        } footer: {
            Text("电源和任务控制使用局域网。退出手机页面只会停止刷新，电脑继续运行。")
        }
    }
    @State private var showPairing = true

    @ViewBuilder private var feedback: some View {
        if !error.isEmpty { Text(error).font(.footnote).foregroundStyle(.red) }
        if !notice.isEmpty { Text(notice).font(.footnote).foregroundStyle(.secondary) }
    }

    private func powerButton(_ title: String, _ icon: String, _ op: String) -> some View {
        Button { pending = ControlAction(title: title, op: op) } label: {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.title3)
                Text(title).font(.caption)
            }.frame(maxWidth: .infinity, minHeight: 52).contentShape(Rectangle())
        }.tint(op == "shutdown" ? Color.red : Color.accentColor)
    }

    private var taskPanel: some View {
        Section {
            if jobs.isEmpty {
                Text("此授权下暂无任务").foregroundStyle(.secondary).font(.subheadline)
            }
            ForEach(jobs) { job in
                taskRow(job)
                if selected == job.id {
                    Text(log.isEmpty ? "暂无日志" : log).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
        } header: {
            HStack {
                Text("挂机任务 · \(jobs.count)")
                Spacer()
                Button { editID = ""; draft = PhoneTaskSpec(); editing = true } label: {
                    Image(systemName: "plus.circle.fill").font(.title3).frame(width: 44, height: 44)
                }.accessibilityLabel("添加任务").disabled(busy)
            }
        }
    }

    private func taskRow(_ job: PhoneJob) -> some View {
        let running = job.Pid > 0 || job.State.hasPrefix("等待重试")
        return HStack(spacing: 4) {
            Button {
                if selected == job.id { selected = ""; log = "" }
                else { Task { await run { try await refresh("list", id: job.id) } } }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.Spec.Name).font(.body.weight(.medium))
                    HStack {
                        Circle().fill(job.Pid > 0 ? Color.green : Color.secondary).frame(width: 7, height: 7)
                        Text(job.State + (job.Pid > 0 ? " · \(job.Seconds / 60) 分钟" : ""))
                        Image(systemName: selected == job.id ? "chevron.up" : "chevron.down")
                    }.font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button {
                if running { pending = ControlAction(title: "停止任务", op: "stop", job: job) }
                else { Task { await run { try await refresh("start", id: job.id) } } }
            } label: {
                Image(systemName: running ? "stop.fill" : "play.fill").frame(width: 44, height: 44)
            }.buttonStyle(.borderless).accessibilityLabel(running ? "停止" : "启动")
            Menu {
                if running {
                    Button("重启") { pending = ControlAction(title: "重启任务", op: "restart", job: job) }
                } else {
                    Button("编辑") {
                        Task { await run {
                            try await refresh("list", id: job.id)
                            guard let info = current, info.id == job.id, !info.Spec.Program.isEmpty else {
                                throw ControlError("无法读取任务配置")
                            }
                            draft = info.Spec; editID = job.id; editing = true
                        } }
                    }
                    Button("删除", role: .destructive) { pending = ControlAction(title: "删除任务", op: "delete", job: job) }
                }
            } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
        }.disabled(busy)
    }

    private var editor: some View {
        NavigationStack {
            Form {
                TextField("任务名称", text: $draft.Name)
                TextField("电脑上的程序完整路径", text: $draft.Program)
                TextField("启动参数，请勿填写密钥", text: $draft.Arguments)
                TextField("工作目录（可选）", text: $draft.Folder)
                Picker("启动方式", selection: $draft.Mode) {
                    Text("正常显示").tag(1)
                    Text("最小化运行").tag(2)
                    Text("收进 Ferry 托盘").tag(3)
                    Text("无控制台窗口").tag(0)
                }
                Toggle("使用远控显示布局", isOn: $draft.Display)
                Toggle("随电脑 Ferry 启动", isOn: $draft.AtLogin)
                Toggle("异常退出后重试", isOn: $draft.Retry)
                Text("提交后请在目标电脑上于 60 秒内确认。").font(.footnote)
                if saving { ProgressView("等待电脑确认") }
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .navigationTitle(editID.isEmpty ? "添加任务" : "编辑任务")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { editing = false }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("提交") {
                        Task { await run {
                            saving = true
                            defer { saving = false }
                            try await refresh("save", id: editID, spec: draft)
                            editing = false
                        } }
                    }.disabled(busy || draft.Name.isEmpty || draft.Program.isEmpty)
                }
            }
        }.interactiveDismissDisabled(saving)
    }

    @MainActor private func check() async {
        await run {
            do { status = "在线 · " + (try await control.probe(host)).1; online = true }
            catch {
                status = "无法连接"; online = false
                if error is ControlError { throw error }
                return
            }
            if !control.jobs.isEmpty { try await refresh("list", id: selected) }
        }
    }

    @MainActor private func run(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true; error = ""
        defer { busy = false }
        do { try await action() }
        catch {
            self.error = error.localizedDescription
        }
    }

    @MainActor private func refresh(_ op: String, id: String = "", spec: PhoneTaskSpec? = nil) async throws {
        let result = try await control.request(host, op, id: id, spec: spec)
        let updated = result.Jobs ?? []
        if op == "list" {
            for job in updated where job.Pid == 0 {
                if let old = jobs.first(where: { $0.id == job.id }), old.Pid > 0 {
                    notice = "\(job.Spec.Name) · \(job.State)"
                }
            }
        }
        jobs = updated
        selected = jobs.contains { $0.id == id } ? id : ""
        log = result.Log ?? ""
    }
}
