import SwiftUI

struct FunctionKeyBar: View {
    @EnvironmentObject private var appModel: AppViewModel

    var body: some View {
        HStack(spacing: 4) {
            key("F3", String(localized: "View"), .view)
            key("F4", String(localized: "Edit"), .edit)
            key("F5", String(localized: "Copy"), .copy)
            key("F6", String(localized: "Move"), .moveOrRename)
            key("F7", String(localized: "Folder"), .newFolder)
            TrashKey(panel: appModel.activePanel) { appModel.perform(.trash) }
            Button {
                appModel.toggleHiddenFiles()
            } label: {
                VStack(spacing: 1) {
                    Text("⌘⇧.")
                        .font(.caption.weight(.bold))
                    Text("Hidden")
                        .font(.caption2)
                }
                .frame(maxWidth: .infinity)
            }
            Button {
                // Same route as the F10 key and the menu: confirmTerminateIfNeeded()
                // does nothing while a sheet, such as the editor, is open.
                appModel.confirmTerminateIfNeeded()
            } label: {
                VStack(spacing: 1) {
                    Text("F10")
                        .font(.caption.weight(.bold))
                    Text(String(localized: "Quit"))
                        .font(.caption2)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    /// Keep the wording neutral until a local, writable volume is known.
    static func trashLabel(useDelete: Bool) -> String {
        useDelete ? String(localized: "Delete") : String(localized: "Trash")
    }

    private func key(_ shortcut: String, _ label: String, _ action: CommanderAction) -> some View {
        Button {
            appModel.perform(action)
        } label: {
            VStack(spacing: 1) {
                Text(shortcut)
                    .font(.caption.weight(.bold))
                Text(label)
                    .font(.caption2)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

/// F8, labelled after the active panel: it observes the panel, so the label
/// follows when the panel moves between local folders and an SSH server.
private struct TrashKey: View {
    @ObservedObject var panel: PanelViewModel
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(verbatim: "F8")
                    .font(.caption.weight(.bold))
                Text(FunctionKeyBar.trashLabel(useDelete: panel.usesDeleteLabel))
                    .font(.caption2)
            }
            .frame(maxWidth: .infinity)
        }
    }
}
