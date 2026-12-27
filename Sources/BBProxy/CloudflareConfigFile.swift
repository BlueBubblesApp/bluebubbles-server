//  CloudflareConfigFile
//  The deliberately empty configuration file this server points cloudflared at.
//
//  It exists so cloudflared can be pointed AWAY from `~/.cloudflared/config.yml`. Cloudflare
//  documents quick tunnels as unsupported once cloudflared finds a configuration of its own,
//  so a person who runs cloudflared for something else had this server's default connection
//  method fail with nothing on screen to explain it.
//
//  Rewritten on every start rather than only when absent: the cost is one small write, and the
//  alternative is trusting a file on disk that anything could have edited since.

import Foundation

package enum CloudflareConfigFile {

  /// What the file says. Everything the server configures is on the command line.
  static let contents = """
    # Written by BlueBubbles. Do not edit.
    #
    # Deliberately empty. Its only job is to be the file cloudflared reads INSTEAD of
    # ~/.cloudflared/config.yml, which would otherwise stop quick tunnels working for
    # anyone who runs cloudflared for something else. Everything this server configures
    # is passed on the command line.
    #
    # To run a tunnel of your own, import its configuration on the Cloudflare Tunnel
    # page rather than editing this file; it is overwritten every time the tunnel
    # starts.

    """

  /// Writes the file into `directory`, creating it, and returns its path.
  ///
  /// Throws rather than falling back: cloudflared started without it reads the person's own
  /// configuration, which is the failure the file exists to prevent, so the method declines
  /// and says which folder could not be written.
  package static func write(in directory: URL) throws -> String {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("config.yml")
    try contents.write(to: file, atomically: true, encoding: .utf8)
    return file.path
  }
}
