//  ChatDatabaseLocation
//  Where Messages keeps `chat.db`.
//
//  One answer, because two readers need it and must agree: the composition root opens and
//  watches the file, and the permission probe decides from it whether Full Disk Access has
//  been granted. A probe looking at a different path from the reader would report access
//  the server does not have, or the reverse. Resolved through
//  `ApplicationSupport.realHomeDirectory`, like every other path under the home directory.
//
//  Beside `ReadOnlyDatabase`, which opens it, rather than in BBCore: both readers already link
//  this module (the probe's `BBSystem` reads the call log through it), so every target that
//  links BBCore need not carry a path only those two ask for.

import BBCore
import Foundation

package enum ChatDatabaseLocation {
  /// `~/Library/Messages/chat.db`.
  package static var defaultPath: String {
    ApplicationSupport.realHomeDirectory + "/Library/Messages/chat.db"
  }
}
