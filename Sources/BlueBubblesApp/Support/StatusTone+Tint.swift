//  StatusTone+Tint
//  The color each tone is drawn in.
//
//  Beside the views rather than beside the vocabulary, because a `Color` is SwiftUI's and the
//  decisions that answer with a tone build without it. A view takes this, never a color of
//  its own; `SharedComponentPolicyTests` refuses the literal colors under `Views/`.

import BlueBubblesAppCore
import SwiftUI

extension StatusTone {

  var tint: Color {
    switch self {
    case .informational: .secondary
    case .good: .green
    case .attention: .orange
    case .problem: .red
    }
  }
}
