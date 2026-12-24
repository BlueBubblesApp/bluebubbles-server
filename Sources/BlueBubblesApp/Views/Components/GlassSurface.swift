//  GlassSurface
//  Which surface a control that floats may use: Liquid Glass on macOS 26, and the ordinary
//  style where glass is not affordable.
//
//  The app's glass is the system's: the toolbar and the sidebar, which macOS draws. The one
//  thing here that asks for it is `prominentGlassButton`, for a button on the sidebar or the
//  bare window. Content sits on `contentSurface` (`ContentSurface.swift`), which samples
//  nothing: glass behind a paragraph of text reduces contrast against whatever happens to
//  be on the desktop behind the window, and log lines and message text are the things
//  people actually read.
//
//  The OS version cannot be the only question asked here. A large share of this server's installs
//  are 2012-2017 Intel Macs running macOS 26 through OpenCore Legacy Patcher -- so they take the
//  NEWEST and most GPU-hungry branch, and they are the machines most likely to have no working
//  Metal driver, where every blurred surface falls back to software compositing.
//
//  Two questions are asked instead. `accessibilityReduceTransparency` is the user's own
//  preference and the one macOS already offers for exactly this; it is read from the
//  environment so it applies the moment it changes, with no relaunch. `hasMetalDevice` is the
//  machine's answer, read once, because a GPU does not appear at runtime.
//
//  See `docs/agents/architecture.md`.

import BlueBubblesAppCore
import Metal
import SwiftUI

/// Whether this Mac can composite a blur without the CPU doing it.
///
/// `MTLCreateSystemDefaultDevice()` returning nil is the honest form of the question: it is
/// what a patched Mac with no supported GPU driver reports, and it is not inferable from the
/// OS version, which on those machines says macOS 26.
///
/// Read once and held. A Mac does not grow a GPU while the app is running, and the call is not
/// free enough to make per view body.
enum GraphicsCapability {
  static let hasMetalDevice: Bool = MTLCreateSystemDefaultDevice() != nil
}

/// Which of the three surfaces a call site gets.
enum SurfaceStyle: Equatable {
  /// Liquid Glass. macOS 26 and later, on a machine that can composite it.
  case glass
  /// `.regularMaterial`. Older macOS, still sampling what is behind the window.
  case material
  /// An opaque fill and a hairline. Samples nothing.
  case plain
}

/// Off the view on purpose: a `View`'s statics cannot be reached from a test process, and the
/// case that matters here is precisely the one no one here can observe -- macOS 26 on a
/// machine with no Metal device, which is a patched 2013 Mac and not anything in this office.
enum GlassSurfacePolicy {

  /// The user's preference wins over everything, then the machine's ability, then the OS.
  ///
  /// Ordering matters: asking the OS version first is what the code did, and on the hardware
  /// this server is most often deployed to that answer is "macOS 26", which sent the weakest
  /// machines down the most expensive path.
  static func style(
    reduceTransparency: Bool,
    hasMetalDevice: Bool,
    supportsLiquidGlass: Bool
  ) -> SurfaceStyle {
    if reduceTransparency { return .plain }
    if !hasMetalDevice { return .plain }
    return supportsLiquidGlass ? .glass : .material
  }
}

/// A labeled status dot.
///
/// The color is never the only signal; every use pairs it with text. Roughly one in twelve
/// men has some form of color-vision deficiency, and red-versus-green is the pairing they
/// most often cannot separate, which is exactly the distinction a status indicator makes.
struct StatusDot: View {
  var tone: StatusTone
  var label: String

  var body: some View {
    Label {
      Text(label)
    } icon: {
      ChangingSymbol(systemName: tone.symbol).foregroundStyle(tone.tint)
    }
    .accessibilityLabel("\(label)")
  }
}

// MARK: - Buttons

/// A prominent button that sits on the window itself rather than in a card.
///
/// Liquid Glass buttons are for controls floating over content: the Start button under
/// "Server not running", the Start in the sidebar strip. Inside a card the ordinary bordered
/// style is right and this is wrong: a card is content, and a glass button in one is the
/// only glass on the page, so the call sites are the handful of buttons that sit on the
/// window or the sidebar itself. `GlassSurfacePolicy` decides, so Reduce Transparency and a
/// Mac with no GPU get the bordered style.
private struct ProminentGlassButtonModifier: ViewModifier {
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  @ViewBuilder
  func body(content: Content) -> some View {
    if #available(macOS 26.0, *),
      GlassSurfacePolicy.style(
        reduceTransparency: reduceTransparency,
        hasMetalDevice: GraphicsCapability.hasMetalDevice,
        supportsLiquidGlass: true
      ) == .glass
    {
      content.buttonStyle(.glassProminent)
    } else {
      content.buttonStyle(.borderedProminent)
    }
  }
}

extension View {
  /// See `ProminentGlassButtonModifier`. `when` is for a button drawn in more than one
  /// placement, of which only some float: false leaves the button's style alone.
  @ViewBuilder
  func prominentGlassButton(when floats: Bool = true) -> some View {
    if floats {
      modifier(ProminentGlassButtonModifier())
    } else {
      self
    }
  }
}
