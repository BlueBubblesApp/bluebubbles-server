//  MCPExposureWarning
//  When the app warns about the MCP endpoint being reachable from anywhere, and what it says.
//
//  "Wherever the API is reachable" is the one value of Reachable From whose cost a person
//  cannot see from the form: a token that leaks then works from anywhere until it is
//  revoked. So choosing it is answered with a warning, once per choice: when the stored
//  value BECOMES the widest one while the page is watching. A page opened over a server
//  that was already set that way does not warn again, because nothing was just chosen.
//
//  The command line prints the same sentence (`MCPExposure.anywhereWarning`), so the two
//  cannot describe the risk differently.

import BBAuth

package enum MCPExposureWarning {

  /// Whether a change of the stored value is the choice the warning answers.
  ///
  /// - Parameters:
  ///   - previous: what the page last read, or nil when this is its first read.
  ///   - current: what it reads now.
  package static func isDue(previous: MCPExposure?, current: MCPExposure) -> Bool {
    guard let previous else { return false }
    return current == .anywhere && previous != .anywhere
  }

  package static let title = "The MCP endpoint is now reachable from anywhere"

  package static var message: String { MCPExposure.anywhereWarning }

  /// The value the "change it back" button writes.
  package static let fallback = MCPExposure.thisMac
}
