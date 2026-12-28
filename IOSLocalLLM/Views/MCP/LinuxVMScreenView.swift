import MCPCore
import SwiftUI

/// The VM's screen, full size. View-only until the person takes control, which
/// the server limits to a short time and ends when this view closes.
struct LinuxVMScreenView: View {
    let preview: LinuxVMPreviewController

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmsControl = false
    @State private var isRequesting = false
    @State private var text = ""

    private var isControlling: Bool { preview.controlExpiresAt != nil }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let frame = preview.frame {
                    LinuxVMZoomableScreen(
                        image: frame,
                        isControlling: isControlling,
                        label: loc.t("Live screen of the Linux VM"),
                        onTap: { point in
                            HapticManager.impact(.light)
                            preview.send(.tap(x: point.x * 1000, y: point.y * 1000))
                        },
                        onScroll: { preview.send(.scroll(dy: Int($0 * 800))) }
                    )
                    .opacity(preview.link == .live ? 1 : 0.5)
                } else {
                    ProgressView().tint(.white)
                }
            }
            .safeAreaInset(edge: .bottom) { controls }
            .navigationTitle(preview.status?.pageTitle ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(loc.t("Done")) { dismiss() }
                        .accessibilityIdentifier("vm.screen.done")
                }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(verbatim: pageTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .preferredColorScheme(.dark)
        // A downward drag scrolls the page while the person is in control.
        .interactiveDismissDisabled(isControlling)
        .alert(loc.t("Take control for 2 minutes?"), isPresented: $confirmsControl) {
            Button(loc.t("Take control")) {
                isRequesting = true
                Task {
                    await preview.takeControl()
                    isRequesting = false
                }
            }
            Button(loc.t("Cancel"), role: .cancel) {}
        } message: {
            Text(loc.t("Your taps and typing go straight to the VM's browser. Don't enter passwords or payment details."))
        }
        .animation(reduceMotion ? nil : AppAnimation.state, value: isControlling)
    }

    private var pageTitle: String {
        guard let title = preview.status?.pageTitle, !title.isEmpty else { return loc.t("Linux VM") }
        return title
    }

    private var subtitle: String {
        if let step = preview.step { return LinuxVMPreviewText.action(step, loc: loc) }
        return LinuxVMPreviewText.state(preview, loc: loc)
    }

    @ViewBuilder
    private var controls: some View {
        VStack(spacing: Space.s) {
            if preview.isPaused {
                Button(loc.t("Resume")) { preview.resume() }.glassButton(prominent: true)
            } else if let expires = preview.controlExpiresAt {
                controlBar(until: expires).transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                if preview.controlFailed {
                    Text(loc.t("Couldn't take control. Try again."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button { confirmsControl = true } label: {
                    Label(loc.t("Take control"), systemImage: "hand.tap")
                }
                .glassButton()
                .disabled(isRequesting || preview.link != .live || preview.status?.hasScreen != true)
                .accessibilityIdentifier("vm.screen.takeControl")
            }
        }
        .padding(Space.m)
        .frame(maxWidth: 520)
    }

    private func controlBar(until expires: Date) -> some View {
        VStack(spacing: Space.s) {
            HStack(spacing: Space.xs) {
                TextField(loc.t("Type into the page"), text: $text)
                    .padding(.horizontal, Space.m)
                    .frame(minHeight: Size.control)
                    .background(.white.opacity(0.14), in: Capsule())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.send)
                    .onSubmit(sendText)
                    .accessibilityIdentifier("vm.screen.text")
                Button(loc.t("Send"), action: sendText)
                    .glassButton()
                    .disabled(text.isEmpty)
            }
            HStack(spacing: Space.xs) {
                key("chevron.backward", loc.t("Back"), .back)
                key("arrow.clockwise", loc.t("Reload"), .reload)
                key("delete.backward", loc.t("Delete"), .key("Backspace"))
                key("return", loc.t("Return"), .key("Enter"))
                Spacer(minLength: Space.xs)
                Button { preview.releaseControl() } label: {
                    HStack(spacing: Space.xs) {
                        Text(loc.t("Stop"))
                        Text(timerInterval: Date.now...max(expires, .now), countsDown: true).monospacedDigit()
                    }
                }
                .glassButton(prominent: true)
                .accessibilityIdentifier("vm.screen.releaseControl")
            }
        }
    }

    private func key(_ symbol: String, _ label: String, _ input: LinuxVMCompanionClient.Input) -> some View {
        Button { preview.send(input) } label: {
            Image(systemName: symbol).frame(minWidth: Size.glyph, minHeight: Size.glyph)
        }
        .glassButton()
        .accessibilityLabel(label)
    }

    private func sendText() {
        guard !text.isEmpty else { return }
        preview.send(.type(text))
        text = ""
    }
}

/// Pinch or double-tap to zoom, drag to pan. In control, a tap and a vertical
/// drag go to the page instead (pan still works while zoomed in).
private struct LinuxVMZoomableScreen: View {
    let image: UIImage
    let isControlling: Bool
    let label: String
    /// Position as a fraction of the page.
    let onTap: (CGPoint) -> Void
    /// Distance as a fraction of the page height; positive scrolls down.
    let onScroll: (CGFloat) -> Void

    private static let maxScale: CGFloat = 5

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var size = CGSize.zero
    @State private var scale: CGFloat = 1
    @State private var offset = CGSize.zero
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var drag = CGSize.zero

    var body: some View {
        let liveScale = min(max(scale * pinch, 1), Self.maxScale)
        let liveOffset = clamped(
            CGSize(width: offset.width + drag.width, height: offset.height + drag.height), scale: liveScale
        )
        Image(uiImage: image)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture().onEnded { tap in
                    guard size.width > 0, size.height > 0 else { return }
                    onTap(CGPoint(x: tap.location.x / size.width, y: tap.location.y / size.height))
                },
                including: isControlling ? .all : .none
            )
            .gesture(
                TapGesture(count: 2).onEnded {
                    withAnimation(reduceMotion ? nil : AppAnimation.state) {
                        scale = scale > 1 ? 1 : 2.5
                        offset = .zero
                    }
                },
                including: isControlling ? .none : .all
            )
            .scaleEffect(liveScale)
            .offset(liveOffset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .simultaneousGesture(
                MagnifyGesture()
                    .updating($pinch) { value, state, _ in state = value.magnification }
                    .onEnded { value in
                        scale = min(max(scale * value.magnification, 1), Self.maxScale)
                        offset = clamped(offset, scale: scale)
                    }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 10)
                    .updating($drag) { value, state, _ in if scale > 1 { state = value.translation } }
                    .onEnded { value in
                        if scale > 1 {
                            offset = clamped(
                                CGSize(
                                    width: offset.width + value.translation.width,
                                    height: offset.height + value.translation.height
                                ),
                                scale: scale
                            )
                        } else if isControlling, size.height > 0 {
                            onScroll(-value.predictedEndTranslation.height / size.height)
                        }
                    },
                including: isControlling || scale > 1 ? .all : .none
            )
            .clipped()
            .accessibilityElement()
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(label)
            .accessibilityIdentifier("vm.screen.image")
    }

    private func clamped(_ offset: CGSize, scale: CGFloat) -> CGSize {
        let x = max(0, size.width * (scale - 1) / 2), y = max(0, size.height * (scale - 1) / 2)
        return CGSize(width: min(max(offset.width, -x), x), height: min(max(offset.height, -y), y))
    }
}
