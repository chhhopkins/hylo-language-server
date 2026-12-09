import Foundation
import FrontEnd
import JSONRPC
import LanguageServer
import LanguageServerProtocol
import Logging

extension HyloRequestHandler {

  public func hover(
    id: JSONId, params: TextDocumentPositionParams
  ) async -> Response<HoverResponse> {
    await reportingLSPError {
      let source = try AbsoluteURL(fromUrlString: params.textDocument.uri)
      let doc = try await documentProvider.getDocumentContext(at: source)
      let p = doc.program

      let s = try p.requireSourceFile(at: source)
      let cursor = SourcePosition(params.position, in: p[sourceFile: s])

      let (node, call) = p.trees(containing: cursor, in: s)
      guard let node else { return nil }
      let site = p[node].site

      if let details = p.routineHover(at: cursor, node: node, enclosingCall: call) {
        return Hover(
          contents: .optionC(MarkupContent(kind: .markdown, value: details.text)),
          range: LSPRange(details.site))
      }

      let realType = p.type(maybeAssignedTo: node)
      let astNodeType = p.tag(of: node)

      let t =
        if let realType {
          p.show(realType)
        } else {
          "Type not assigned."
        }

      return Hover(
        contents: .optionB([
          .optionA("```hylo\n\(t)\n```"),
          .optionA(astNodeType.description),
        ]), range: LSPRange.init(site)
      )
    }
  }

}

extension Program {

  /// Returns hover text and its source range for a routine declaration or use.
  fileprivate func routineHover(
    at cursor: SourcePosition, node: AnySyntaxIdentity,
    enclosingCall: Call.ID?
  ) -> (text: String, site: SourceSpan)? {
    if let routine = routine(namedAt: node), routine.name.region.containsInclusive(cursor.index) {
      return (routineContents(routine), routine.name)
    }

    // A reference at the cursor takes precedence over an outer call's argument.
    if cast(node, to: Call.self) == nil,
      let target = resolveDefinition(node),
      let routine = routine(namedAt: target.erased)
    {
      return (routineContents(routine), self[node].site)
    }

    guard let enclosingCall else { return nil }
    let call = self[enclosingCall]
    if let callee = cast(call.callee, to: NameExpression.self),
      self[callee].name.value.notation != .none
    {
      // Hover within an infix expression still shows the expression's result type.
      return nil
    }

    guard
      let target = resolveDefinition(enclosingCall.erased),
      let routine = routine(namedAt: target.erased)
    else { return nil }

    let parameters = routine.parameters
    let argument = activeArgument(at: cursor, in: call, parameters: parameters)
    return (
      routineContents(routine, call: call, activeParameter: argument?.index),
      argument?.site ?? self[node].site
    )
  }

  /// Returns the source declaration and name of a function, subscript, or bundle.
  private func routine(namedAt node: AnySyntaxIdentity) -> Routine? {
    if let function = cast(node, to: FunctionDeclaration.self) {
      return Routine(
        declaration: self[function], name: self[function].identifier.site,
        hasReceiver: isMemberFunction(function))
    } else if let bundle = cast(node, to: FunctionBundleDeclaration.self) {
      return Routine(
        declaration: self[bundle], name: self[bundle].identifier.site,
        hasReceiver: isMemberFunction(bundle))
    }
    return nil
  }

  /// Finds the parameter and source range of the explicit argument at the cursor.
  private func activeArgument(
    at cursor: SourcePosition, in call: Call, parameters: ArraySlice<ParameterDeclaration.ID>
  ) -> (index: Int, site: SourceSpan)? {
    // Type checking inserts any omitted defaults in parameter order, using their declaration sites.
    guard call.arguments.count == parameters.count else { return nil }
    for (index, pair) in zip(call.arguments, parameters).enumerated() {
      let (argument, parameter) = pair
      let declaration = self[parameter]
      guard argument.value != declaration.defaultValue,
        argument.label?.value == declaration.label?.value
      else { continue }

      let value = self[argument.value].site
      guard value.source.name == cursor.source.name,
        call.site.region.lowerBound <= value.region.lowerBound,
        value.region.upperBound <= call.site.region.upperBound
      else { continue }

      let site = argument.label.map { $0.site.extended(toCover: value) } ?? value
      if site.region.contains(cursor.index) {
        return (index, site)
      }
    }
    return nil
  }

