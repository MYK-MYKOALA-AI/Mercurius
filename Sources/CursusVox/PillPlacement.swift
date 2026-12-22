import CoreGraphics

// Geometry only. No text, element handles, focus decisions or paste privileges.
struct PillPlacement: Equatable, Sendable {
    static let lineGap: CGFloat = 12
    var caret: CGRect?
    var editor: CGRect?

    func cocoa(primaryTop: CGFloat) -> Self {
        func flip(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
        }
        return Self(caret: caret.map(flip), editor: editor.map(flip))
    }

    // Prefer the display containing the caret, then the largest visible portion
    // of the editor. The initial pointer only chooses a fallback display.
    func frame(size: CGSize, areas: [CGRect], pointer: CGPoint, previous: CGRect? = nil) -> CGRect? {
        let margin: CGFloat = 14
        let gap = Self.lineGap + margin // clearance plus shadow allowance
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite,
              pointer.x.isFinite, pointer.y.isFinite else { return nil }
        func visible(_ rect: CGRect?) -> CGRect? {
            guard let rect, rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite,
                  rect.height > 0, rect.width >= 0 else { return nil }
            let box = CGRect(x: rect.minX, y: rect.minY, width: max(1, rect.width), height: rect.height)
            return areas.contains(where: { $0.intersects(box) }) ? box : nil
        }
        let line = visible(caret), field = visible(editor)
        func display(for box: CGRect) -> CGRect? {
            func overlap(_ screen: CGRect) -> CGFloat {
                let part = box.intersection(screen)
                return part.isNull ? 0 : part.width * part.height
            }
            return areas.max { overlap($0) < overlap($1) }
        }
        guard let area = line.flatMap(display) ?? field.flatMap(display)
                ?? areas.first(where: { $0.contains(pointer) }) ?? areas.first,
              area.width >= size.width + 2 * margin, area.height >= size.height + 2 * margin else { return nil }
        let room = area.insetBy(dx: margin, dy: margin)
        var avoid: [CGRect] = []
        if let field { avoid.append(field.insetBy(dx: -gap, dy: -gap)) }
        if let line {
            // Protect the entire typing line, even when AX reports a zero-width caret.
            avoid.append(CGRect(x: area.minX, y: line.minY - gap, width: area.width, height: line.height + 2 * gap))
        }
        let left = room.minX, right = room.maxX - size.width
        let low = room.minY, high = room.maxY - size.height
        let centre = min(right, max(left, (line?.midX ?? field?.midX ?? room.midX) - size.width / 2))
        func candidate(_ x: CGFloat, _ y: CGFloat) -> CGRect? {
            let panel = CGRect(origin: CGPoint(x: x, y: y), size: size)
            return room.contains(panel) && !avoid.contains(where: { $0.intersects(panel) }) ? panel : nil
        }
        // Keep a safe position as the caret advances. Without editor geometry,
        // only reuse a position at the top edge.
        if let previous, let frame = candidate(previous.minX, previous.minY),
           line != nil || field != nil || frame.minY == high { return frame }
        var xs = [centre, left, right], ys: [CGFloat] = []
        if let target = field ?? line {
            ys += [floor(target.minY - gap - size.height), ceil(target.maxY + gap)]
        }
        // A missing AX anchor is common in browser composers. Use the top edge,
        // not a blind bottom-centre fallback that can mask a whole text box.
        ys.append(high)
        if line != nil || field != nil { ys.append(low) }
        for box in avoid {
            xs += [floor(box.minX - size.width), ceil(box.maxX)]
            if line != nil || field != nil { ys += [floor(box.minY - size.height), ceil(box.maxY)] }
        }
        for y in ys {
            for x in xs {
                if let frame = candidate(x, y) { return frame }
            }
        }
        // A maximised editor leaves no room outside it. With a known typing line the popup
        // may sit over the editor's far edge; without one it stays hidden, as it could cover the caret.
        guard let line, field != nil else { return nil }
        avoid.removeFirst()
        if let previous, let frame = candidate(previous.minX, previous.minY) { return frame }
        let far = line.midY > room.midY ? [low, high] : [high, low]
        for y in far {
            if let frame = candidate(centre, y) { return frame }
        }
        return nil
    }
}
