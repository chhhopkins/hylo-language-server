import Foundation
import FrontEnd
import JSONRPC
import LanguageServer
import LanguageServerProtocol
import Logging
import StandardLibrary

public protocol TextDocumentProtocol {

  var uri: DocumentUri { get }

}

extension TextDocumentIdentifier: TextDocumentProtocol {}
extension TextDocumentItem: TextDocumentProtocol {}
extension VersionedTextDocumentIdentifier: TextDocumentProtocol {}

public enum GetDocumentContextError: Error {

  case invalidUri(DocumentUri)
  case documentNotOpened(AbsoluteURL)

}

/// Cached standard library data
private struct StandardLibraryCache {

  let program: Program
  let fingerprint: UInt64

  init(program: Program, sources: [SourceFile]) {
    self.program = program
    self.fingerprint = SourceFile.fingerprint(contentsOf: sources)
  }

}

/// A simple compilation helper for LSP document processing
private struct CompilationHelper {

  var program: Program

  init() {
    self.program = Program()
  }

  /// Parses sources into a module
  @discardableResult
  mutating func parse(_ sources: [SourceFile], into module: Module.ID) async -> (
    elapsed: Duration, containsError: Bool
  ) {
    let clock = ContinuousClock()
    let elapsed = clock.measure {
      modify(&program[module]) { (m) in
        for s in sources { m.addSource(s) }
      }
    }
    return (elapsed, program[module].containsError)
  }

  /// Assigns scopes to trees in module
  @discardableResult
  mutating func assignScopes(of module: Module.ID) async -> (elapsed: Duration, containsError: Bool)
  {
    let clock = ContinuousClock()
    let elapsed = await clock.measure {
      await program.assignScopes(module)
    }
    return (elapsed, program[module].containsError)
  }

  /// Assigns types to trees in module
  @discardableResult
  mutating func assignTypes(of module: Module.ID) async -> (elapsed: Duration, containsError: Bool)
  {
    let clock = ContinuousClock()
    let elapsed = clock.measure {
      program.assignTypes(module, loggingInferenceWhere: { _, _ in false })
    }
    return (elapsed, program[module].containsError)
  }

}

