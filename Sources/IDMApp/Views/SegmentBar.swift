import IDMCore
import SwiftUI

/// Draws each segment's downloaded portion, so dynamic splitting is visible.
struct SegmentBar: View {
    let segments: [SegmentSnapshot]
    let total: Int64?
    let received: Int64
    let isDone: Bool

    var body: some View {
        Canvas { context, size in
            let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
            context.fill(track, with: .color(.secondary.opacity(0.2)))
            context.clip(to: track)

            if isDone {
                context.fill(track, with: .color(.green))
                return
            }
            guard let total, total > 0 else { return }
            // After a relaunch only the byte count is known, not the segment layout.
            if segments.isEmpty {
                let width = size.width * CGFloat(received) / CGFloat(total)
                context.fill(Path(CGRect(x: 0, y: 0, width: width, height: size.height)), with: .color(.accentColor))
                return
            }
            let scale = size.width / CGFloat(total)
            for segment in segments {
                let x = CGFloat(segment.start) * scale
                let filled = CGRect(x: x, y: 0, width: CGFloat(segment.received) * scale, height: size.height)
                context.fill(Path(filled), with: .color(.accentColor))
                if segment.start > 0 {
                    let divider = CGRect(x: x, y: 0, width: 1, height: size.height)
                    context.fill(Path(divider), with: .color(.primary.opacity(0.35)))
                }
            }
        }
    }
}
