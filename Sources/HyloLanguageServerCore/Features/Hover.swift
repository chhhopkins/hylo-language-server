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

      if let details = p.declarationHover(at: cursor, node: node, enclosingCall: call) {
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

  /// Returns hover text for a declaration, a resolved reference, or a call argument.
  fileprivate func declarationHover(
    at cursor: SourcePosition, node: AnySyntaxIdentity,
    enclosingCall: Call.ID?
  ) -> (text: String, site: SourceSpan)? {
    if let declaration = self[node] as? any TypeDeclaration,
      declaration.identifier.site.region.containsInclusive(cursor.index),
      let target = castToDeclaration(node)
    {
      return (definitionContents(target), declaration.identifier.site)
    }

    if let routine = routine(namedAt: node), routine.name.region.containsInclusive(cursor.index) {
      return (routineContents(routine), routine.name)
    }

    if let target = resolveDefinition(node) {
      if let routine = routine(namedAt: target.erased) {
        let call = cast(node, to: Call.self).map { self[$0] }
        let argument = call.flatMap {
          activeArgument(at: cursor, in: $0, parameters: routine.parameters)
        }
        var contents = routineContents(routine, call: call, activeParameter: argument?.index)
        if let call, isOperatorCall(call), let result = type(maybeAssignedTo: node),
          result != .error
        {
          contents += "\n\nResult type `\(show(result))`"
        }
        return (contents, argument?.site ?? self[node].site)
      }

      var contents = definitionContents(target, at: node)
      if let (call, routine) = surroundingRoutine(enclosingCall),
        let argument = activeArgument(at: cursor, in: call, parameters: routine.parameters)
      {
        let parameter = routine.parameters[routine.parameters.startIndex + argument.index]
        let inputs = callParameters(of: call)
        let input = inputs.flatMap {
          $0.indices.contains(argument.index) ? $0[argument.index] : nil
        }
        contents += "\n\n" + parameterAccess(self[parameter], input: input, isActive: true)
      }
      return (contents, self[node].site)
    }

    guard let (call, routine) = surroundingRoutine(enclosingCall) else { return nil }
    let argument = activeArgument(at: cursor, in: call, parameters: routine.parameters)
    return (
      routineContents(routine, call: call, activeParameter: argument?.index),
      argument?.site ?? self[node].site
    )
  }

  /// Returns the routine and call used to describe an argument at the cursor.
  private func surroundingRoutine(_ node: Call.ID?) -> (Call, Routine)? {
    guard let node, !isOperatorCall(self[node]),
      let target = resolveDefinition(node.erased),
      let routine = routine(namedAt: target.erased)
    else { return nil }
    return (self[node], routine)
  }

  /// Returns whether the call uses operator notation.
  private func isOperatorCall(_ call: Call) -> Bool {
    guard let callee = cast(call.callee, to: NameExpression.self) else { return false }
    return self[callee].name.value.notation != .none
  }

  /// Formats the declaration that Go to Definition resolves, including a source location.
  private func definitionContents(
    _ target: DeclarationIdentity, at reference: AnySyntaxIdentity? = nil
  )
    -> String
  {
    if let trait = cast(target, to: TraitDeclaration.self) {
      return traitContents(self[trait])
    }

    let declaration = self[target]
    var documented = target
    var signature: String
    switch declaration {
    case let structure as StructDeclaration:
      signature = nominalSignature(
        "struct \(structure.identifier.value)",
        parameters: structure.parameters, conformances: structure.conformances)
    case let enumeration as EnumDeclaration:
      signature = nominalSignature(
        "enum \(enumeration.identifier.value)",
        parameters: enumeration.parameters, conformances: enumeration.conformances,
        representation: enumeration.representation)
    case let variable as VariableDeclaration:
      signature = variable.identifier.value
      var typeText: String? = nil
      if let id = cast(target, to: VariableDeclaration.self),
        let binding = bindingDeclaration(containing: id)
      {
        documented = DeclarationIdentity(binding)
        let pattern = self[self[binding].pattern]
        let introducer =
          self[binding].role == .given ? "given" : pattern.introducer.value.description
        signature = "\(introducer) \(signature)"
        if pattern.pattern.erased == target.erased, let ascription = pattern.ascription {
          typeText = String(self[ascription].site.text)
        }
      }
      if typeText == nil,
        let type = reference.flatMap({ type(maybeAssignedTo: $0) })
          ?? type(maybeAssignedTo: target), type != .error
      {
        let value = types.cast(type, to: RemoteType.self).map { types[$0].projectee } ?? type
        typeText = show(value)
      }
      if let typeText { signature += ": \(typeText)" }
    default:
      signature = declaration.site.region.isEmpty ? show(target) : String(declaration.site.text)
    }

    let modifiers = modifiers(documented)
    let prefix = modifiers.map { String($0.site.text) }.joined(separator: " ")
    if !prefix.isEmpty { signature = "\(prefix) \(signature)" }
    var parts = ["```hylo\n\(signature)\n```"]
    let annotations = (self[documented] as? any Annotatable)?.annotations
    let start = annotations?.first?.site ?? modifiers.first?.site ?? self[documented].site
    let doc = documentation(before: start)
    if !doc.isEmpty { parts.append(doc) }
    if let location = definitionLocation(of: declaration.site) { parts.append(location) }
    return parts.joined(separator: "\n\n")
  }

  /// Formats a struct or enum header without expanding its members.
  private func nominalSignature(
    _ head: String, parameters: [GenericParameterDeclaration.ID],
    conformances: [ConformanceDeclaration.ID], representation: ExpressionIdentity? = nil
  ) -> String {
    var signature = head
    if !parameters.isEmpty {
      let written = parameters.map { self[$0].site.text }.joined(separator: ", ")
      signature += "<\(written)>"
    }
    if let representation { signature += "(\(self[representation].site.text))" }
    if !conformances.isEmpty {
      let written = conformances.map { self[$0].site.text }.joined(separator: " & ")
      signature += " is \(written)"
    }
    return signature
  }

  /// Formats a trait header, member signatures, and source information as Markdown.
  private func traitContents(_ trait: TraitDeclaration) -> String {
    let modifiers = trait.modifiers.map { String($0.site.text) }
    var header = (modifiers + ["trait", trait.identifier.value]).joined(separator: " ")
    if !trait.parameters.isEmpty {
      let parameters = trait.parameters.map { String(self[$0].site.text) }
      header += "<\(parameters.joined(separator: ", "))>"
    }

    var refinements: [String] = []
    var members: [String] = []
    for member in trait.members {
      if let conformance = cast(member, to: ConformanceDeclaration.self),
        self[conformance].introducer.text == "refines"
      {
        refinements.append(String(self[conformance].site.text))
      } else if let routine = routine(namedAt: member.erased) {
        var signature = routineSignature(routine, includingAnnotations: false)
        if let bundle = cast(member, to: FunctionBundleDeclaration.self) {
          let effects = self[bundle].variants.map { String(self[$0].effect.site.text) }
          if !effects.isEmpty {
            signature += " { \(effects.joined(separator: " ")) }"
          }
        }
        members.append(signature)
      } else {
        members.append(String(self[member].site.text))
      }
    }

    if !refinements.isEmpty {
      header += " refines " + refinements.joined(separator: " & ")
    }
    let body = members.flatMap { $0.components(separatedBy: .newlines) }
      .map { "  " + $0 }.joined(separator: "\n")
    let declaration = body.isEmpty ? "\(header) {}" : "\(header) {\n\(body)\n}"
    var parts = ["```hylo\n\(declaration)\n```"]
    let start = trait.annotations.first?.site ?? trait.modifiers.first?.site ?? trait.site
    let doc = documentation(before: start)
    if !doc.isEmpty {
      parts.append(doc)
    }
    if let location = definitionLocation(of: trait.identifier.site) {
      parts.append(location)
    }
    return parts.joined(separator: "\n\n")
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

    let inputs = call.flatMap { callParameters(of: $0) }

    var access: [String] = []
    if let receiver = routine.receiver {
      let mode = self[receiver].ascription.map { self[$0].access.value } ?? .let
      access.append("- **Receiver `self`** · `\(mode)` — \(mode.hoverDescription)")
    }

    for (i, id) in routine.parameters.enumerated() {
      let input = inputs.flatMap { $0.indices.contains(i) ? $0[i] : nil }
      access.append(parameterAccess(self[id], input: input, isActive: i == activeParameter))
    }

    if !access.isEmpty {
      parts.append(access.joined(separator: "\n"))
    }

    if let location = definitionLocation(of: routine.name) {
      parts.append(location)
    }
    return parts.joined(separator: "\n\n")
  }

  /// Returns the parameter types instantiated at a call, if available.
  private func callParameters(of call: Call) -> [Parameter]? {
    type(maybeAssignedTo: call.callee)
      .flatMap { types.seenAsTermAbstraction($0) }
      .map { types[$0].inputs }
  }

  /// Formats a parameter's access mode and, at its argument, the instantiated type.
  private func parameterAccess(
    _ parameter: ParameterDeclaration, input: Parameter?, isActive: Bool
  ) -> String {
    let mode = input?.access ?? parameter.ascription.map { self[$0].access.value } ?? .let
    let name = parameter.identifier.value
    if isActive {
      let type = input.map { " · `\(show($0.type))`" } ?? ""
      return "- **Argument `\(name)`** · `\(mode)`\(type) — \(mode.hoverDescription)"
    }
    return "- `\(name)` · `\(mode)` — \(mode.hoverDescription)"
  }

  /// Formats a signature with the names, types, and defaults as written in the declaration.
  private func routineSignature(_ routine: Routine, includingAnnotations: Bool = true) -> String {
    let d = routine.declaration
    let introducer = d.introducer
    var result =
      includingAnnotations ? d.annotations.map { String($0.site.text) + "\n" }.joined() : ""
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

/// Formats the filename and line of a declaration in a local file.
private func definitionLocation(of name: SourceSpan) -> String? {
  let file = name.source.name.url
  guard file.isFileURL else { return nil }
  let line = name.start.lineAndUTF16Offset.line + 1
  return "Defined in `\(file.lastPathComponent):\(line)`"
}

/// Reads consecutive line-doc comments above a declaration. The frontend discards this trivia.
private func documentation(before declaration: SourceSpan) -> String {
  let source = declaration.source
  var line = declaration.start.lineAndUTF16Offset.line
  let lineStart = source.line(line).bounds.region.lowerBound
  let prefix = source.text[lineStart ..< declaration.region.lowerBound]
  // An inline declaration may follow the name of the declaration the comment documents.
  guard prefix.allSatisfy(\.isWhitespace) else { return "" }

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