/// Manages open documents and their lazily analyzed program.
///
/// ## Initialization
/// `DocumentProvider` follows a two-phase setup required by the LSP protocol:
///
/// 1. Create an instance via `init(connection:logger:standardLibrary:)` before the
///    client handshake (or via `make(connection:logger:standardLibrary:params:)` when
///    `InitializeParams` are already available, e.g. in tests).
/// 2. Call `initialize(_:)` exactly once when the LSP `initialize` request arrives to
///    record the workspace root and folders.  All workspace-relative queries assume
///    this step has been completed.
///
/// This separation exists because the server must begin listening for messages before
/// the client sends `initialize`; the params are therefore not available at construction
/// time in the live-server path.
public actor DocumentProvider {

  private struct ProjectModule: Hashable {
    let manifest: URL
    let name: String
  }

  private struct ProjectLoad {
    let id = UUID()
    let task: Task<CargoProject?, any Error>
  }

  private struct Analysis {
    let id = UUID()
    let task: Task<Program, any Error>
  }

  private var documents: [URL: DocumentContext] = [:]
  private var openDocuments: [URL: Document] = [:]
  private var workspaceRoots: [URL] = []
  private var watchedFilesSupported = false
  private var manifestsByDirectory: [URL: URL?] = [:]
  private var cargoLoads: [URL: ProjectLoad] = [:]
  private var cargoProjects: [URL: CargoProject] = [:]
  private var cargoRevision = 0
  private var projectPrograms: [ProjectModule: Analysis] = [:]
  public let logger: Logger
  let connection: JSONRPCClientConnection
  var workspaceFolders: [WorkspaceFolder] = []

  // Standard library caching
  private var stdlibCache: [AbsoluteURL: StandardLibraryCache] = [:]
  public let defaultStdlibRoot: URL

  /// Creates an instance ready for the pre-handshake phase of the LSP lifecycle.
  ///
  /// Call `initialize(_:)` once the LSP `initialize` request is received.
  public init(connection: JSONRPCClientConnection, logger: Logger, standardLibrary: URL) {
    self.logger = logger
    self.connection = connection
    defaultStdlibRoot = standardLibrary
    logger.info("Using stdlib path: \(standardLibrary)")
  }

  /// Creates a fully initialized instance from `params` and returns the corresponding
  /// `InitializationResponse`.  Use this factory when `InitializeParams` are available
  /// at construction time (e.g. in tests or when replaying a recorded session).
  public static func make(
    connection: JSONRPCClientConnection,
    logger: Logger,
    standardLibrary: URL,
    parameters: InitializeParams
  ) async throws(AnyJSONRPCResponseError) -> (DocumentProvider, InitializationResponse) {
    let provider = DocumentProvider(
      connection: connection, logger: logger, standardLibrary: standardLibrary)
    let response = try await provider.initialize(parameters)
    return (provider, response)
  }

  /// Applies the LSP `initialize` handshake parameters to this instance and returns the available server capabilities.
  public func initialize(
    _ params: InitializeParams
  ) async throws(AnyJSONRPCResponseError) -> InitializationResponse {
    workspaceFolders = params.workspaceFolders ?? []
    workspaceRoots = workspaceFolders.compactMap { Self.fileURL($0.uri) }
    if workspaceRoots.isEmpty, let uri = params.rootUri, let root = Self.fileURL(uri) {
      workspaceRoots = [root]
    }
    watchedFilesSupported =
      params.capabilities.workspace?.didChangeWatchedFiles?.dynamicRegistration == true

    logger.info(
      "Initialize in working directory: \(FileManager.default.currentDirectoryPath), with workspace folders: \(workspaceFolders)"
    )

    let serverInfo = ServerInfo(name: "hylo", version: "0.1.0")
    return InitializationResponse(capabilities: serverCapabilities, serverInfo: serverInfo)
  }

  public func changeWorkspaceFolders(added: [WorkspaceFolder], removed: [WorkspaceFolder]) async {
    workspaceFolders.removeAll { removed.contains($0) }
    workspaceFolders.append(contentsOf: added)
    let removedRoots = removed.compactMap { Self.fileURL($0.uri) }
    workspaceRoots.removeAll { removedRoots.contains($0) }
    workspaceRoots.append(contentsOf: added.compactMap { Self.fileURL($0.uri) })
    invalidateCargoProjects()
  }

  private static func fileURL(_ uri: String) -> URL? {
    guard let url = URL(string: uri), url.isFileURL else { return nil }
    return url.resolvingSymlinksInPath()
  }

  func registerProjectFileWatching() async {
    guard watchedFilesSupported else { return }
    let options = DidChangeWatchedFilesRegistrationOptions(watchers: [
      FileSystemWatcher(globPattern: "**/Cargo.toml"),
      FileSystemWatcher(globPattern: "**/*.hylo"),
    ])
    do {
      let data = try JSONEncoder().encode(options)
      let registration = Registration(
        id: "hylo-cargo-project-files",
        method: "workspace/didChangeWatchedFiles",
        registerOptions: try JSONDecoder().decode(LSPAny.self, from: data))
      let _: LSPAny? = try await connection.sendRequest(
        .clientRegisterCapability(RegistrationParams(registrations: [registration]), { _ in }))
    } catch {
      logger.debug("Could not register Cargo project file watchers: \(error)")
    }
  }

  func projectFilesChanged(_ changes: [FileEvent]) {
    for change in changes {
      guard let file = Self.fileURL(change.uri) else { continue }
      if file.lastPathComponent == "Cargo.toml" {
        invalidateCargoProjects()
      } else if file.pathExtension == "hylo" {
        if change.type == .changed {
          invalidateAnalysis(for: AbsoluteURL(file))
        } else {
          invalidateCargoProjects()
        }
      }
    }
  }

  private func invalidateCargoProjects() {
    cargoRevision += 1
    manifestsByDirectory.removeAll()
    cargoLoads.removeAll()
    cargoProjects.removeAll()
    projectPrograms.removeAll()
  }

  private func invalidateAnalysis(for file: AbsoluteURL) {
    let path = file.url.resolvingSymlinksInPath()
    documents.removeValue(forKey: path)
    for (manifest, project) in cargoProjects {
      for name in project.affectedModules(by: path) {
        projectPrograms.removeValue(forKey: ProjectModule(manifest: manifest, name: name))
      }
    }
  }

  public func isStdlibDocument(_ uri: AbsoluteURL) -> Bool {
    let (_, isStdlibDocument) = getStdlibPath(uri)
    return isStdlibDocument
  }

  public func getStdlibPath(_ uri: AbsoluteURL) -> (stdlibPath: AbsoluteURL, isStdlibDocument: Bool)
  {
    var it = uri.url.deletingLastPathComponent()

    // Check if current document is inside a stdlib source directory
    while it.path != "/" {
      let voidPath = NSString.path(withComponents: [it.path, "Core", "Void.hylo"])
      let fm = FileManager.default
      var isDirectory: ObjCBool = false
      if fm.fileExists(atPath: voidPath, isDirectory: &isDirectory) && !isDirectory.boolValue {
        logger.info("Use local stdlib path: \(it.path)")
        return (AbsoluteURL(it), true)
      }

      it = it.deletingLastPathComponent()
    }

    return (AbsoluteURL(defaultStdlibRoot), false)
  }

  // MARK: - Standard Library Management

  /// Loads standard library sources from the given path
  private func loadStandardLibrarySources(from stdlibPath: AbsoluteURL) throws -> [SourceFile] {
    var sources: [SourceFile] = []

    try SourceFile.forEach(in: stdlibPath.url) { sourceFile in
      sources.append(sourceFile)
    }
    return sources
  }

  /// Builds a program with standard library loaded and typed
  private func buildStandardLibraryProgram(from stdlibPath: AbsoluteURL) async throws
    -> StandardLibraryCache
  {
    logger.debug("Building standard library program from: \(stdlibPath)")

    // Load sources
    let sources = try loadStandardLibrarySources(from: stdlibPath)

    // Create program and helper
    var helper = CompilationHelper()
    let moduleId = helper.program.demandModule(Module.standardLibraryName)

    // Parse sources
    let (parseTime, parseError) = await helper.parse(sources, into: moduleId)
    logger.debug("Standard library parsing took: \(parseTime)")
    if parseError {
      logger.error("Standard library parsing failed")
      // Continue anyway for LSP features, just log the error
    }

    // Assign scopes
    let (scopeTime, scopeError) = await helper.assignScopes(of: moduleId)
    logger.debug("Standard library scope assignment took: \(scopeTime)")
    if scopeError {
      logger.error("Standard library scope assignment failed")
      // Continue anyway for LSP features
    }

    // Type check
    let (typeTime, typeError) = await helper.assignTypes(of: moduleId)
    logger.debug("Standard library type checking took: \(typeTime)")
    if typeError {
      logger.error("Standard library type checking failed")
      // Continue anyway for LSP features
    }

    return StandardLibraryCache(program: helper.program, sources: sources)
  }

  /// Gets or builds the standard library program, with caching
  private func getStandardLibraryProgram(root stdlibPath: AbsoluteURL) async throws
    -> StandardLibraryCache
  {
    // Return cached version if available (invalidation is handled by invalidateStandardLibraryCache)
    if let cached = stdlibCache[stdlibPath] {
      return cached
    }

    // Build new program
    let cache = try await buildStandardLibraryProgram(from: stdlibPath)
    stdlibCache[stdlibPath] = cache
    return cache
  }

  /// Invalidates standard library cache for the given path
  private func invalidateStandardLibraryCache(for stdlibPath: AbsoluteURL) {
    logger.debug("Invalidating standard library cache for: \(stdlibPath)")
    stdlibCache.removeValue(forKey: stdlibPath)
  }

  // MARK: - Program Building

  private func cargoManifest(for file: AbsoluteURL) -> URL? {
    guard file.url.isFileURL else { return nil }
    let directory = file.url.resolvingSymlinksInPath().deletingLastPathComponent()
    if let cached = manifestsByDirectory[directory] { return cached }
    guard
      let root =
        workspaceRoots
        .filter({ directory.pathComponents.starts(with: $0.pathComponents) })
        .max(by: { $0.pathComponents.count < $1.pathComponents.count })
    else { return nil }

    var cursor = directory
    var manifest: URL?
    while true {
      let candidate = cursor.appendingPathComponent("Cargo.toml")
      if FileManager.default.fileExists(atPath: candidate.path) {
        manifest = candidate.resolvingSymlinksInPath()
        break
      }
      if cursor.pathComponents == root.pathComponents { break }
      cursor.deleteLastPathComponent()
    }
    manifestsByDirectory.updateValue(manifest, forKey: directory)
    return manifest
  }

  private func cargoModule(for file: AbsoluteURL) async -> (ProjectModule, CargoProject)? {
    while let manifest = cargoManifest(for: file) {
      if let cached = cargoProjects[manifest] {
        guard let owner = cached.owner(of: file.url) else { break }
        return (ProjectModule(manifest: manifest, name: owner), cached)
      }

      let revision = cargoRevision
      let load: ProjectLoad
      if let cached = cargoLoads[manifest] {
        load = cached
      } else {
        load = ProjectLoad(task: Task.detached { try CargoProject.load(from: manifest) })
        cargoLoads[manifest] = load
      }

      do {
        let project = try await load.task.value
        guard revision == cargoRevision else { continue }
        guard let project else { break }
        cargoProjects[manifest] = project
        guard let owner = project.owner(of: file.url) else { break }
        return (ProjectModule(manifest: manifest, name: owner), project)
      } catch {
        guard revision == cargoRevision else { continue }
        if cargoLoads[manifest]?.id == load.id {
          cargoLoads.removeValue(forKey: manifest)
          logger.error(
            "Could not load Hylo Cargo project at \(manifest.path): \(error.localizedDescription)")
        }
        break
      }
    }

    // A package can declare a source path outside the directory containing its manifest.
    for (manifest, project) in cargoProjects.sorted(by: { $0.key.path < $1.key.path }) {
      if let owner = project.owner(of: file.url) {
        return (ProjectModule(manifest: manifest, name: owner), project)
      }
    }
    return nil
  }

  private func cargoAnalysis(
    for key: ProjectModule, project: CargoProject, document: Document, stdlib: AbsoluteURL
  ) -> Analysis {
    if let cached = projectPrograms[key] { return cached }
    let buffers = openDocuments
    let requestedPath = document.uri.url.resolvingSymlinksInPath()
    let analysis = Analysis(
      task: Task {
        let base = try await getStandardLibraryProgram(root: stdlib).program
        return try await Task.detached {
          var helper = CompilationHelper()
          helper.program = base
          for module in try project.orderedModules(startingAt: key.name) {
            let id = helper.program.demandModule(.init(module.name))
            helper.program[id].addDependency(Module.standardLibraryName)
            for dependency in module.imports {
              helper.program[id].addDependency(.init(dependency))
            }
            let sources = try module.sources.map { file in
              if file == requestedPath {
                return SourceFile(name: document.uri.localFileName, contents: document.text)
              }
              if let open = buffers[file] {
                return SourceFile(name: open.uri.localFileName, contents: open.text)
              }
              return try SourceFile(contentsOf: file)
            }
            await helper.parse(sources, into: id)
            await helper.assignScopes(of: id)
            await helper.assignTypes(of: id)
          }
          return helper.program
        }.value
      })
    projectPrograms[key] = analysis
    return analysis
  }

  /// Builds a program for a document outside a declared Cargo module.
  private func buildStandaloneProgram(url: AbsoluteURL, text: String) async throws -> Program {
    let (standardLibrary, isStdlibDocument) = getStdlibPath(url)

    if isStdlibDocument {
      // Document is part of standard library - just return the stdlib program
      return try await getStandardLibraryProgram(root: standardLibrary).program
    }

    // Create a copy of the standard library program
    var program = try await getStandardLibraryProgram(root: standardLibrary).program

    // Add the main module for user code
    let mainModuleId = program.demandModule(.init("MainModule"))

    program[mainModuleId].addDependency(Module.standardLibraryName)

    let sourceFile = SourceFile(name: .local(url.url), contents: text)

    var helper = CompilationHelper()
    helper.program = program

    // Parse the main file
    let (parseTime, parseError) = await helper.parse([sourceFile], into: mainModuleId)
    logger.debug("Main module parsing took: \(parseTime)")
    if parseError {
      logger.error("Main module parsing failed\n\(render(helper.program.diagnostics))")
      // Continue anyway for LSP features
    }

    // Assign scopes
    let (scopeTime, scopeError) = await helper.assignScopes(of: mainModuleId)
    logger.debug("Main module scope assignment took: \(scopeTime)")
    if scopeError {
      logger.error("Main module scope assignment failed\n\(render(helper.program.diagnostics))")
      // Continue anyway for LSP features
    }

    // Type check
    let (typeTime, typeError) = await helper.assignTypes(of: mainModuleId)
    logger.debug("Main module type checking took: \(typeTime)")
    if typeError {
      logger.error("Main module type checking failed.\n\(render(helper.program.diagnostics))")
      // Continue anyway for LSP features
    }

    return helper.program
  }

  /// Renders the diagnostics in `ds` to a newline-separated string.
  func render(_ ds: some Sequence<FrontEnd.Diagnostic>) -> String {
    var o = ""
    for d in ds {
      d.render(into: &o, showingPaths: .absolute, style: .unstyled)
    }
    return o
  }

  public func updateDocument(_ params: DidChangeTextDocumentParams) async throws {
    let uri = try AbsoluteURL(fromUrlString: params.textDocument.uri)
    let path = uri.url.resolvingSymlinksInPath()
    guard var document = openDocuments[path] else {
      throw DocumentProviderError("Could not find opened document: \(uri)")
    }

    try document.applyChanges(params.contentChanges, version: params.textDocument.version)
    openDocuments[path] = document
    invalidateAnalysis(for: uri)

    let (stdlibPath, isStdlibDocument) = getStdlibPath(uri)
    if isStdlibDocument {
      invalidateStandardLibraryCache(for: stdlibPath)
      projectPrograms.removeAll()
    }
  }

  /// Keeps client text separate from disk-backed document contexts.
  public func registerDocument(_ params: DidOpenTextDocumentParams) async throws {
    let document = try Document(textDocument: params.textDocument)
    let file = document.uri.url.resolvingSymlinksInPath()
    openDocuments[file] = document
    invalidateAnalysis(for: document.uri)
  }

  /// Returns to disk contents when the client releases its buffer.
  public func unregisterDocument(_ params: DidCloseTextDocumentParams) throws {
    let uri = try AbsoluteURL(fromUrlString: params.textDocument.uri)
    let file = uri.url.resolvingSymlinksInPath()
    guard openDocuments.removeValue(forKey: file) != nil else {
      throw DocumentProviderError("Could not find opened document to remove at: \(uri)")
    }
    invalidateAnalysis(for: uri)
  }

  private func document(at url: AbsoluteURL) throws -> Document {
    if let open = openDocuments[url.url.resolvingSymlinksInPath()] {
      return Document(uri: url, version: open.version, text: open.text)
    }
    guard let text = try? String(contentsOf: url.url, encoding: .utf8) else {
      throw GetDocumentContextError.documentNotOpened(url)
    }
    return Document(uri: url, version: 0, text: text)
  }

  public func getDocumentContext(at url: AbsoluteURL) async throws -> DocumentContext {
    let (stdlib, isStdlibDocument) = getStdlibPath(url)
    if !isStdlibDocument, let (key, project) = await cargoModule(for: url) {
      let document = try document(at: url)
      let analysis = cargoAnalysis(for: key, project: project, document: document, stdlib: stdlib)
      do {
        let program = try await analysis.task.value
        if projectPrograms[key]?.id != analysis.id {
          try Task.checkCancellation()
          return try await getDocumentContext(at: url)
        }
        if program.sourceFile(named: url.localFileName) == nil {
          // A file may be opened through an alias of the path recorded in Cargo metadata.
          projectPrograms.removeValue(forKey: key)
          let refreshed = cargoAnalysis(
            for: key, project: project, document: document, stdlib: stdlib)
          let refreshedProgram = try await refreshed.task.value
          if projectPrograms[key]?.id != refreshed.id {
            try Task.checkCancellation()
            return try await getDocumentContext(at: url)
          }
          return DocumentContext(document, program: refreshedProgram)
        }
        return DocumentContext(document, program: program)
      } catch {
        if projectPrograms[key]?.id == analysis.id { projectPrograms.removeValue(forKey: key) }
        throw error
      }
    }

    let path = url.url.resolvingSymlinksInPath()
    if let cached = documents[path], cached.url == url { return cached }
    let document = try document(at: url)

    do {
      let program = try await buildStandaloneProgram(url: url, text: document.text)
      let context = DocumentContext(document, program: program)
      if let open = openDocuments[path], open.version == document.version,
        open.text == document.text
      {
        documents[path] = context
      }
      return context
    } catch {
      logger.error("Failed to build program for \(url): \(error)")
      return DocumentContext(document, program: Program())
    }
  }

}

public struct DocumentProviderError: Error {

  public let message: String

  public init(_ message: String) {
    self.message = message
  }

}
