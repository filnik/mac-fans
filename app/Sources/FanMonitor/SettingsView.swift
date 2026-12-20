import SwiftUI

/// One tab of Settings, behind the gear in the footer: its sections, top to bottom.
struct SettingsView: View, SettingsRows {
    let model: SettingsModel
    var service = ServiceModel.hidden
    var runaway = GuardSettings()
    var language = LanguageSetting()
    var updates = UpdateSettings()
    /// The previews show the default.
    var loginItem = LoginItemStatus.on
    var tab = SettingsTab.general
    let t: Theme
    let actions: PanelActions

    private var disabled: Bool { !model.link.takesCommands }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            ForEach(tab.sections, id: \.self) { item in
                switch item {
                case .openAtLogin: openAtLoginSection
                case .language: languageSection
                case .calls: callsSection
                case .notifications: notificationsSection
                case .profiles: profilesSection
                case .runaway: runawaySection
                case .fanService: if service.visible { fanServiceSection }
                case .updates: updatesSection
                case .about: aboutSection
                case .donations: donationsSection
                case .help: helpSection
                }
            }
        }
    }

    private var profilesSection: some View {
        section("Profile by power source") {
            row(height: 40) {
                Image(systemName: "powerplug").font(.system(size: 12)).foregroundStyle(t.fg2).frame(width: 16)
                Text("Power adapter").font(.ui(13)).foregroundStyle(t.fg)
                Spacer(minLength: 0)
                ProfileMenu(selected: model.ac, t: t, disabled: disabled) { actions.setProfile(.ac, $0) }
            }
            .padding(.trailing, -2)
            t.sep.frame(height: 0.5).padding(.leading, 38)
            row(height: 40) {
                Image(systemName: "battery.50percent").font(.system(size: 12)).foregroundStyle(t.fg2).frame(width: 16)
                Text("Battery").font(.ui(13)).foregroundStyle(t.fg)
                Spacer(minLength: 0)
                ProfileMenu(selected: model.battery, t: t, disabled: disabled) { actions.setProfile(.battery, $0) }
            }
            .padding(.trailing, -2)
        } note: {
            model.link.reason
                ?? String(localized: "fancurve switches profile when you plug in or unplug. The Profile menu in Overview changes the one for the power source in use.")
        }
    }

    private var fanServiceSection: some View {
        section("Fan service", report: service.report, noteDetail: service.powerHistoryNote) {
            row(height: 44) {
                Circle().fill(service.healthy ? t.green : t.amber).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(service.title).font(.ui(13)).foregroundStyle(t.fg).lineLimit(1)
                Spacer(minLength: 0)
                ForEach(service.buttons, id: \.title) { button in
                    Button { actions.service(button.action) } label: {
                        Text(button.title).font(.ui(12, button.primary ? .semibold : .medium))
                            .foregroundStyle(button.primary ? .white : t.fg)
                            .fixedSize()
                            .padding(.horizontal, 10)
                            .frame(height: 24)
                            .background(
                                button.primary ? t.manualButton : t.control, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(service.busy)
                    .opacity(service.busy ? 0.5 : 1)
                }
            }
        } note: {
            service.note
        }
    }

    /// No note: the sheet says what happens.
    private var helpSection: some View {
        section("Help") {
            Button(action: actions.report) {
                row(height: 40) {
                    Text("Report a Problem…").font(.ui(13)).foregroundStyle(t.fg)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(t.fg3)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// The app's name and version (with the build, as macOS's own About panel), from its bundle, and the update check.
    private var aboutSection: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Fan Monitor").font(.ui(13, .semibold)).foregroundStyle(t.fg)
                if let version = updates.version {
                    Text(String(localized: "Version \(version.version) (\(version.build.formatted(.number.grouping(.never))))"))
                        .font(.ui(12)).foregroundStyle(t.fg2)
                }
            }
            Spacer(minLength: 0)
            Button(String(localized: "Check for Updates…"), action: actions.checkForUpdates)
                .controlSize(.small).disabled(!updates.canCheck)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 52)
        .background(t.group, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(t.groupBorder, lineWidth: 0.5))
    }
}

extension SettingsView {
    static var openAtLoginTitle: String { String(localized: "Open at login") }

    /// The switch reads what macOS has now, which System Settings can change too.
    var openAtLoginSection: some View {
        section("Startup") {
            row(height: 44) {
                Text(Self.openAtLoginTitle).font(.ui(13)).foregroundStyle(loginItem.changeable ? t.fg : t.fg3)
                Spacer(minLength: 0)
                if loginItem == .needsApproval {
                    Button(action: actions.openLoginItems) {
                        Text(String(localized: "Login Items…")).font(.ui(12, .semibold)).foregroundStyle(.white)
                            .fixedSize()
                            .padding(.horizontal, 10)
                            .frame(height: 24)
                            .background(t.manualButton, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                SettingsSwitch(on: loginItem == .on, label: Self.openAtLoginTitle, disabled: !loginItem.changeable, t: t) {
                    actions.toggleOpenAtLogin()
                }
            }
        } note: {
            switch loginItem {
            case .on, .off:
                String(localized: "The fan service runs either way. Without Fan Monitor open, nothing quiets the fans during calls, stops runaway commands or installs updates.")
            case .needsApproval:
                String(localized: "Turn Fan Monitor on under Open at Login in System Settings › General › Login Items & Extensions.")
            case .unavailable:
                String(localized: "This build isn’t an app macOS can open at login.")
            case .notInApplications:
                String(localized: "Move Fan Monitor to the Applications folder to open it at login.")
            }
        }
        .onAppear(perform: actions.refreshLoginItem)
    }

    /// The popup's 1 €, any time: the same PayPal page, and the popup waits six months again.
    var donationsSection: some View {
        section("Donations") {
            row(height: 44) {
                Text(String(localized: "Free to use. If it helps you, you can support it."))
                    .font(.ui(13)).foregroundStyle(t.fg).fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 8)
                Spacer(minLength: 0)
                Button { actions.donate(.donate) } label: {
                    Text(String(localized: "Donate 1 €")).font(.ui(12, .semibold)).foregroundStyle(.white)
                        .fixedSize()
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(t.manualButton, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(String(localized: "Opens PayPal in your browser"))
            }
        }
    }

    var updatesSection: some View {
        let options = updates.preferences
        let flags = [options.checks, options.downloads].map { value in
            Binding(get: { value }, set: { actions.setAutomaticUpdates($0) })
        }
        let label = String(localized: "Automatic updates")
        // It only means something while updates install by themselves.
        let notifyOff = !updates.available || !options.automatic
        let notifyLabel = String(localized: "Notify after an automatic update")
        return section("Updates") {
            row(height: 40) {
                Text(label).font(.ui(13)).foregroundStyle(t.fg)
                Spacer(minLength: 0)
                if options.checks && !options.downloads {
                    Text(String(localized: "Checks only")).font(.ui(11)).foregroundStyle(t.fg2)
                }
                Toggle(label, sources: flags, isOn: \.self)
                    .labelsHidden().toggleStyle(.checkbox).disabled(!updates.available)
            }
            t.sep.frame(height: 0.5).padding(.leading, 12)
            row(height: 40) {
                Text(notifyLabel).font(.ui(13)).foregroundStyle(notifyOff ? t.fg3 : t.fg)
                Spacer(minLength: 0)
                Toggle(notifyLabel, isOn: Binding(get: { updates.notify }, set: { actions.setUpdateNotice($0) }))
                    .labelsHidden().toggleStyle(.checkbox).disabled(notifyOff)
            }
        } note: {
            updates.available ? "" : String(localized: "Updates are available in the Developer ID release.")
        }
    }

    /// The app and its language, as in System Settings' list of apps: System, or one of the four in its own words.
    var languageSection: some View {
        section("Language") {
            row(height: 40) {
                Text(verbatim: "Fan Monitor").font(.ui(13)).foregroundStyle(t.fg)
                Spacer(minLength: 0)
                Menu {
                    ForEach(AppLanguage.allCases, id: \.self) { item in
                        if item == .english { Divider() }
                        Toggle(item.name, isOn: Binding(get: { item == language.choice }, set: { _ in actions.setLanguage(item) }))
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(language.choice.name).font(.ui(12, .medium))
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold)).opacity(0.7)
                    }
                    .foregroundStyle(language.busy ? t.fg3 : t.fg)
                    .padding(.leading, 9).padding(.trailing, 6)
                    .frame(height: 24)
                    .background(t.control, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .disabled(language.busy)
                .accessibilityLabel(String(localized: "Language: \(language.choice.name)"))
            }
            .padding(.trailing, -2)
        } note: {
            language.failed
                ? String(localized: "Fan Monitor couldn’t restart itself. Quit it and open it again to use the new language.")
                : String(localized: "Fan Monitor restarts to change language.")
        }
    }
}
