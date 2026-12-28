import SwiftUI

/// The choice and preview are distinct actions. Neither prepares a stream or records a watch.
struct EpisodeShuffleButton: View {
    let season: Int
    let choose: (RandomPickPolicy.Shuffle) -> Void
    @State private var showingChoices = false

    var choices: [RandomPickPolicy.Shuffle] { Self.choices(season: season) }

    static func choices(season: Int) -> [RandomPickPolicy.Shuffle] {
        let scopes: [Int?] = season > 0 ? [season, nil] : [nil]
        return scopes.flatMap { scope in
            [.init(season: scope, avoidRepeats: true), .init(season: scope, avoidRepeats: false)]
        }
    }

    var body: some View {
        Button { showingChoices = true } label: {
            Label("Random episode", systemImage: "shuffle")
        }
        .buttonStyle(ChipButtonStyle())
        .accessibilityIdentifier("episode.shuffle")
        .accessibilityHint("Choose a season or the whole series and whether to avoid repeats.")
        .confirmationDialog("Random episode", isPresented: $showingChoices, titleVisibility: .visible) {
            ForEach(choices.indices, id: \.self) { index in
                let choice = choices[index]
                Button(choice.label) { choose(choice) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Skip specials, upcoming and hidden episodes. Avoid repeats also skips watched episodes and cycles through the remaining picks.")
        }
    }
}

extension RandomPickPolicy.Shuffle {
    var label: String {
        if let season {
            return avoidRepeats ? String(localized: "Season \(season) · Avoid repeats")
                : String(localized: "Season \(season) · Include watched")
        }
        return avoidRepeats ? String(localized: "Whole series · Avoid repeats")
            : String(localized: "Whole series · Include watched")
    }
}
