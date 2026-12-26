import SwiftUI

enum CongressTheme {
    static let dark = Color(red: 3/255, green: 18/255, blue: 2/255)
    static let green = Color(red: 117/255, green: 181/255, blue: 75/255)
    static let neutral = Color(red: 223/255, green: 238/255, blue: 213/255)
}

struct CongressHeading: View {
    var body: some View {
        VStack(spacing: 4) {
            Text("40C3")
                .font(.custom("Jersey10-Regular", size: 80))
                .foregroundStyle(CongressTheme.green)
            Label("Robot camera off", systemImage: "video.slash")
                .font(.custom("Hack-Regular", size: 20))
                .foregroundStyle(CongressTheme.neutral)
        }
    }
}

struct CongressScreen: View {
    let model: AppModel

    var body: some View {
        let driver = model.remoteClients.first { $0.role == .driver }
        let message = driver?.displayText ?? ""
        VStack(spacing: 32) {
            CongressHeading()
            Text(verbatim: message.isEmpty ? driver?.name ?? "Hello!" : message)
                .font(.custom("Jersey10-Regular", size: 148))
                .minimumScaleFactor(0.15)
                .multilineTextAlignment(.center)
                .foregroundStyle(CongressTheme.neutral)
                .padding(32)
                .frame(maxWidth: .infinity)
                .border(CongressTheme.green, width: 4)
            if !message.isEmpty {
                Text(driver?.name ?? "Guest")
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .font(.custom("Hack-Regular", size: 28))
                    .foregroundStyle(CongressTheme.green)
            }
        }
        .padding(.horizontal, 48)
        .padding(.top, 96)
        .padding(.bottom, model.settings.showDebugPad ? 200 : 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CongressTheme.dark)
    }
}
