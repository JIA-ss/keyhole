import Foundation
import KeyholeCore

/// Entry point of the `keyhole` executable (design section 3.3).
///
/// Placeholder from milestone M0: only `version` and `help` do something. The commands of
/// design section 11 are added by later milestones, which replace the body of this function.
public func keyholeMain(_ arguments: [String]) -> Never {
    let parsed: ParsedCommand
    do throws(ConfigError) {
        parsed = try ArgParser.parse(Array(arguments.dropFirst()))
    } catch {
        FileHandle.standardError.write(Data("keyhole: \(error.message)\n\n\(ArgParser.usage)\n".utf8))
        exit(4)
    }
    switch parsed.command {
    case .version:
        print("keyhole \(KeyholeVersion.string) (protocol \(KeyholeVersion.protocolVersion))")
        exit(0)
    case .help:
        print(ArgParser.usage)
        exit(0)
    default:
        FileHandle.standardError.write(Data("keyhole: '\(parsed.command.name)' is not implemented in this build yet\n".utf8))
        exit(1)
    }
}
