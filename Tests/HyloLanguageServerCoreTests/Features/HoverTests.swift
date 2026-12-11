import JSONRPC
import LanguageServerProtocol
import Logging
import StandardLibrary
import XCTest

@testable import HyloLanguageServerCore

/// Tests for the "Hover" LSP feature.
final class HoverTests: XCTestCase {

  var context: LSPTestContext!

  /// Initializes the LSP context for interaction.
  ///
  /// Run before each test method.
  override func setUp() async throws {
    context = try await LSPTestContext.make(tag: "HoverTests", rootUri: "file:///test")
  }

  // MARK: - Basic Hover Tests

  func testHoverShowsFunctionDetailsAtDeclarationAndCall() async throws {
    let source = try MarkedSource(
      """
      /// Computes the product of the integers through n.
      fun 2️⃣factorial(_ n: Int) -> Int {
        if n < 2 { 1 } else { n * factorial(n: n - 1) }
      }

      public fun main() {
        let _ = 0️⃣factorial(  1️⃣ n: 6)
      }
      """)

    let uri = try await context.openDocument(source, uri: "file:///test/Local.hylo")
    let diagnostics = try await context.diagnostics(uri: uri)
    XCTAssertEqual(diagnostics.items?.map(\.message), [])
    for marker in [0, 1, 2] {
      let hover = try await context.hover(uri: uri, at: source.markers[marker])
      let contents = extractHoverContent(try XCTUnwrap(hover).contents)

      XCTAssertTrue(contents.contains("fun factorial(_ n: Int) -> Int"), contents)
      XCTAssertTrue(contents.contains("Computes the product of the integers through n."), contents)
      XCTAssertTrue(contents.contains("Local.hylo:2"), contents)
      XCTAssertFalse(contents.contains("if n < 2"), contents)
    }
  }

  func testHoverShowsAccessAndMatchesArgumentsAfterAnOmittedDefault() async throws {
    let source = try MarkedSource(
      """
      fun bump(by: Int = 1, _ value: inout Int) {
        &value = value + by
      }

      public fun main() {
        var count = 0
        0️⃣bump(1️⃣value: &2️⃣count)
      }
      """)

    let uri = try await context.openDocument(source)
    let diagnostics = try await context.diagnostics(uri: uri)
    XCTAssertEqual(diagnostics.items?.map(\.message), [])

    let callee = try await context.hover(uri: uri, at: source.markers[0])
    let signature = extractHoverContent(try XCTUnwrap(callee).contents)
    XCTAssertTrue(signature.contains("`by` · `let`"), signature)
    XCTAssertTrue(signature.contains("`value` · `inout`"), signature)
    XCTAssertFalse(signature.contains("**Argument"), signature)

    for marker in [1, 2] {
      let hover = try await context.hover(uri: uri, at: source.markers[marker])
      let contents = extractHoverContent(try XCTUnwrap(hover).contents)
      XCTAssertTrue(contents.contains("**Argument `value`** · `inout` · `Int`"), contents)
      XCTAssertFalse(contents.contains("**Argument `by`**"), contents)
    }
  }

  func testHoverShowsMethodReceiverAndInstantiatedArgumentType() async throws {
    let source = try MarkedSource(
      """
      struct Counter {
        public memberwise init
        public fun update<T>(value: inout T) inout {}
      }

      public fun main() {
        var counter = Counter()
        var count = 0
        &counter.0️⃣update<Int>(&1️⃣count)
      }
      """)

    let uri = try await context.openDocument(source)
    let diagnostics = try await context.diagnostics(uri: uri)
    XCTAssertEqual(diagnostics.items?.map(\.message), [])

    let callee = try await context.hover(uri: uri, at: source.markers[0])
    let signature = extractHoverContent(try XCTUnwrap(callee).contents)
    XCTAssertTrue(signature.contains("public fun update<T>(value: inout T) inout"), signature)
    XCTAssertTrue(signature.contains("**Receiver `self`** · `inout`"), signature)

    let argument = try await context.hover(uri: uri, at: source.markers[1])
    let access = extractHoverContent(try XCTUnwrap(argument).contents)
    XCTAssertTrue(access.contains("**Argument `value`** · `inout` · `Int`"), access)
  }

  func testHoverShowsTraitDetailsAtDeclarationAndConformance() async throws {
    let source = try MarkedSource(
      """
      public trait Base {}

      /// A value that can be rendered.
      public trait 0️⃣Renderable refines Base {
        fun render() -> Int
      }

      public struct Picture is Base & 1️⃣Renderable & 2️⃣Deinitializable {
        public fun render() -> Int { 42 }
      }
      """)

    let uri = try await context.openDocument(source, uri: "file:///test/Render.hylo")
    let diagnostics = try await context.diagnostics(uri: uri)
    XCTAssertEqual(diagnostics.items?.map(\.message), [])

    for marker in [0, 1] {
      let hover = try await context.hover(uri: uri, at: source.markers[marker])
      let contents = extractHoverContent(try XCTUnwrap(hover).contents)
      XCTAssertTrue(contents.contains("public trait Renderable refines Base"), contents)
      XCTAssertTrue(contents.contains("fun render() -> Int"), contents)
      XCTAssertTrue(contents.contains("A value that can be rendered."), contents)
      XCTAssertTrue(contents.contains("Render.hylo:4"), contents)
    }

    let hover = try await context.hover(uri: uri, at: source.markers[2])
    let contents = extractHoverContent(try XCTUnwrap(hover).contents)
    XCTAssertTrue(contents.contains("public trait Deinitializable"), contents)
    XCTAssertTrue(contents.contains("fun deinit() sink"), contents)
    XCTAssertTrue(contents.contains("A type whose values can be destroyed."), contents)
    XCTAssertTrue(contents.contains("Deinitializable.hylo:"), contents)
    XCTAssertFalse(contents.contains("NameExpression"), contents)
  }

