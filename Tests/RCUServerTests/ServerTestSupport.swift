import Foundation
@testable import RCUServer

func decodeArgs(_ json: String) -> [String: JSONValue] {
    (try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))).object!
}
