import Foundation
@MainActor
extension V7PCScene {
    var totalBytes:Int {
        var counted = Set<ObjectIdentifier>()
        var total = 0
        for value in frames.values {
            for item in value.textures where counted.insert(ObjectIdentifier(item.image)).inserted {
                total += item.image.bytesPerRow*item.image.height
            }
        }
        return total
    }
}
