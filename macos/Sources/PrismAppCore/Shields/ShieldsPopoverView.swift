import PrismCoreService
import SwiftUI

/// Native SwiftUI popover content for per-site Prism Shields controls.
public struct ShieldsPopoverView: View {
    @ObservedObject private var viewModel: ShieldsPopoverViewModel
    @ObservedObject private var localization = BrowserLocalization.shared

    public init(viewModel: ShieldsPopoverViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: shieldSymbolName)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(shieldAccentColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text(localization.t("shields.title"))
                        .font(.headline)
                    Text(viewModel.origin)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 1) {
                    Text("\(viewModel.blockedCount)")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text(localization.t("shields.blocked"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text(localization.t("shields.protection_level"))
                    .font(.subheadline.weight(.medium))

                Picker(localization.t("shields.protection_level"), selection: Binding(
                    get: { viewModel.mode },
                    set: { viewModel.selectMode($0) }
                )) {
                    Text(localization.t("shields.mode.standard")).tag(ShieldMode.standard)
                    Text(localization.t("shields.mode.aggressive")).tag(ShieldMode.aggressive)
                    Text(localization.t("shields.mode.paused")).tag(ShieldMode.paused)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Text(modeDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 288)
    }

    private var shieldSymbolName: String {
        switch viewModel.mode {
        case .standard:
            return "shield.lefthalf.filled"
        case .aggressive:
            return "checkmark.shield.fill"
        case .paused:
            return "shield.slash"
        }
    }

    private var shieldAccentColor: Color {
        switch viewModel.mode {
        case .standard:
            return .accentColor
        case .aggressive:
            return .purple
        case .paused:
            return .secondary
        }
    }

    private var modeDescription: String {
        switch viewModel.mode {
        case .standard:
            return localization.t("shields.desc.standard")
        case .aggressive:
            return localization.t("shields.desc.aggressive")
        case .paused:
            return localization.t("shields.desc.paused")
        }
    }
}
