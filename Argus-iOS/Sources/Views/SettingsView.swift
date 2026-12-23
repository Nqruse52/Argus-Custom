import SwiftUI

struct SettingsView: View {
    @ObservedObject var client: ArgusClient

    @State private var showScanner = false
    @State private var testStatus: String?
    @State private var showToken = false
    @State private var showSaveProfileAlert = false
    @State private var newProfileName = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("ペアリング") {
                    Button {
                        showScanner = true
                    } label: {
                        HStack {
                            Image(systemName: "qrcode.viewfinder")
                            Text("PC側のQRコードをスキャン")
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .foregroundColor(ArgusTheme.accentText)
                        .background(ArgusTheme.accent)
                        .cornerRadius(8)
                    }
                    .listRowBackground(ArgusTheme.cardBg)
                }

                Section("PCのTailscaleネットワーク切替") {
                    if client.tailscaleProfiles.isEmpty {
                        HStack {
                            Text("PC接続後にアカウント一覧を取得します")
                                .font(.caption)
                                .foregroundColor(ArgusTheme.textMuted)
                            Spacer()
                            Button("取得") {
                                Task { await client.fetchTailscaleProfiles() }
                            }
                            .font(.caption)
                            .foregroundColor(.white)
                        }
                        .listRowBackground(ArgusTheme.cardBg)
                    } else {
                        ForEach(client.tailscaleProfiles) { prof in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(prof.tailnet.isEmpty ? prof.id : prof.tailnet)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(ArgusTheme.textPrimary)
                                    Text(prof.account.isEmpty ? prof.id : prof.account)
                                        .font(.caption2)
                                        .foregroundColor(ArgusTheme.textMuted)
                                }
                                Spacer()
                                if prof.selected {
                                    Text("使用中")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(ArgusTheme.statusOk.opacity(0.2))
                                        .foregroundColor(ArgusTheme.statusOk)
                                        .cornerRadius(6)
                                } else {
                                    Button {
                                        Task { await client.switchTailscaleProfile(prof) }
                                    } label: {
                                        Text(client.isSwitchingTailscale ? "切替中..." : "切替")
                                            .font(.caption.bold())
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                            .background(ArgusTheme.accent)
                                            .foregroundColor(ArgusTheme.accentText)
                                            .cornerRadius(6)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(client.isSwitchingTailscale)
                                }
                            }
                            .listRowBackground(ArgusTheme.cardBg)
                        }
                        Button("一覧を更新") {
                            Task { await client.fetchTailscaleProfiles() }
                        }
                        .font(.caption)
                        .foregroundColor(.white)
                        .listRowBackground(ArgusTheme.cardBg)
                    }
                }

