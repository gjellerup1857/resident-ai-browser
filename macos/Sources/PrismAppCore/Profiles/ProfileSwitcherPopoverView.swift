import AppKit
import SwiftUI

// MARK: - Action Callbacks for Integration Layer

/// Decoupled callbacks emitted by `ProfileSwitcherPopoverView` and `ProfileSwitcherPopoverController`
/// so `BrowserWindowController` / `UnifiedToolbarView` can react to profile switches and guest windows.
public struct ProfileSwitcherActions {
    public var onDidSwitchProfile: (BrowserProfile) -> Void
    public var onDidCreateProfile: (BrowserProfile) -> Void
    public var onDidOpenGuestProfile: (BrowserProfile) -> Void
    public var onDidRequestManageProfiles: (() -> Void)?

    public init(
        onDidSwitchProfile: @escaping (BrowserProfile) -> Void = { _ in },
        onDidCreateProfile: @escaping (BrowserProfile) -> Void = { _ in },
        onDidOpenGuestProfile: @escaping (BrowserProfile) -> Void = { _ in },
        onDidRequestManageProfiles: (() -> Void)? = nil
    ) {
        self.onDidSwitchProfile = onDidSwitchProfile
        self.onDidCreateProfile = onDidCreateProfile
        self.onDidOpenGuestProfile = onDidOpenGuestProfile
        self.onDidRequestManageProfiles = onDidRequestManageProfiles
    }
}

// MARK: - Native AppKit NSPopover Controller

/// Pure native AppKit `NSPopover` controller presenting the Brave-style multi-profile switcher card.
@MainActor
public final class ProfileSwitcherPopoverController: NSObject, NSPopoverDelegate {
    public static let popoverWidth: CGFloat = 304

    private let popover: NSPopover
    private var hostingController: NSHostingController<ProfileSwitcherPopoverView>?
    private weak var anchorWindow: NSWindow?

    /// Invoked immediately before the popover opens so the host window can release Live CEF focus.
    public var onWillPresent: (() -> Void)?
    /// Invoked immediately after the popover closes so the host window can restore focus if desired.
    public var onDidClose: (() -> Void)?

    public var isShown: Bool {
        popover.isShown
    }

    public override init() {
        self.popover = NSPopover()
        super.init()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
    }

    /// Presents the profile switcher popover anchored to a toolbar profile avatar button.
    public func present(
        relativeTo positioningRect: NSRect,
        of positioningView: NSView,
        preferredEdge: NSRectEdge = .minY,
        manager: BrowserProfileManager = .shared,
        actions: ProfileSwitcherActions = ProfileSwitcherActions()
    ) {
        let hostWindow = positioningView.window
        anchorWindow = hostWindow

        // Release Live CEF keyboard/IME ownership before presenting so macOS Bopomofo/CJK IME works reliably.
        hostWindow?.makeFirstResponder(nil)
        onWillPresent?()
        NotificationCenter.default.post(
            name: .prismPopoverWillPresentTextInput,
            object: hostWindow
        )

        let rootView = ProfileSwitcherPopoverView(
            manager: manager,
            actions: actions,
            onRequestClose: { [weak self] in
                self?.close()
            }
        )

        let controller = NSHostingController(rootView: rootView)
        if #available(macOS 13.0, *) {
            controller.sizingOptions = .preferredContentSize
        }
        hostingController = controller
        popover.contentViewController = controller

        controller.view.layoutSubtreeIfNeeded()
        let fittingSize = controller.view.fittingSize
        popover.contentSize = NSSize(
            width: Self.popoverWidth,
            height: max(260, min(520, fittingSize.height))
        )
        popover.show(
            relativeTo: positioningRect,
            of: positioningView,
            preferredEdge: preferredEdge
        )
        NativeIMETextField.promotePopoverWindowToKey(
            popover: popover,
            anchorWindow: hostWindow
        )
    }

    public func close() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    public func popoverDidShow(_ notification: Notification) {
        NativeIMETextField.promotePopoverWindowToKey(
            popover: popover,
            anchorWindow: anchorWindow
        )
    }

    public func popoverDidClose(_ notification: Notification) {
        let closingWindow = anchorWindow
        anchorWindow = nil
        onDidClose?()
        NotificationCenter.default.post(
            name: .prismPopoverDidCloseTextInput,
            object: closingWindow
        )
    }
}

