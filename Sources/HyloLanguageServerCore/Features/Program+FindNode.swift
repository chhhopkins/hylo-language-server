import FrontEnd
import Logging

extension Program {

  /// - Requires: The source file of `position` is present in `self`.
  public func innermostTree(
    containing position: SourcePosition, reportingLogsTo logger: Logger, in f: SourceFile.ID
  ) -> AnySyntaxIdentity? {
    trees(containing: position, in: f).node
  }

  /// Finds the innermost syntax node and its closest enclosing call, if any.
  func trees(containing position: SourcePosition, in f: SourceFile.ID)
    -> (node: AnySyntaxIdentity?, call: Call.ID?)
  {
    var v = NodeFinder(position)
    visit(topLevelDeclarations(in: f), calling: &v)
    return (v.deepestMatch, v.enclosingCall)
  }

}

/// Requires that the visiting happens in a depth-first order.
private struct NodeFinder: SyntaxVisitor {

  // todo use binary search for efficiency if we can assume AST entries are sorted by position (probably they aren't though)

  let targetPosition: SourcePosition
  private(set) var deepestMatch: AnySyntaxIdentity?
  /// The nearest call enclosing the deepest match, including that node if it is a call.
  private(set) var enclosingCall: Call.ID?
  /// Matching calls on the current descent through the syntax tree.
  private var calls: [(depth: Int, id: Call.ID)] = []
  private var deepestMatchDepth: Int = -1
  private var currentDepth: Int = 0

  public init(_ targetPosition: SourcePosition) {
    self.targetPosition = targetPosition
  }

  mutating func willEnter(_ n: AnySyntaxIdentity, in program: Program) -> Bool {
    let site = program[n].site
    guard site.source.name == targetPosition.source.name else { return false }

    if site.region.containsInclusive(targetPosition.index) {
      if let call = program.cast(n, to: Call.self) {
        calls.append((currentDepth, call))
      }
      if currentDepth > deepestMatchDepth {
        deepestMatchDepth = currentDepth
        deepestMatch = n
        enclosingCall = calls.last?.id
      }
    } else {
      if program.isScope(n) {
        // If it's a scope, we know its children's sites are strictly subsumed, so we can skip them.
        return false
      }
    }

    currentDepth += 1

    return true  // continue visiting children
  }

  public mutating func willExit(_ node: AnySyntaxIdentity, in program: Program) {
    currentDepth -= 1
    if calls.last?.depth == currentDepth {
      calls.removeLast()
    }
  }

}

extension Range {

  func containsInclusive(_ i: Bound) -> Bool {
    return self.lowerBound <= i && i <= self.upperBound
  }

}
