//  CertificateImportView
//  Importing a TLS certificate by dropping it on the window.
//
//  The Electron server had the user place `server.pem` and `server.key` into an application
//  support folder by hand, which means finding a hidden directory in the Finder and naming
//  two files exactly right. This is the same operation with the file system taken out of it:
//  drop both files, or pick them.
//
//  Deliberately explicit about which file is which. A certificate and a key are both PEM and
//  look identical to anyone who has not seen one before, and installing them the wrong way
//  round produces a TLS handshake failure with no useful message anywhere. So the drop is
//  classified by INSPECTING the contents rather than by the order they arrived in or by
//  their extension, both of which are wrong often enough to matter. That classification, the
//  read of what is installed and the install are `CertificateImportModel`'s; this file draws.
//
//  **Where an imported certificate goes, and how the server knows it is yours.** Into the
//  Keychain, which is the only store: `Certs/` is read once to adopt whatever an older build
//  left there and is then removed, so this clears it rather than writing to it. On an Electron
//  install provenance is encoded by the ABSENCE of `expiration.txt`, which is written only
//  when the server generates a certificate. A store with no files cannot express that, so
//  `tls_certificate_origin` says
//  it explicitly, and the recorded expiry is deliberately ZERO, because that field is the
//  renewal clock and a real date on somebody else's certificate would invite the renewer to
//  act on it. The install itself, and the check that the key is the certificate's and the
//  certificate has not expired, are `ImportedCertificate`, which a restored archive goes
//  through too. See `CertificateKeychainStore` and `TLSProvisioning`.

import BBCore
import BBSettings
import BlueBubblesAppCore
import BlueBubblesServerCore
import SwiftUI

struct CertificateImportView: View {

  /// Needed only to reach the settings store and the Keychain. The file half of this view
  /// still works without a running server; the provenance half cannot, which is why the call
  /// site renders it only when the server is up.
  let server: ServerControl

  /// What is installed, what is staged, and the install; see `CertificateImportModel`.
  @BuiltOnce private var page: CertificateImportModel

  init(pages: PageModels, server: ServerControl) {
    self.server = server
    _page = BuiltOnce(wrappedValue: pages.certificateImport())
  }

  var body: some View {
    // The explanation goes in the section's subtitle, which is where every other group on
    // this screen puts it.
    SettingsSection(
      "TLS Certificate",
      subtitle: "Let this server terminate HTTPS itself, instead of a tunnel or reverse "
        + "proxy doing it. Leave this alone if you use Cloudflare, ngrok, zrok or Tailscale."
    ) {
      VStack(alignment: .leading, spacing: 14) {
        dropZone
        if page.hasStagedFile { stagedFiles }
        statusLine
        actions
      }
      .padding(.vertical, 4)
    }
    // Keyed on the phase: with no server the Keychain cannot be asked, and a read that ran once
    // against none would say nothing is installed for the rest of the visit.
    .task(id: server.phase.isRunning) { await page.refresh() }
  }

  // MARK: - Drop zone

  /// Not restricted by type: certificates arrive as .pem, .crt, .cer, .key, and frequently
  /// with no extension at all. The contents decide, not the name.
  private var dropZone: some View {
    DropZone(
      title: "Drop your certificate and private key here",
      caption: "Both are PEM files, usually .pem, .crt or .key",
      symbol: "lock.doc",
      chooserMessage: "Choose your certificate and private key."
    ) { urls in
      page.stage(urls)
    }
  }

  private var stagedFiles: some View {
    VStack(alignment: .leading, spacing: 4) {
      staged("Certificate", present: page.certificatePEM != nil)
      staged("Private key", present: page.privateKeyPEM != nil)
    }
  }

  private func staged(_ label: String, present: Bool) -> some View {
    Label {
      Text(label).font(.caption)
    } icon: {
      Image(systemName: present ? "checkmark.circle.fill" : "circle.dashed")
        .foregroundStyle(present ? StatusTone.good.tint : Color.secondary)
    }
  }

  @ViewBuilder
  private var statusLine: some View {
    if let installed = page.installed {
      Label {
        // A self-signed certificate this server generated records an expiry; one the
        // user installed does not, and saying so is how they can tell which is in use.
        Text(
          installed.expires.map {
            "Installed. This server generated it; it expires "
              + $0.formatted(date: .abbreviated, time: .omitted) + "."
          } ?? "Installed. This is your own certificate; the server will not replace it."
        )
        .font(.caption)
      } icon: {
        Image(systemName: "checkmark.seal.fill").foregroundStyle(StatusTone.good.tint)
      }
    }
    // What a drop or an install refused, under what is still installed.
    if let failure = page.runner.failure {
      ErrorLine(failure, size: .compact)
    }
  }

  private var actions: some View {
    HStack {
      Button("Install") { Task { await page.install() } }
        .controlSize(.small)
        .buttonStyle(.borderedProminent)
        .disabled(!page.canInstall)

      Spacer()

      // No "Reveal in Finder". There is no file to reveal: the certificate lives in
      // the Keychain, and `Certs/` is read once to adopt what an older build left there and
      // then removed. A button that opened an empty folder would be worse than its absence.
    }
  }
}
