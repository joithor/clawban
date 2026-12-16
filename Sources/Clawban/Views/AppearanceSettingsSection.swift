import SwiftUI

/// Settings → Appearance: sync Clawban's colors with T3 Code's active theme (including custom themes) or pick a preset.
struct AppearanceSettingsSection: View {
    @Environment(ThemeStore.self) private var themes
    @AppStorage(Theme.statusColorsKey) private var statusColors = false
    @AppStorage(Theme.loudWorkingKey) private var loudWorking = false

    private struct Option: Identifiable {
        var id: String
        var title: String
        var subtitle: String? = nil
    }

    private var swatchOptions: [Option] {
        var list = [
            Option(id: ThemeStore.syncSelection, title: "Sync with T3"),
            Option(id: T3BuiltInThemes.classicID, title: "Classic"),
        ]
        for preset in T3BuiltInThemes.all {
            list.append(Option(id: preset.id, title: preset.name))
        }
        for custom in themes.customThemes {
            list.append(Option(id: custom.id, title: custom.name))
        }
        return list
    }

    var body: some View {
        @Bindable var themes = themes
        Section {
            Picker("Theme", selection: $themes.selection) {
                Text("Sync with T3 Code").tag(ThemeStore.syncSelection)
                Divider()
                Text("Clawban Classic").tag(T3BuiltInThemes.classicID)
                ForEach(T3BuiltInThemes.all) { preset in
                    Text(preset.name).tag(preset.id)
                }
                if !themes.customThemes.isEmpty {
                    Divider()
                    ForEach(themes.customThemes) { custom in
                        Text(custom.name).tag(custom.id)
                    }
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84, maximum: 110), spacing: 8)], spacing: 8) {
                ForEach(swatchOptions) { opt in
                    ThemeSwatchTile(
                        title: opt.title,
                        palette: themes.previewPalette(for: opt.id),
                        selected: themes.selection == opt.id,
                        syncedBadge: opt.id == ThemeStore.syncSelection
                    ) {
                        themes.selection = opt.id
                    }
                }
            }
            .padding(.vertical, 4)

            if themes.isSyncingWithT3 {
                HStack(spacing: 8) {
                    Circle()
                        .fill(themes.palette.accent)
                        .frame(width: 8, height: 8)
                    Text(themes.syncStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") { themes.refreshFromT3() }
                        .controlSize(.small)
                }
            }

            Toggle("Color columns and cards by status", isOn: $statusColors)
                .help("Tints each column and its cards in the column's color: Backlog, To Do, In Progress and so on.")

            Toggle("Louder cards while an agent is working", isOn: $loudWorking)
                .help("A card an agent is working on gets a brighter purple fill, a stronger border and a glow.")

            if themes.selectionSupportsAppearancePicker {
                Picker("Appearance", selection: $themes.appearanceMode) {
                    ForEach(AppearanceMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }
        } header: {
            Text("Appearance")
        } footer: {
            Text("Sync with T3 Code follows your active T3 theme, light/dark appearance, split light/dark halves, "
                 + "and custom themes in ~/.t3/userdata/themes.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear { themes.refreshFromT3() }
    }
}

private struct ThemeSwatchTile: View {
    var title: String
    var palette: ThemePalette
    var selected: Bool
    var syncedBadge: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                // Mini board preview: sidebar on the left, two lifted cards + accent bar on the right.
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(palette.sidebar)
                        .frame(width: 14)
                    VStack(alignment: .leading, spacing: 3) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(palette.accent)
                            .frame(width: 24, height: 4)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(palette.card)
                            .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(palette.hairline, lineWidth: 0.5))
                            .frame(height: 10)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(palette.card)
                            .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(palette.hairline, lineWidth: 0.5))
                            .frame(height: 8)
                    }
                    .padding(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.column, in: RoundedRectangle(cornerRadius: 3))
                }
                .padding(4)
                .frame(height: 40)
                .background(palette.canvas, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(selected ? palette.accent : palette.hairlineStrong, lineWidth: selected ? 1.75 : 0.75))

                HStack(spacing: 3) {
                    if syncedBadge {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(selected ? palette.accent : .secondary)
                    }
                    Text(title)
                        .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// View → Theme menu for quick switching without opening Settings.
struct ThemeCommands: Commands {
    @Bindable var themes: ThemeStore

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Menu("Theme") {
                Picker("Theme", selection: $themes.selection) {
                    Text("Sync with T3 Code").tag(ThemeStore.syncSelection)
                    Divider()
                    Text("Clawban Classic").tag(T3BuiltInThemes.classicID)
                    ForEach(T3BuiltInThemes.all) { preset in
                        Text(preset.name).tag(preset.id)
                    }
                    if !themes.customThemes.isEmpty {
                        Divider()
                        ForEach(themes.customThemes) { custom in
                            Text(custom.name).tag(custom.id)
                        }
                    }
                }
                .pickerStyle(.inline)

                if themes.selectionSupportsAppearancePicker {
                    Divider()
                    Picker("Appearance", selection: $themes.appearanceMode) {
                        ForEach(AppearanceMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.inline)
                }
            }
        }
    }
}
