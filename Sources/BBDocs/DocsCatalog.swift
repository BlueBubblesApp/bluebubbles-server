//  DocsCatalog
//  Every generated section, by the identifier its markers name.
//
//  A section is added here and placed once, between markers, in the document that owns the
//  table; `GeneratedSections.swift` says what the markers look like and what `emit` and
//  `check` do with them. The order here is the order `bb-docs list` prints.

import Foundation

package enum DocsCatalog {

  package static let sections: [GeneratedSection] =
    AuditSections.sections + EventsSections.sections + MCPSections.sections
    + SettingsSections.sections + CapabilitySections.sections + TestingSections.sections
}