// MARK: - Popover Routing State

private enum ProfilePopoverPage: Equatable {
    case overview
    case create
    case edit(profileID: String)
    case signIn(profileID: String)
    case manage
}

// MARK: - Palette

private struct ProfilePopoverPalette {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }

    var background: Color {
        isDark ? Color(profileHex: 0x1E1F24) : Color(profileHex: 0xFFFFFF)
    }

    var cardFill: Color {
        isDark ? Color(profileHex: 0x262830) : Color(profileHex: 0xF5F6FA)
    }

    var border: Color {
        isDark ? Color(profileHex: 0x32343D) : Color(profileHex: 0xD8DCE6)
    }

    var divider: Color {
        isDark ? Color(profileHex: 0x2E3038) : Color(profileHex: 0xE6E9F0)
    }

    var hoverFill: Color {
        isDark ? Color(profileHex: 0x2D303A) : Color(profileHex: 0xEFF1F6)
    }

    var fieldFill: Color {
        isDark ? Color(profileHex: 0x15161A) : Color(profileHex: 0xFFFFFF)
    }

    var fieldBorder: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.16)
    }

    var primaryText: Color {
        isDark ? Color.white.opacity(0.93) : Color(profileHex: 0x1B1D24)
    }

    var secondaryText: Color {
        isDark ? Color(profileHex: 0x9599A8) : Color(profileHex: 0x676D7C)
    }

    var iconColor: Color {
        isDark ? Color.white.opacity(0.84) : Color(profileHex: 0x2F3440)
    }

    var accentPurple: Color {
        Color(profileHex: 0x737ADE)
    }

    var destructiveRed: Color {
        Color(profileHex: 0xEF5350)
    }
}

// MARK: - SwiftUI Profile Switcher View

/// Pure native SwiftUI profile switcher card hosted inside `ProfileSwitcherPopoverController`.
@MainActor
public struct ProfileSwitcherPopoverView: View {
    @ObservedObject public var manager: BrowserProfileManager
    public let actions: ProfileSwitcherActions
    public let onRequestClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var page: ProfilePopoverPage = .overview
    @State private var draftName: String = ""
    @State private var draftColorHex: UInt32 = BrowserPreferencesStore.defaultProfileAccentColorHex
    @State private var draftIconName: String = BrowserProfile.defaultIconName
    @State private var draftAccountLabel: String = ""
    @State private var draftEmail: String = ""
    @State private var errorMessage: String?
    @State private var isProfileNameFocused: Bool = false
    @State private var isAccountLabelFocused: Bool = false
    @State private var isEmailFocused: Bool = false

    private var palette: ProfilePopoverPalette {
        ProfilePopoverPalette(colorScheme: colorScheme)
    }

    public init(
        manager: BrowserProfileManager = .shared,
        actions: ProfileSwitcherActions = ProfileSwitcherActions(),
        onRequestClose: @escaping () -> Void = {}
    ) {
        self.manager = manager
        self.actions = actions
        self.onRequestClose = onRequestClose
    }

    private var otherProfiles: [BrowserProfile] {
        manager.profiles.filter { $0.id != manager.activeProfile.id }
    }

