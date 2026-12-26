import SwiftUI
import ScreenpunkApple

struct SampleScreensButton: View {
    let action: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Button("Explore sample screens", action: action)
                .modifier(SampleButtonStyle())
                .accessibilityHint("Try Clock, Weather, and NASA without an account or plugin.")
                .accessibilityIdentifier("onboarding.samples")
            Text("No account or plugin required.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

/// These screens are independent of the selected profile, its permissions, and agent setup.
struct OnboardingSamples: View {
    let close: () -> Void
    @State private var selection = Selection.clock

    private enum Selection: String, CaseIterable {
        case clock = "Clock", weather = "Weather", nasa = "NASA"
    }

    var body: some View {
        NavigationStack {
            Group {
                switch selection {
                case .clock:
                    SampleClock()
                case .weather:
                    PublicSample(kind: .weather, title: "Weather", close: close)
                case .nasa:
                    PublicSample(kind: .nasa, title: "NASA", close: close)
                }
            }
            .id(selection)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Sample screen", selection: $selection) {
                        ForEach(Selection.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 340)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: close)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct SampleClock: View {
    @State private var showSeconds = true

    var body: some View {
        GeometryReader { size in
            TimelineView(.periodic(from: .now, by: 1)) { time in
                VStack(spacing: 16) {
                    Text(time.date, format: .dateTime.weekday(.wide).month(.wide).day())
                        .font(.system(size: min(42, size.size.width * 0.055), weight: .medium))
                        .foregroundStyle(.orange)
                    Text(time.date, format: showSeconds ? .dateTime.hour().minute().second() : .dateTime.hour().minute())
                        .font(.system(size: min(size.size.width * 0.19, size.size.height * 0.33), weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.45)
                        .foregroundStyle(.white)
                    Button(showSeconds ? "Hide seconds" : "Show seconds") { showSeconds.toggle() }
                        .modifier(SampleButtonStyle())
                }
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

private struct PublicSample: View {
    let kind: StarterScreens.Sample.Kind
    let title: String
    let close: () -> Void
    @State private var sample: StarterScreens.Sample?
    @State private var session: PublicReadSession?
    @State private var failed = false

    var body: some View {
        ZStack {
            if failed {
                Text("Couldn’t open \(title). Choose another sample or tap Done.").padding()
            } else if let sample, let session {
                DashboardRuntimeView(store: sample.store, publicReads: session, revision: sample.sources.revision,
                                     connectionCount: 1, screenName: title, onMenu: close)
            } else if let sample {
                ScrollView {
                    VStack(spacing: 16) {
                        Text("Allow public data for \(title)?").font(.title2.bold())
                        Text("This sample reads from these public sources while it’s open. No account or credentials are sent.")
                        Text(sample.origins.joined(separator: "\n")).font(.callout).foregroundStyle(.secondary)
                        Button("Allow public data") {
                            do { session = try PublicReadSession(provisioning: sample.sources) }
                            catch { failed = true }
                        }
                        .modifier(SampleButtonStyle())
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
                    .padding(24)
                    .frame(maxWidth: .infinity)
                }
                .frame(maxHeight: 320)
            } else {
                ProgressView("Opening \(title)…")
            }
        }
        .task {
            do { sample = try StarterScreens.Sample(kind) }
            catch { failed = true }
        }
        .onDisappear {
            session?.cancel()
            session = nil
        }
    }
}

private struct SampleButtonStyle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.buttonStyle(.glass).controlSize(.large)
        } else {
            content.buttonStyle(.bordered).controlSize(.large)
        }
    }
}
