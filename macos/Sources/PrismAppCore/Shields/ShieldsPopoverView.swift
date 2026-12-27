import PrismCoreService
import SwiftUI

/// Native SwiftUI popover content for per-site Prism Shields controls.
public struct ShieldsPopoverView: View {
    @ObservedObject private var viewModel: ShieldsPopoverViewModel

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
                    Text("Prism Shields")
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
                    Text("Blocked")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Site Protection Level")
                    .font(.subheadline.weight(.medium))

                Picker("Protection Level", selection: Binding(
                    get: { viewModel.mode },
                    set: { viewModel.selectMode($0) }
                )) {
                    Text("Standard").tag(ShieldMode.standard)
                    Text("Aggressive").tag(ShieldMode.aggressive)
                    Text("Paused").tag(ShieldMode.paused)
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
        .frame(width: 300)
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
            return "Blocks ads, trackers, and strips tracking parameters (UTM/fbclid) while preserving site compatibility."
        case .aggressive:
            return "Strict ad, tracker, and third-party script blocking with enhanced cosmetic filtering."
        case .paused:
            return "Shields are temporarily paused for this site. Ads and trackers are allowed."
        }
    }
}