    public var body: some View {
        VStack(spacing: 0) {
            switch page {
            case .overview:
                overviewContent
            case .create:
                profileEditorForm(
                    headerTitle: "新增設定檔",
                    submitTitle: "建立設定檔",
                    editingProfileID: nil
                )
            case .edit(let profileID):
                profileEditorForm(
                    headerTitle: "編輯設定檔",
                    submitTitle: "儲存變更",
                    editingProfileID: profileID
                )
            case .signIn(let profileID):
                signInForm(for: profileID)
            case .manage:
                manageProfilesContent
            }
        }
        .frame(width: ProfileSwitcherPopoverController.popoverWidth)
        .background(palette.background)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    // MARK: - Overview Page

    private var overviewContent: some View {
        VStack(spacing: 0) {
            activeProfileHeaderCard
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 10)

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.destructiveRed)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            sectionDivider

            if !otherProfiles.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("其他設定檔")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.secondaryText)
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                        .padding(.bottom, 4)

                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 2) {
                            ForEach(otherProfiles) { profile in
                                otherProfileRow(profile)
                            }
                        }
                    }
                    .frame(maxHeight: 168)
                }
                .padding(.bottom, 6)

                sectionDivider
            }

            VStack(spacing: 2) {
                actionRow(symbol: "plus.circle", title: "新增設定檔") {
                    beginCreateProfile()
                }
                actionRow(symbol: "person.crop.circle.badge.questionmark", title: "開啟訪客視窗") {
                    let guest = manager.createGuestProfile(broadcast: false)
                    onRequestClose()
                    actions.onDidOpenGuestProfile(guest)
                }
                actionRow(symbol: "slider.horizontal.3", title: "管理設定檔") {
                    if let externalHandler = actions.onDidRequestManageProfiles {
                        onRequestClose()
                        externalHandler()
                    } else {
                        errorMessage = nil
                        page = .manage
                    }
                }
            }
            .padding(.vertical, 6)
        }
    }

    private var activeProfileHeaderCard: some View {
        let current = manager.activeProfile
        return VStack(spacing: 10) {
            HStack(spacing: 12) {
                ProfileAvatarCircle(profile: current, size: 42)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(current.name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(palette.primaryText)
                            .lineLimit(1)

                        if current.isSignedIn {
                            Text("已登入")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.accentPurple)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(palette.accentPurple.opacity(0.16))
                                .clipShape(Capsule())
                        }
                    }

                    Text(current.statusSubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.secondaryText)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    beginEditProfile(current)
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.iconColor)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(palette.hoverFill)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("編輯此設定檔")
            }

            HStack(spacing: 8) {
                if current.isSignedIn {
                    Button {
                        do {
                            _ = try manager.signOut(profileID: current.id)
                            errorMessage = nil
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    } label: {
                        Text("登出帳號")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.primaryText)
                            .frame(maxWidth: .infinity)
                            .frame(height: 26)
                            .background(palette.background)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(palette.border, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        beginSignIn(current)
                    } label: {
                        Text("登入使用者帳號")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 26)
                            .background(palette.accentPurple)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(palette.cardFill)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(palette.border.opacity(0.6), lineWidth: 1)
        )
    }

    private func otherProfileRow(_ profile: BrowserProfile) -> some View {
        ProfilePopoverHoverRow(palette: palette) {
            do {
                let switched = try manager.switchProfile(to: profile.id)
                errorMessage = nil
                onRequestClose()
                actions.onDidSwitchProfile(switched)
            } catch {
                errorMessage = error.localizedDescription
            }
        } content: {
            HStack(spacing: 10) {
                ProfileAvatarCircle(profile: profile, size: 26)

                VStack(alignment: .leading, spacing: 1) {
                    Text(profile.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.primaryText)
                        .lineLimit(1)

                    if profile.isSignedIn, let email = profile.email, !email.isEmpty {
                        Text(email)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.secondaryText)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                Image(systemName: "arrow.right")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.secondaryText)
            }
        }
    }

    // MARK: - Create / Edit Profile Form

    private func profileEditorForm(
        headerTitle: String,
        submitTitle: String,
        editingProfileID: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            subpageHeader(title: headerTitle)
            sectionDivider

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Circle()
                        .fill(Color(profileHex: draftColorHex))
                        .frame(width: 40, height: 40)
                        .overlay(
                            Image(systemName: draftIconName)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Color.white)
                        )

                    NativeIMETextField(
                        "設定檔名稱（例如：工作）",
                        text: $draftName,
                        fontSize: 13,
                        autoFocus: true,
                        onSubmit: {
                            submitProfileForm(editingProfileID: editingProfileID)
                        },
                        onFocusChanged: { focused in
                            isProfileNameFocused = focused
                        }
                    )
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(palette.fieldFill)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(
                                isProfileNameFocused ? palette.accentPurple : palette.fieldBorder,
                                lineWidth: isProfileNameFocused ? 1.5 : 1
                            )
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("代表色")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.secondaryText)

                    HStack(spacing: 10) {
                        ForEach(ProfileAccentSwatch.allSwatches) { swatch in
                            let isSelected = draftColorHex == swatch.hex
                            Button {
                                draftColorHex = swatch.hex
                            } label: {
                                Circle()
                                    .fill(Color(profileHex: swatch.hex))
                                    .frame(width: 22, height: 22)
                                    .overlay(
                                        Circle()
                                            .stroke(
                                                isSelected ? palette.primaryText : Color.clear,
                                                lineWidth: 2
                                            )
                                            .padding(-2.5)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(swatch.name)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("頭像圖示")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.secondaryText)

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                        ForEach(BrowserProfile.selectableIcons) { entry in
                            let isSelected = draftIconName == entry.symbol
                            Button {
                                draftIconName = entry.symbol
                            } label: {
                                VStack(spacing: 3) {
                                    Image(systemName: entry.symbol)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(isSelected ? Color.white : palette.iconColor)
                                    Text(entry.label)
                                        .font(.system(size: 10))
                                        .foregroundStyle(isSelected ? Color.white.opacity(0.92) : palette.secondaryText)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(isSelected ? palette.accentPurple : palette.cardFill)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.destructiveRed)
                }

                HStack(spacing: 8) {
                    Button("取消") {
                        errorMessage = nil
                        page = .overview
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.primaryText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    .background(palette.cardFill)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                    Button(submitTitle) {
                        submitProfileForm(editingProfileID: editingProfileID)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    .background(palette.accentPurple)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .padding(.top, 2)
            }
            .padding(14)
        }
    }

    // MARK: - Local Account Sign-In Form

    private func signInForm(for profileID: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            subpageHeader(title: "登入使用者帳號")
            sectionDivider

            VStack(alignment: .leading, spacing: 10) {
                Text("帳號標籤僅用於本機設定檔識別，憑證受 macOS Keychain 保護。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.secondaryText)

                VStack(alignment: .leading, spacing: 4) {
                    Text("顯示名稱")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.secondaryText)
                    NativeIMETextField(
                        "例如：王小明",
                        text: $draftAccountLabel,
                        fontSize: 13,
                        autoFocus: true,
                        onFocusChanged: { focused in
                            isAccountLabelFocused = focused
                        }
                    )
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(palette.fieldFill)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(
                                isAccountLabelFocused ? palette.accentPurple : palette.fieldBorder,
                                lineWidth: isAccountLabelFocused ? 1.5 : 1
                            )
                    )
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("電子郵件（選填）")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.secondaryText)
                    NativeIMETextField(
                        "name@example.com",
                        text: $draftEmail,
                        fontSize: 13,
                        autoFocus: false,
                        onSubmit: {
                            submitSignIn(for: profileID)
                        },
                        onFocusChanged: { focused in
                            isEmailFocused = focused
                        }
                    )
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(palette.fieldFill)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(
                                isEmailFocused ? palette.accentPurple : palette.fieldBorder,
                                lineWidth: isEmailFocused ? 1.5 : 1
                            )
                    )
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.destructiveRed)
                }

                HStack(spacing: 8) {
                    Button("取消") {
                        errorMessage = nil
                        page = .overview
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.primaryText)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    .background(palette.cardFill)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                    Button("完成登入") {
                        submitSignIn(for: profileID)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 30)
                    .background(palette.accentPurple)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .padding(.top, 4)
            }
            .padding(14)
        }
    }

    // MARK: - Manage Profiles Page

    private var manageProfilesContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            subpageHeader(title: "管理設定檔")
            sectionDivider

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 6) {
                    ForEach(manager.profiles) { profile in
                        let isActive = profile.id == manager.activeProfile.id
                        HStack(spacing: 10) {
                            ProfileAvatarCircle(profile: profile, size: 28)

                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 5) {
                                    Text(profile.name)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(palette.primaryText)
                                        .lineLimit(1)
                                    if isActive {
                                        Text("使用中")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(palette.accentPurple)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(palette.accentPurple.opacity(0.15))
                                            .clipShape(Capsule())
                                    }
                                }
                                Text(profile.statusSubtitle)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.secondaryText)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            Button {
                                beginEditProfile(profile)
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.iconColor)
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .help("編輯")

                            Button {
                                do {
                                    _ = try manager.deleteProfile(id: profile.id, removeStorageFiles: true)
                                    errorMessage = nil
                                } catch {
                                    errorMessage = error.localizedDescription
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12))
                                    .foregroundStyle(
                                        manager.profiles.count > 1
                                            ? palette.destructiveRed
                                            : palette.secondaryText.opacity(0.4)
                                    )
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .disabled(manager.profiles.count <= 1)
                            .help(manager.profiles.count > 1 ? "刪除設定檔" : "至少須保留一個設定檔")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(palette.cardFill)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(12)
            }
            .frame(maxHeight: 240)

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.destructiveRed)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            sectionDivider

            actionRow(symbol: "plus.circle", title: "新增設定檔") {
                beginCreateProfile()
            }
            .padding(.vertical, 6)
        }
    }

    // MARK: - Shared UI Components & Actions

    private func subpageHeader(title: String) -> some View {
        HStack(spacing: 8) {
            Button {
                errorMessage = nil
                page = .overview
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.iconColor)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(palette.primaryText)

            Spacer()
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
    }

    private func actionRow(
        symbol: String,
        title: String,
        action: @escaping () -> Void
    ) -> some View {
        ProfilePopoverHoverRow(palette: palette, action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13.5, weight: .regular))
                    .foregroundStyle(palette.iconColor)
                    .frame(width: 18, alignment: .center)

                Text(title)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(palette.primaryText)

                Spacer()
            }
        }
    }

    private var sectionDivider: some View {
        Rectangle()
            .fill(palette.divider)
            .frame(height: 1)
    }

    private func beginCreateProfile() {
        let swatches = ProfileAccentSwatch.allSwatches
        draftName = ""
        draftColorHex = swatches[manager.profiles.count % max(1, swatches.count)].hex
        draftIconName = BrowserProfile.defaultIconName
        errorMessage = nil
        page = .create
    }

    private func beginEditProfile(_ profile: BrowserProfile) {
        draftName = profile.name
        draftColorHex = profile.avatarColorHex
        draftIconName = profile.iconName
        errorMessage = nil
        page = .edit(profileID: profile.id)
    }

    private func beginSignIn(_ profile: BrowserProfile) {
        draftAccountLabel = profile.accountLabel ?? profile.name
        draftEmail = profile.email ?? ""
        errorMessage = nil
        page = .signIn(profileID: profile.id)
    }

    private func submitProfileForm(editingProfileID: String?) {
        NativeIMETextField.commitActiveIMEComposition()
        do {
            if let editingProfileID {
                _ = try manager.updateProfile(
                    id: editingProfileID,
                    name: draftName,
                    avatarColorHex: draftColorHex,
                    iconName: draftIconName
                )
                errorMessage = nil
                page = .overview
            } else {
                let created = try manager.createProfile(
                    name: draftName,
                    avatarColorHex: draftColorHex,
                    iconName: draftIconName,
                    switchImmediately: true
                )
                errorMessage = nil
                page = .overview
                onRequestClose()
                actions.onDidCreateProfile(created)
                actions.onDidSwitchProfile(created)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func submitSignIn(for profileID: String) {
        NativeIMETextField.commitActiveIMEComposition()
        do {
            _ = try manager.signIn(
                profileID: profileID,
                accountLabel: draftAccountLabel,
                email: draftEmail
            )
            errorMessage = nil
            page = .overview
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Supporting Reusable Views

/// Circular colored avatar badge rendered for a `BrowserProfile` inside the switcher popover or toolbar.
public struct ProfileAvatarCircle: View {
    public let profile: BrowserProfile
    public let size: CGFloat

    public init(profile: BrowserProfile, size: CGFloat = 28) {
        self.profile = profile
        self.size = size
    }

    public var body: some View {
        Circle()
            .fill(Color(profileHex: profile.avatarColorHex))
            .frame(width: size, height: size)
            .overlay {
                if profile.isGuest || profile.iconName != BrowserProfile.defaultIconName {
                    Image(systemName: profile.iconName)
                        .font(.system(size: size * 0.44, weight: .semibold))
                        .foregroundStyle(Color.white)
                } else {
                    Text(profile.badgeInitial)
                        .font(.system(size: size * 0.46, weight: .bold))
                        .foregroundStyle(Color.white)
                }
            }
    }
}

private struct ProfilePopoverHoverRow<Content: View>: View {
    let palette: ProfilePopoverPalette
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            content()
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isHovered ? palette.hoverFill : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private extension Color {
    init(profileHex hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}
