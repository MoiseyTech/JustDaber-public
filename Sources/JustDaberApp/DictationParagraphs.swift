import SwiftUI
import JustDaberCore

/// Keep the app controls LTR. Resolve each paragraph independently and leave plain text untouched.
struct DictationParagraphs: View {
    let text: String
    var body: some View {
        let lines = text.components(separatedBy: "\n")
        VStack(spacing: 0) {
            ForEach(lines.indices, id: \.self) { i in
                let line = lines[i]
                let rtl = DictationOutput.rightToLeft(line)
                Text(verbatim: line.isEmpty ? " " : line)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.layoutDirection, rtl ? .rightToLeft : .leftToRight)
            }
        }
    }
}
