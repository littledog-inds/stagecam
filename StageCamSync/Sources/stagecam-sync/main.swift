import Foundation
import StageCamSyncCore

@main
struct StageCamSyncMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let result = await StageCamSyncCLI.run(arguments: args)
        if !result.stdout.isEmpty {
            FileHandle.standardOutput.write(Data(result.stdout.utf8))
        }
        if !result.stderr.isEmpty {
            FileHandle.standardError.write(Data(result.stderr.utf8))
        }
        Foundation.exit(result.exitCode)
    }
}
