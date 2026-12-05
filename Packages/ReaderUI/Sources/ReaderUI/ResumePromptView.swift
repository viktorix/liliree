import SwiftUI

/// A small, non-modal offer at the bottom of the reader: "You're on page 212 on iPad. Go there?"
/// Reading continues underneath; turning the page dismisses it.
struct ResumePromptView: View {
    let message: String
    let goThere: () -> Void
    let stay: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(message)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(String(localized: "Stay", bundle: .module), action: stay)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("reader.resume.stay")
                Button(String(localized: "Go There", bundle: .module), action: goThere)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("reader.resume.go")
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding()
        .accessibilityElement(children: .contain)
        .onAppear {
            AccessibilityNotification.Announcement(message).post()
        }
    }
}

#Preview {
    ResumePromptView(message: "You're on page 212 on iPad. Go there?", goThere: {}, stay: {})
}
