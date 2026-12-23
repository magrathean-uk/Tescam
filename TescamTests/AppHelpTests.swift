import Foundation
import Testing
@testable import Tescam

struct AppHelpTests {
  @Test func theAppCarriesTheLicenceTextsItHasToShow() {
    let text = AppHelp.licenceParagraphs().joined(separator: "\n\n")
    #expect(text.contains("Permission is hereby granted, free of charge"))
    #expect(text.contains("Redistributions in binary form must reproduce the above copyright notice"))
    #expect(text.contains("APPLE PUBLIC SOURCE LICENSE"))
  }

  @Test func theVersionCarriesTheBuild() {
    #expect(AppHelp.versionText(info: ["CFBundleShortVersionString": "2027.1.1", "CFBundleVersion": "15"]) == "2027.1.1 (15)")
  }
}
