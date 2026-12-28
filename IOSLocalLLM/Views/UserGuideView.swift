import SwiftUI

struct UserGuideView: View {
    var initialTopic: GuidanceTopic? = nil

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.koduTheme) private var T
    @State private var selectedTopic: GuidanceTopic?
    @State private var query: String = ""

    init(initialTopic: GuidanceTopic? = nil) {
        self.initialTopic = initialTopic
        _selectedTopic = State(initialValue: initialTopic)
    }

    private var filteredArticles: [GuidanceArticle] {
        GuidanceCatalog.filteredArticles(topic: selectedTopic, query: query)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Space.cardGap) {
                // Intro Section
                VStack(alignment: .leading, spacing: Space.xs) {
                    KCaption(text: "manual")
                    KPageTitle(title: loc.t("User Guide"), size: 28)
                    KMono(text: loc.t("On-device workflows, controls & tips"), size: 12, color: T.ink3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Space.m)
                .padding(.top, Space.s)

                // Search bar
                KSearchField(placeholder: "Search guide topics", text: $query)
                    .padding(.horizontal, Space.m)
                    .accessibilityIdentifier("userguide.search")

                // Topic filter chips
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Space.xs) {
                        KFilterChip(title: "All", isSelected: selectedTopic == nil) {
                            HapticManager.selection()
                            selectedTopic = nil
                        }
                        ForEach(GuidanceTopic.allCases) { topic in
                            KFilterChip(title: topic.label, isSelected: selectedTopic == topic) {
                                HapticManager.selection()
                                selectedTopic = (selectedTopic == topic) ? nil : topic
                            }
                        }
                    }
                    .padding(.horizontal, Space.m)
                }

                // Privacy Note (visible when not searching)
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, selectedTopic == nil {
                    privacyBanner
                        .padding(.horizontal, Space.m)
                }

                // Articles
                if filteredArticles.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .padding(.top, Space.l)
                } else {
                    ForEach(filteredArticles) { article in
                        articleSection(article)
                    }
                }
            }
            .frame(maxWidth: AppLayout.readingWidth)
            .frame(maxWidth: .infinity)
            .padding(.bottom, Space.xl)
        }
        .background(LiquidPinkBackdrop())
        .scrollDismissesKeyboard(.interactively)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .onAppear {
            TipsManager.shared.markVisited(.userGuide)
        }
    }

    private var privacyBanner: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "lock.fill")
                .font(.system(.callout))
                .foregroundColor(T.accent)
                .frame(width: Size.tile, height: Size.tile)
                .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.accentSoft))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.hair) {
                Text(loc.t("100% On-Device & Private"))
                    .font(T.sans(14, .semibold))
                    .foregroundColor(T.ink)
                Text(loc.t("All models run locally. Network features are always opt-in."))
                    .font(T.sans(12))
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(Space.m)
        .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface)
    }

    @ViewBuilder
    private func articleSection(_ article: GuidanceArticle) -> some View {
        KSection(title: article.eyebrow) {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.s) {
                    Image(systemName: article.topic.systemImage)
                        .font(.system(.caption, weight: .semibold))
                        .foregroundStyle(T.accent)
                        .frame(width: Size.tile, height: Size.tile)
                        .background(
                            RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                                .fill(T.accentSoft)
                        )
                        .accessibilityHidden(true)

                    Text(loc.t(article.title))
                        .font(T.sans(15, .semibold))
                        .foregroundColor(T.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(loc.t(article.summary))
                    .font(T.sans(12.5))
                    .foregroundColor(T.ink2)
                    .lineSpacing(Space.hair)
                    .fixedSize(horizontal: false, vertical: true)

                if article.imageNames.count == 1, let imageName = article.imageNames.first {
                    visualImage(imageName)
                } else if article.imageNames.count > 1 {
                    HStack(spacing: Space.s) {
                        ForEach(article.imageNames, id: \.self) { imageName in
                            visualImage(imageName)
                        }
                    }
                }

                ForEach(article.points) { point in
                    bulletPoint(point.title, point.detail)
                }

                if let note = article.note {
                    HStack(alignment: .top, spacing: Space.xs) {
                        Image(systemName: "info.circle")
                            .font(.system(.caption))
                            .foregroundStyle(T.accent)
                            .accessibilityHidden(true)
                        Text(loc.t(note))
                            .font(T.sans(12))
                            .foregroundColor(T.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(Space.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                            .fill(T.surface2)
                    )
                }
            }
            .padding(Space.m)
        }
    }

    @ViewBuilder
    private func visualImage(_ name: String) -> some View {
        Image(name)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .clipShape(.rect(cornerRadius: Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Radius.control).stroke(T.glassBorder, lineWidth: AppStroke.hairline))
            .shadow(color: .black.opacity(0.08), radius: 14, y: 3)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func bulletPoint(_ title: String, _ desc: String) -> some View {
        VStack(alignment: .leading, spacing: Space.hair) {
            HStack(spacing: Space.xs) {
                Circle().fill(T.accent).frame(width: 4, height: 4)
                    .accessibilityHidden(true)
                KMono(text: loc.t(title).uppercased(), size: 10, weight: .semibold, color: T.accent)
            }
            Text(loc.t(desc))
                .font(T.sans(12))
                .foregroundColor(T.ink3)
                .lineSpacing(Space.hair)
                .padding(.leading, Space.s)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