  func testHoverSharesDefinitionTargetsAcrossDeclarationKinds() async throws {
    let source = try MarkedSource(
      """
      type Count = Int

      struct Meter {
        var total: 0️⃣Count
        memberwise init
      }

      enum Level is Deinitializable { case low }

      /// Inspects the provided item.
      fun inspect<T>(_ item: 1️⃣T) {
        let _ = 2️⃣item
      }

      fun read(_ meter: 3️⃣Meter) -> 4️⃣Int {
        meter.5️⃣total + 0
      }

      public fun main() {
        let level: 6️⃣Level = .low
        let count = 42
        let _ = 7️⃣count
      }
      """)

    let uri = try await context.openDocument(source, uri: "file:///test/Definitions.hylo")
    let diagnostics = try await context.diagnostics(uri: uri)
    XCTAssertEqual(diagnostics.items?.map(\.message), [])

    let signatures = [
      "type Count = Int", "T", "_ item: T", "struct Meter",
      "public struct Int", "var total: Count", "enum Level", "let count: Int",
    ]
    for (marker, signature) in signatures.enumerated() {
      let position = source.markers[marker]
      let definition = try await context.definition(uri: uri, at: position)
      guard case .optionA(let location) = definition else {
        XCTFail("Expected a definition for \(signature)")
        continue
      }
      let file = try XCTUnwrap(URL(string: location.uri)).lastPathComponent
      let line = location.range.start.line + 1
      let hover = try await context.hover(uri: uri, at: position)
      let contents = extractHoverContent(try XCTUnwrap(hover).contents)
      XCTAssertTrue(contents.contains(signature), contents)
      XCTAssertTrue(contents.contains("Defined in `\(file):\(line)`"), contents)
      XCTAssertFalse(contents.contains("NameExpression"), contents)
      if marker == 4 {
        XCTAssertTrue(contents.contains("A signed integer value."), contents)
      } else if marker == 2 {
        XCTAssertFalse(contents.contains("Inspects the provided item."), contents)
      }
    }
  }

  func testHoverOnVariable() async throws {
    // Test hover on a variable
    let source = try MarkedSource(
      """
      public fun main() {
        let x = 42
        let y = 0️⃣x + 1
      }
      """)

    let uri = try await context.openDocument(source)
    let hover = try await context.hover(uri: uri, at: source.markers[0])

    let contents = extractHoverContent(try XCTUnwrap(hover).contents)
    XCTAssertTrue(contents.contains("let x: Int"), contents)
    XCTAssertTrue(contents.contains("Defined in "), contents)
  }

  func testHoverOnOperatorCallShowsDefinitionAndResultType() async throws {
    let source = try MarkedSource(
      """
      public fun main() {
        let x = 42
        let y = 10
        let result = x +  0️⃣  y
      }
      """)

    let uri = try await context.openDocument(source)
    let position = source.markers[0]
    let definition = try await context.definition(uri: uri, at: position)
    guard case .optionA(let location) = definition else {
      return XCTFail("Expected the operator definition")
    }
    let file = try XCTUnwrap(URL(string: location.uri)).lastPathComponent
    let hover = try await context.hover(uri: uri, at: position)
    let contents = extractHoverContent(try XCTUnwrap(hover).contents)
    XCTAssertTrue(contents.contains("fun infix+("), contents)
    XCTAssertTrue(
      contents.contains("Defined in `\(file):\(location.range.start.line + 1)`"), contents)
    XCTAssertTrue(contents.contains("Result type `Int`"), contents)
  }

  // MARK: - Invariant Tests

  func testHoverIsIdempotent() async throws {
    // Property: Hovering at the same position multiple times should give the same result
    let source = try MarkedSource(
      """
      public fun main() {
        let x = 0️⃣42
      }
      """)

    let uri = try await context.openDocument(source)

    let hover1 = try await context.hover(uri: uri, at: source.markers[0])
    let hover2 = try await context.hover(uri: uri, at: source.markers[0])
    let hover3 = try await context.hover(uri: uri, at: source.markers[0])

    // All hover responses should be equivalent
    let content1 = hover1.map { extractHoverContent($0.contents) }
    let content2 = hover2.map { extractHoverContent($0.contents) }
    let content3 = hover3.map { extractHoverContent($0.contents) }

    XCTAssertEqual(content1, content2)
    XCTAssertEqual(content2, content3)
  }

}

extension LSPTestContext {

  /// Performs a hover request in the document, throwing the error on failure.
  public func hover(uri: URL, at position: Position) async throws(AnyJSONRPCResponseError)
    -> HoverResponse
  {
    let params = TextDocumentPositionParams(
      textDocument: TextDocumentIdentifier(uri: uri.absoluteString),
      position: position
    )
    switch await requestHandler.hover(id: .numericId(1), params: params) {
    case .success(let value):
      return value
    case .failure(let error):
      throw error
    }
  }

}