  /// Formats a declaration and any call-site argument details as Markdown.
  private func routineContents(
    _ routine: Routine, call: Call? = nil, activeParameter: Int? = nil
  ) -> String {
    let declaration = routine.declaration
    var parts = ["```hylo\n\(routineSignature(routine))\n```"]
    let start =
      declaration.annotations.first?.site ?? declaration.modifiers.first?.site
      ?? declaration.site
    let doc = documentation(before: start)
    if !doc.isEmpty {
      parts.append(doc)
    }

    let inputs = call.flatMap { type(maybeAssignedTo: $0.callee) }
      .flatMap { types.seenAsTermAbstraction($0) }
      .map { types[$0].inputs }

    var access: [String] = []
    if let receiver = routine.receiver {
      let mode = self[receiver].ascription.map { self[$0].access.value } ?? .let
      access.append("- **Receiver `self`** · `\(mode)` — \(mode.hoverDescription)")
    }

    for (i, id) in routine.parameters.enumerated() {
      let parameter = self[id]
      let input = inputs.flatMap { $0.indices.contains(i) ? $0[i] : nil }
      let mode = input?.access ?? parameter.ascription.map { self[$0].access.value } ?? .let
      let name = parameter.identifier.value
      if i == activeParameter {
        let type = input.map { " · `\(show($0.type))`" } ?? ""
        access.append("- **Argument `\(name)`** · `\(mode)`\(type) — \(mode.hoverDescription)")
      } else {
        access.append("- `\(name)` · `\(mode)` — \(mode.hoverDescription)")
      }
    }

    if !access.isEmpty {
      parts.append(access.joined(separator: "\n"))
    }

    let file = routine.name.source.name.url
    if file.isFileURL {
      let line = routine.name.start.lineAndUTF16Offset.line + 1
      parts.append("Defined in `\(file.lastPathComponent):\(line)`")
    }
    return parts.joined(separator: "\n\n")
  }

  /// Formats a signature with the names, types, and defaults as written in the declaration.
  private func routineSignature(_ routine: Routine) -> String {
    let d = routine.declaration
    let introducer = d.introducer
    var result = d.annotations.map { String($0.site.text) + "\n" }.joined()
    for modifier in d.modifiers { result += "\(modifier.site.text) " }
    result += introducer.site.text
    if !introducer.value.isInitializer { result += " \(routine.name.text)" }
    if introducer.value == .memberwiseinit { return result }

    if !d.captures.isEmpty { result += show(d.captures) }
    result += d.contextParameters.site.text
    result +=
      "(" + routine.parameters.map { String(self[$0].site.text) }.joined(separator: ", ")
      + ")"

    if !introducer.value.isInitializer {
      if !d.effect.site.region.isEmpty { result += " \(d.effect.site.text)" }
      if let output = d.output {
        result += " -> \(self[output].site.text)"
      }
    }
    return result
  }

}

/// The source information shared by ordinary and bundled routines.
private struct Routine {
  /// The declaration that supplies the signature and parameters.
  let declaration: any RoutineDeclaration & Annotatable
  /// The source span of the declared name.
  let name: SourceSpan
  /// Whether the frontend prepended a synthesized receiver parameter.
  let hasReceiver: Bool

  /// The synthesized receiver, if any.
  var receiver: ParameterDeclaration.ID? { hasReceiver ? declaration.parameters.first : nil }
  /// The parameters available to arguments in source order.
  var parameters: ArraySlice<ParameterDeclaration.ID> {
    declaration.parameters.dropFirst(hasReceiver ? 1 : 0)
  }
}

extension AccessEffect {

  /// A short explanation of the access effect for an argument or receiver.
  fileprivate var hoverDescription: String {
    switch self {
    case .let: "Borrows the value for read-only access."
    case .inout: "Can read and modify the caller’s value."
    case .set: "Initializes the value through write-only access."
    case .sink: "Consumes the value."
    case .auto: "Access depends on how the call is made."
    }
  }

}

/// Reads consecutive line-doc comments above a declaration. The frontend discards this trivia.
private func documentation(before declaration: SourceSpan) -> String {
  let source = declaration.source
  var line = declaration.start.lineAndUTF16Offset.line
  var comments: [String] = []
  while line > 0 {
    line -= 1
    let comment = source.line(line).text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard comment.hasPrefix("///") else { break }
    let text = comment.dropFirst(3)
    comments.append(String(text.hasPrefix(" ") ? text.dropFirst() : text))
  }
  return comments.reversed().joined(separator: "\n")
}
