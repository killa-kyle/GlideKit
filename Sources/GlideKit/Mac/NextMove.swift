#if SWIFT_PACKAGE
import GlideCore
#endif
import Foundation

struct NextMove:Codable,Equatable {
    let target:Int
    let text:String
}