                Section("接続プロファイル") {
                    ForEach(client.profiles) { profile in
                        Button {
                            client.selectProfile(profile)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(ArgusTheme.textPrimary)
                                    Text("\(profile.host):\(profile.port)")
                                        .font(.caption2.monospaced())
                                        .foregroundColor(ArgusTheme.textMuted)
                                }
                                Spacer()
                                if client.activeProfileId == profile.id
                                    || (client.host == profile.host && client.port == profile.port) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(ArgusTheme.statusOk)
                                }
                            }
                        }
                        .listRowBackground(ArgusTheme.cardBg)
                    }
                    .onDelete { offsets in
                        for idx in offsets {
                            let id = client.profiles[idx].id
                            client.deleteProfile(id: id)
                        }
                    }

                    Button("現在の設定をプロファイル保存") {
                        newProfileName = client.host
                        showSaveProfileAlert = true
                    }
                    .foregroundColor(.white)
                    .listRowBackground(ArgusTheme.cardBg)
                }

                Section("接続設定 (Tailscale / LAN)") {
                    HStack {
                        Text("ホスト IP")
                            .foregroundColor(ArgusTheme.textMuted)
                        TextField("100.x.x.x", text: $client.host)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.URL)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }
                    .listRowBackground(ArgusTheme.cardBg)

                    HStack {
                        Text("ポート")
                            .foregroundColor(ArgusTheme.textMuted)
                        TextField("19420", text: $client.port)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                    }
                    .listRowBackground(ArgusTheme.cardBg)

                    HStack {
                        Text("トークン")
                            .foregroundColor(ArgusTheme.textMuted)
                        if showToken {
                            TextField("トークン", text: $client.token)
                                .multilineTextAlignment(.trailing)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                        } else {
                            SecureField("トークン", text: $client.token)
                                .multilineTextAlignment(.trailing)
                        }
                        Button {
                            showToken.toggle()
                        } label: {
                            Image(systemName: showToken ? "eye.slash" : "eye")
                                .foregroundColor(ArgusTheme.textMuted)
                        }
                        .buttonStyle(.plain)
                    }
                    .listRowBackground(ArgusTheme.cardBg)

                    Toggle("起動時に自動接続", isOn: $client.autoConnect)
                        .tint(.white)
                        .listRowBackground(ArgusTheme.cardBg)

                    Toggle("監視中の画面スリープを防止", isOn: $client.keepScreenAwake)
                        .tint(.white)
                        .listRowBackground(ArgusTheme.cardBg)
                }

                Section("接続コントロール") {
                    HStack {
                        Text("ステータス")
                            .foregroundColor(ArgusTheme.textMuted)
                        Spacer()
                        Text(client.connectionState.label)
                            .font(.caption)
                            .foregroundColor(
                                client.connectionState == .connected ? ArgusTheme.statusOk : ArgusTheme.textSecondary
                            )
                    }
                    .listRowBackground(ArgusTheme.cardBg)

                    Button("接続 / 再接続") {
                        client.connect()
                    }
                    .foregroundColor(.white)
                    .listRowBackground(ArgusTheme.cardBg)

                    Button("疎通テスト (/api/health)") {
                        Task {
                            testStatus = "確認中..."
                            switch await client.testHealth() {
                            case .success(let msg):
                                testStatus = "成功: \(msg)"
                            case .failure(let err):
                                testStatus = "失敗: \(err.localizedDescription)"
                            }
                        }
                    }
                    .foregroundColor(.white)
                    .listRowBackground(ArgusTheme.cardBg)

                    if let testStatus {
                        Text(testStatus)
                            .font(.caption.monospaced())
                            .foregroundColor(ArgusTheme.textSecondary)
                            .listRowBackground(ArgusTheme.cardBg)
                    }
                }

                Section {
                    HStack {
                        Text("バージョン")
                            .foregroundColor(ArgusTheme.textMuted)
                        Spacer()
                        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.5"
                        Text("Argus iOS v\(ver)")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(ArgusTheme.textSecondary)
                    }
                    .listRowBackground(ArgusTheme.cardBg)
                }
            }
            .scrollContentBackground(.hidden)
            .background(ArgusTheme.bgPrimary.ignoresSafeArea())
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if client.connectionState == .connected {
                    Task { await client.fetchTailscaleProfiles() }
                }
            }
            .alert("プロファイルを保存", isPresented: $showSaveProfileAlert) {
                TextField("プロファイル名 (例: メイン / サブ)", text: $newProfileName)
                Button("保存") {
                    client.saveCurrentAsProfile(name: newProfileName)
                }
                Button("キャンセル", role: .cancel) {}
            }
            .sheet(isPresented: $showScanner) {
                NavigationStack {
                    QRCodeScannerView { code in
                        showScanner = false
                        if client.applyPairing(jsonString: code) {
                            testStatus = "QRコードを読み取り、接続を開始しました"
                        } else {
                            testStatus = "QRコードの形式が正しくありません"
                        }
                    }
                    .ignoresSafeArea()
                    .navigationTitle("QRコードをスキャン")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("閉じる") { showScanner = false }
                        }
                    }
                }
            }
        }
    }
}
