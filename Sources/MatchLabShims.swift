import SwiftUI

// Minimal shims so OnlyTrails/MatchUI compiles standalone inside Match Lab
// without pulling in the main OnlyTrails networking stack.

final class APIClient {
    static let shared = APIClient()
    func absoluteURL(_ path: String) -> URL? { URL(string: path) }
}

struct RemoteImage<Placeholder: View>: View {
    let url: URL
    var maxDimension: CGFloat = 0
    var contentMode: ContentMode = .fill
    @ViewBuilder let placeholder: () -> Placeholder

    init(
        url: URL,
        maxDimension: CGFloat = 0,
        contentMode: ContentMode = .fill,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.url = url
        self.maxDimension = maxDimension
        self.contentMode = contentMode
        self.placeholder = placeholder
    }

    var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                image.resizable().aspectRatio(contentMode: contentMode)
            default:
                placeholder()
            }
        }
    }
}

extension Image {
    func otTemplateIcon(size: CGFloat) -> some View {
        self
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
    }
}
