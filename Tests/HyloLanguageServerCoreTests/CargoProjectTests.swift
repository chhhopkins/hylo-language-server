import Foundation
import LanguageServerProtocol
import XCTest

@testable import HyloLanguageServerCore

final class CargoProjectTests: XCTestCase {

  func testResolvesImportsAndUpdatesDependentsFromOpenBuffers() async throws {
    try XCTSkipUnless(
      CargoProject.cargoExecutable() != nil, "Cargo is required for the project fixture")
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("hylo-lsp-\(UUID())", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    func write(_ text: String, to path: String) throws -> URL {
      let url = root.appendingPathComponent(path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try text.write(to: url, atomically: true, encoding: .utf8)
      return url
    }

    _ = try write(
      """
      [package]
      name = "cargo-lsp-fixture"
      version = "0.1.0"

      [package.metadata.hylo.modules.Client]
      sources = ["client.hylo"]
      imports = ["Measure"]

      [package.metadata.hylo.modules.Measure]
      sources = ["library"]
      """, to: "Cargo.toml")
    _ = try write("", to: "src/lib.rs")
    _ = try write("fun storedValue() -> Int { 42 }", to: "library/storage.hylo")
    let diskLibrary = """
      /// Returns the stored measurement.
      public fun reading() -> Int { storedValue() }
      """
    let library = try write(diskLibrary, to: "library/api.hylo")
    let source = try MarkedSource(
      """
      import Measure
      public fun main() {
        let count: Int = 0️⃣reading()
      }
      """)
    let app = try write(source.source, to: "client.hylo")
    let context = try await LSPTestContext.make(tag: "CargoProject", rootUri: root.absoluteString)
    try await context.openDocument(source, uri: app.absoluteString)

    let initial = try await context.diagnostics(uri: app)
    XCTAssertEqual(initial.items?.map(\.message), [])
    let hover = try await context.hover(uri: app, at: source.markers[0])
    let contents = extractHoverContent(try XCTUnwrap(hover).contents)
    XCTAssertTrue(contents.contains("public fun reading() -> Int"), contents)
    XCTAssertTrue(contents.contains("Returns the stored measurement."), contents)
    XCTAssertTrue(contents.contains("api.hylo:2"), contents)
    XCTAssertFalse(contents.contains("storedValue()"), contents)
    let definition = try await context.definition(uri: app, at: source.markers[0])
    guard case .optionA(let location) = definition else {
      return XCTFail("Expected a single definition in the unopened library")
    }
    XCTAssertEqual(
      URL(string: location.uri)?.resolvingSymlinksInPath(), library.resolvingSymlinksInPath())

    try await context.openDocument(try MarkedSource(diskLibrary), uri: library.absoluteString)
    try await context.updateDocument(
      library.absoluteString,
      newSource: try MarkedSource("public fun reading() -> Bool { true }"),
      version: 1)
    let afterChange = try await context.diagnostics(uri: app)
    XCTAssertTrue(afterChange.items?.contains { $0.message.contains("Bool") } == true)

    try await context.closeDocument(library)
    let afterClose = try await context.diagnostics(uri: app)
    XCTAssertEqual(afterClose.items?.map(\.message), [])

    try FileManager.default.removeItem(at: library)
    await context.documentProvider.projectFilesChanged([
      .init(uri: library.absoluteString, type: .deleted)
    ])
    let afterDelete = try await context.diagnostics(uri: app)
    XCTAssertTrue(afterDelete.items?.contains { $0.message.contains("reading") } == true)

    let newLibrary = try write(diskLibrary, to: "library/moved.hylo")
    await context.documentProvider.projectFilesChanged([
      .init(uri: newLibrary.absoluteString, type: .created)
    ])
    let afterCreate = try await context.diagnostics(uri: app)
    XCTAssertEqual(afterCreate.items?.map(\.message), [])
    let newDefinition = try await context.definition(uri: app, at: source.markers[0])
    guard case .optionA(let newLocation) = newDefinition else {
      return XCTFail("Expected a definition in the new library file")
    }
    XCTAssertEqual(
      URL(string: newLocation.uri)?.resolvingSymlinksInPath(), newLibrary.resolvingSymlinksInPath())
  }

}
