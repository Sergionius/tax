import SwiftUI
import TaxDomain
import UIKit

public struct SettingsView: View {
    private let requestPushAuthorization: @MainActor () async throws -> Bool

    public init(requestPushAuthorization: @escaping @MainActor () async throws -> Bool = { false })
    {
        self.requestPushAuthorization = requestPushAuthorization
    }

    @Environment(SettingsModel.self) private var settings
    @State private var showAPIKey = false
    @State private var isRequestingPushAuthorization = false

    public var body: some View {
        @Bindable var settings = settings

        Form {
            Section {
                TextField("Server URL", text: $settings.serverURL)
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("settings.serverURL")
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .font(.workspaceMono(.body))
                    .foregroundStyle(WorkspaceTheme.textHi)
                    .workspaceFormRow()
            } header: {
                WorkspaceFormSectionHeader(title: "Server")
            }

            Section {
                HStack {
                    if showAPIKey {
                        TextField("API Key", text: $settings.apiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.workspaceMono(.body))
                            .foregroundStyle(WorkspaceTheme.textHi)
                    } else {
                        SecureField("API Key", text: $settings.apiKey)
                            .textInputAutocapitalization(.never)
                            .accessibilityIdentifier("settings.apiKey")
                            .autocorrectionDisabled()
                            .font(.workspaceMono(.body))
                            .foregroundStyle(WorkspaceTheme.textHi)
                    }

                    Button(showAPIKey ? "Hide" : "Show") {
                        showAPIKey.toggle()
                    }
                    .buttonStyle(.borderless)
                    .font(.workspaceUI(.body, weight: .medium))
                }
                .workspaceFormRow()

                HStack {
                    Button(settings.apiKey.isEmpty ? "Paste" : "Copy API Key") {
                        if settings.apiKey.isEmpty {
                            let pasted = UIPasteboard.general.string ?? ""
                            let normalized = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                            settings.apiKey = normalized
                            settings.statusMessage =
                                normalized.isEmpty
                                ? "Pasteboard is empty."
                                : "API key pasted. length=\(normalized.count)"
                        } else {
                            UIPasteboard.general.string = settings.apiKey
                            settings.statusMessage =
                                "API key copied. length=\(settings.apiKey.count)"
                        }
                    }

                    Button("Clear", role: .destructive) {
                        settings.apiKey = ""
                        settings.statusMessage = "API key cleared."
                    }
                    .disabled(settings.apiKey.isEmpty)
                    .font(.workspaceUI(.body))
                }
                .workspaceFormRow()
            } header: {
                WorkspaceFormSectionHeader(title: "API Key")
            } footer: {
                Text("Saved in Keychain when you tap Save Settings.")
                    .workspaceFormSectionFooter()
            }

            Section {
                TextField("Host ID", text: $settings.hostID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.workspaceMono(.body))
                    .foregroundStyle(WorkspaceTheme.textHi)
                    .workspaceFormRow()
                TextField("Device ID", text: $settings.remoteDeviceID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.workspaceMono(.body))
                    .foregroundStyle(WorkspaceTheme.textHi)
                    .workspaceFormRow()
                SecureField("256-bit encryption key", text: $settings.e2eeKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.workspaceMono(.body))
                    .foregroundStyle(WorkspaceTheme.textHi)
                    .workspaceFormRow()
                Button("Paste Encryption Key") {
                    settings.e2eeKey = (UIPasteboard.general.string ?? "").trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    settings.statusMessage =
                        settings.e2eeKey.isEmpty ? "Pasteboard is empty." : "Encryption key pasted."
                }
                .font(.workspaceUI(.body))
                .workspaceFormRow()
            } header: {
                WorkspaceFormSectionHeader(title: "Remote Mac")
            }

            Section {
                Picker("Push notifications", selection: $settings.pushMode) {
                    ForEach(PushMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .disabled(settings.isSyncingPushMode)
                .font(.workspaceUI(.body))
                .workspaceFormRow()

                if settings.isSyncingPushMode {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(WorkspaceTheme.accent)
                        Text("Syncing…")
                            .font(.workspaceUI(.subheadline))
                            .foregroundStyle(WorkspaceTheme.textLo)
                    }
                    .workspaceFormRow()
                }
            } header: {
                WorkspaceFormSectionHeader(title: "Notifications")
            }
            .onChange(of: settings.pushMode) { _, _ in
                Swift.Task { await settings.synchronizePushMode() }
            }

            Section {
                if settings.deviceToken.isEmpty {
                    ContentUnavailableView(
                        "Not registered yet", systemImage: "iphone.badge.exclamationmark"
                    )
                    .foregroundStyle(WorkspaceTheme.textLo)
                    .frame(maxWidth: .infinity)
                    .workspaceFormRow()
                } else {
                    Text(settings.deviceToken)
                        .font(.workspaceMono(.caption))
                        .foregroundStyle(WorkspaceTheme.textHi)
                        .textSelection(.enabled)
                        .workspaceFormRow()
                }

                Button("Copy Device Token") {
                    UIPasteboard.general.string = settings.deviceToken
                    settings.statusMessage = "Device token copied."
                }
                .disabled(settings.deviceToken.isEmpty)
                .font(.workspaceUI(.body))
                .workspaceFormRow()

                Button(isRequestingPushAuthorization ? "Requesting…" : "Request Push Registration")
                {
                    requestPushRegistration()
                }
                .disabled(isRequestingPushAuthorization)
                .font(.workspaceUI(.body))
                .workspaceFormRow()
            } header: {
                WorkspaceFormSectionHeader(title: "Device Token")
            }

            Section {
                Button("Save Settings") {
                    Swift.Task {
                        await settings.saveSettings()
                    }
                }
                .disabled(settings.isSaving)
                .accessibilityIdentifier("settings.save")
                .font(.workspaceUI(.body, weight: .medium))
                .workspaceFormRow()

                Button(settings.isCheckingHealth ? "Checking…" : "Check Server Health") {
                    Swift.Task { await settings.checkServerHealth() }
                }
                .disabled(settings.isCheckingHealth)
                .font(.workspaceUI(.body, weight: .medium))
                .workspaceFormRow()
            }

            if let statusMessage = settings.statusMessage {
                Section {
                    // Native `.red` is kept for errors; no new tints are introduced —
                    // the text and icon provide the distinction.
                    HStack(spacing: 8) {
                        Image(
                            systemName: statusIsError
                                ? "exclamationmark.triangle" : "checkmark.circle"
                        )
                        .font(.workspaceUI(.subheadline, weight: .medium))
                        .foregroundStyle(statusIsError ? Color.red : WorkspaceTheme.textLo)
                        Text(statusMessage)
                            .font(.workspaceUI(.subheadline))
                            .foregroundStyle(statusIsError ? Color.red : WorkspaceTheme.textLo)
                    }
                    .workspaceFormRow()
                } header: {
                    WorkspaceFormSectionHeader(title: "Status")
                }
            }
        }
        .workspaceFormScreenTheme()
        .workspaceScreenBackground()
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .workspacePrincipalTitle("Settings")
    }

    private var statusIsError: Bool {
        settings.lastSaveError != nil
            || settings.statusMessage?.localizedCaseInsensitiveContains("failed") == true
            || settings.statusMessage?.localizedCaseInsensitiveContains("error") == true
    }

    private func requestPushRegistration() {
        isRequestingPushAuthorization = true
        Swift.Task { @MainActor in
            defer { isRequestingPushAuthorization = false }
            do {
                settings.statusMessage =
                    try await requestPushAuthorization()
                    ? "Push registration requested."
                    : "Push notifications are not authorized."
            } catch {
                settings.statusMessage = error.localizedDescription
            }
        }
    }

}
