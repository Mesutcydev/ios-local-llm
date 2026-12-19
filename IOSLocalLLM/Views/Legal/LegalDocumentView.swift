import SwiftUI

// MARK: - LegalDocumentView
// Renders any of the long-form legal texts (Privacy, EULA, AI Disclaimer)
// with consistent typography and an optional "I Agree" action button.

struct LegalDocumentView: View {

    let title: String
    let markdown: String
    let externalURL: String?
    /// When non-nil, shown as a primary action button at the bottom.
    let primaryAction: (label: String, run: () -> Void)?
    /// When non-nil, shown as a secondary destructive action.
    let secondaryAction: (label: String, run: () -> Void)?

    init(
        title: String,
        markdown: String,
        externalURL: String? = nil,
        primaryAction: (label: String, run: () -> Void)? = nil,
        secondaryAction: (label: String, run: () -> Void)? = nil
    ) {
        self.title = title
        self.markdown = markdown
        self.externalURL = externalURL
        self.primaryAction = primaryAction
        self.secondaryAction = secondaryAction
    }

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    MarkdownTextView(markdown: markdown, isDocument: true)
                        .padding(.horizontal, Space.m)
                        .padding(.top, Space.s)
                        .padding(.bottom, Space.l)
                }

                if primaryAction != nil || secondaryAction != nil {
                    Rectangle().fill(T.rule).frame(height: 1)
                    actionBar
                        .padding(.horizontal, Space.m)
                        .padding(.vertical, Space.s)
                        .kClearGlass(in: Rectangle(), fallbackFill: T.surface)
                }
            }
            .background(LiquidPinkBackdrop())
            .navigationTitle(title.tr)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                if let urlStr = externalURL, let url = URL(string: urlStr) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Link(destination: url) {
                            Image(systemName: "safari").foregroundColor(T.accent)
                        }
                        .accessibilityLabel("Open in Safari".tr)
                    }
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done".tr, systemImage: "checkmark") { dismiss() }
                            .foregroundColor(T.ink)
                    }
                }
                if externalURL != nil {
                    // URL-bearing sheets keep Safari on the trailing side, so
                    // they need their own way out (Catalyst can't swipe down).
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Close".tr, systemImage: "xmark") { dismiss() }
                            .foregroundColor(T.ink)
                            .accessibilityIdentifier("legal.document.close")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var actionBar: some View {
        HStack(spacing: Space.s) {
            if let secondary = secondaryAction {
                Button(role: .destructive) {
                    secondary.run()
                } label: {
                    Text(secondary.label.lowercased())
                        .font(T.mono(13, .semibold))
                        .foregroundColor(T.bad)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Space.s)
                        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.bad.opacity(0.10)))
                }
                .buttonStyle(.plain)
            }
            if let primary = primaryAction {
                Button {
                    HapticManager.impact(.medium)
                    primary.run()
                } label: {
                    Text(primary.label.lowercased())
                        .font(T.mono(13, .semibold))
                        .frame(maxWidth: .infinity)
                }
                .glassButton(prominent: true)
                .controlSize(.large)
            }
        }
    }
}
