import Foundation
import QwenRunnerKit

// The whole tool lives in QwenRunnerKit (`CLI.main`); this file only hands over the arguments.
exit(CLI.main(Array(CommandLine.arguments.dropFirst())))
