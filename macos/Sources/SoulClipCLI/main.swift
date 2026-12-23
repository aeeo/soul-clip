import Darwin
import Foundation
import SoulClipCore

let arguments = Array(CommandLine.arguments.dropFirst())
exit(SoulClipCLI.run(arguments))
