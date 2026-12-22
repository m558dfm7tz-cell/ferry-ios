import SwiftUI

struct ComputerControlView: View {
    let computer: SavedComputer
    @Environment(\.scenePhase) private var scene
    @AppStorage("ferry.wakeShortcut") private var shortcut = "远程开机"
    @State private var control = PhoneControl()
    @State private var pairCode = ""
    @State private var powerCode = ""
    @State private var jobCode = ""
    @State private var status = "尚未检测"
    @State private var error = ""
    @State private var notice = ""
    @State private var busy = false
    @State private var polling = false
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
        Form {
            Section {
                LabeledContent(host, value: status)
                Button("检查连接") { check() }
                if let url = URLComponents(string: "shortcuts://run-shortcut") {
                    Link("唤醒电脑 · 打开快捷指令", destination: wakeURL(url))
                }
                DisclosureGroup("唤醒设置") {
                    TextField("快捷指令名称", text: $shortcut)
                    Text("在快捷指令菜单选择要唤醒的电脑。").font(.footnote)
                }
            }
            if !error.isEmpty { Section { Text(error).foregroundStyle(.red) } }
            if !notice.isEmpty { Section { Text(notice) } }
            if busy && !polling { ProgressView() }
            if !control.power.isEmpty {
                Section("电源") {
                    HStack {
                        Button("睡眠") { pending = ControlAction(title: "睡眠", op: "sleep") }
                        Spacer()
                        Button("重启") { pending = ControlAction(title: "重启", op: "restart") }
                        Spacer()
                        Button("关机", role: .destructive) { pending = ControlAction(title: "关机", op: "shutdown") }
                    }.buttonStyle(.borderless).disabled(busy)
                }
            }
            if !control.jobs.isEmpty { taskPanel }
            pairingPanel
        }
        .navigationTitle(computer.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do { control = try PhoneControl.load(computer.origin) }
            catch { self.error = error.localizedDescription; return }
            check()
        }
        .onChange(of: scene) { _, newPhase in
            if newPhase == .active && !busy && !editing && pending == nil { check() }
        }
        .task(id: scene) {
            guard scene == .active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                if polling && !busy && !editing && pending == nil {
                    await run { try await refresh("list", id: selected) }
                }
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
                              polling = false
                              notice = try await control.sendPower(host, action: item.op)
                              status = "等待重新检测"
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
                            showPairing = false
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
                            polling = false; selected = ""; jobs = []; log = ""
                            notice = "已清除本地授权。彻底撤销请在电脑上操作。"
                        } }
                    }.disabled(busy)
                }
            }
        } footer: {
            Text("电源和任务控制使用局域网。退出手机页面只会停止刷新，电脑继续运行。")
        }
    }
    @State private var showPairing = false

    @ViewBuilder private var taskPanel: some View {
        Section {
            ForEach(jobs) { job in
                Button {
                    Task { await run { try await refresh("list", id: job.id) } }
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(job.Spec.Name)
                            Text(job.State + (job.Pid > 0 ? " · \(job.Seconds / 60) 分钟" : ""))
                                .foregroundStyle(.secondary).font(.caption)
                        }
                        Spacer()
                        if selected == job.id { Image(systemName: "checkmark") }
                    }
                }.disabled(busy)
            }
            Button("添加任务") {
                editID = ""; draft = PhoneTaskSpec(); editing = true
            }.disabled(busy)
            Button(polling ? "暂停刷新" : "刷新任务和日志") {
                if polling { polling = false }
                else { Task { await run { try await refresh("list", id: selected) } } }
            }.disabled(busy)
        } header: { Text("挂机任务") } footer: {
            Text("仅显示这份任务授权下的程序。电脑用其他授权创建的任务不会出现在这里。")
        }
        if let job = current {
            Section(job.Spec.Name) {
                HStack {
                    if job.Pid == 0 && !job.State.hasPrefix("等待重试") {
                        Button("启动") { Task { await run { try await refresh("start", id: job.id) } } }
                        Spacer()
                        Button("编辑") { draft = job.Spec; editID = job.id; editing = true }
                        Spacer()
                        Button("删除", role: .destructive) { pending = ControlAction(title: "删除任务", op: "delete", job: job) }
                    } else {
                        Button("重启") { pending = ControlAction(title: "重启任务", op: "restart", job: job) }
                        Spacer()
                        Button("停止", role: .destructive) { pending = ControlAction(title: "停止任务", op: "stop", job: job) }
                    }
                }.buttonStyle(.borderless).disabled(busy)
                Text(log.isEmpty ? "暂无日志" : log).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
        }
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

    private func check() {
        Task { await run {
            showPairing = control.peer.isEmpty
            status = "检测中"
            do { status = "在线 · " + (try await control.probe(host)).1 }
            catch { status = "无法连接"; throw error }
            if !control.jobs.isEmpty { try await refresh("list", id: selected) }
        } }
    }

    @MainActor private func run(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true; error = ""
        defer { busy = false }
        do { try await action() }
        catch {
            self.error = error.localizedDescription
            polling = false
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
        polling = true
    }
}
