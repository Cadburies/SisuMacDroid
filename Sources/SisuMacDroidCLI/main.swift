import Foundation
import SisuMacDroidCore

// sisumacdroid status|mount|eject|pause|resume
// Talks to the running app over the user's control socket; every command
// goes through the same daemon path as the menu.

let usage = "usage: sisumacdroid \(ControlCommand.allCases.map(\.rawValue).joined(separator: "|"))"
let arguments = CommandLine.arguments.dropFirst()

guard arguments.count == 1, let command = ControlCommand(rawValue: arguments.first!) else {
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(64)
}

do {
    let reply = try ControlSocket.send(command)
    let status = reply.status
    var lines = [status.summary]
    if let path = status.mountPath { lines.append("volume: \(path)") }
    if let message = status.message, message != reply.error { lines.append("note: \(message)") }
    print(lines.joined(separator: "\n"))
    if let error = reply.error {
        FileHandle.standardError.write(Data("sisumacdroid: \(error)\n".utf8))
        exit(1)
    }
} catch {
    FileHandle.standardError.write(Data("sisumacdroid: \(error)\n".utf8))
    exit(error as? ControlSocketError == .notRunning ? 69 : 1)
}
