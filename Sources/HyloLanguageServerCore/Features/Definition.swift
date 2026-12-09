import FrontEnd
import JSONRPC
import LanguageServer
import LanguageServerProtocol
import Logging

extension HyloRequestHandler {

  public func definition(id: JSONId, params: TextDocumentPositionParams) async -> Response<
    DefinitionResponse
  > {
    await reportingLSPError {
      let source = try AbsoluteURL(fromUrlString: params.textDocument.uri)
      let doc = try await documentProvider.getDocumentContext(at: source)

      let p = doc.program
      let url = try AbsoluteURL(fromUrlString: params.textDocument.uri)
      let s = try p.requireSourceFile(at: url)
      let cursor = SourcePosition(params.position, in: p[sourceFile: s])
      return resolveDefinition(cursor, in: doc.program, logger: logger, in: s)
    }
  }

}

func resolveDefinition(
  _ p: SourcePosition, in program: Program, logger: Logger, in f: SourceFile.ID
) -> DefinitionResponse {
  if let d = program.innermostTree(containing: p, reportingLogsTo: logger, in: f),
    let decl = program.resolveDefinition(d)
  {
    .optionA(Location(program[decl].site))
  } else {
    nil
  }
}

extension Program {

  /// Resolves a name or callee through wrappers introduced in parsing or type checking.
  func resolveDefinition(_ node: AnySyntaxIdentity) -> DeclarationIdentity? {
    switch tag(of: node) {
    case Call.self:
      return resolveDefinition(
        self[castUnchecked(node, to: Call.self)].callee.erased)
    case StaticCall.self:
      return resolveDefinition(
        self[castUnchecked(node, to: StaticCall.self)].callee.erased)
    case InoutExpression.self:
      return resolveDefinition(
        self[castUnchecked(node, to: InoutExpression.self)].lvalue.erased)
    case NameExpression.self:
      return declaration(maybeReferredToBy: castUnchecked(node, to: NameExpression.self))?.target
    case SyntheticExpression.self:
      var witness = self[castUnchecked(node, to: SyntheticExpression.self)].value
      while true {
        switch witness.value {
        case .identity(let expression):
          return resolveDefinition(expression.erased)
        case .reference(let declaration):
          return declaration
        case .termApplication(let callee, _), .typeApplication(let callee, _):
          witness = callee
        default:
          return nil
        }
      }
    default:
      return nil
    }
  }

}
