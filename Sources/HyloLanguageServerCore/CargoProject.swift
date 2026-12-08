import Foundation
import FrontEnd

/// The Hylo module graph declared by a Cargo package.
struct CargoProject: Sendable {

  struct Module: Sendable {
    let name: String
    let sources: [URL]
    let imports: [String]
  }

  private let modules: [String: Module]
  private let owners: [URL: [String]]
  private let importers: [String: [String]]

  private init(_ definitions: [String: ModuleDefinition], relativeTo root: URL) throws {
    var modules: [String: Module] = [:]
    var owners: [URL: [String]] = [:]
    var importers: [String: [String]] = [:]

    for (name, definition) in definitions.sorted(by: { $0.key < $1.key }) {
      guard name != FrontEnd.Module.standardLibraryName else {
        throw ProjectError("The Hylo standard library is loaded separately from Cargo modules")
      }
      let paths = definition.sources.map { URL(fileURLWithPath: $0, relativeTo: root).absoluteURL }
      let sources = try Self.sourceFiles(at: paths)
      let imports = definition.imports ?? []
      for file in sources {
        owners[file, default: []].append(name)
      }
      for dependency in imports {
        importers[dependency, default: []].append(name)
      }
      modules[name] = Module(name: name, sources: sources, imports: imports)
    }

    self.modules = modules
    self.owners = owners
    self.importers = importers
    _ = try orderedModules(startingAt: modules.keys.sorted())
  }

  /// A file shared by several targets is analyzed in the first owning module by name.
  func owner(of file: URL) -> String? {
    owners[file.resolvingSymlinksInPath()]?.first
  }

  func affectedModules(by file: URL) -> Set<String> {
    var pending = owners[file.resolvingSymlinksInPath()] ?? []
    var affected: Set<String> = []
    while let name = pending.popLast() {
      if affected.insert(name).inserted {
        pending.append(contentsOf: importers[name] ?? [])
      }
    }
    return affected
  }

  func orderedModules(startingAt name: String) throws -> [Module] {
    try orderedModules(startingAt: [name])
  }

  private func orderedModules(startingAt names: [String]) throws -> [Module] {
    var visiting: Set<String> = []
    var finished: Set<String> = []
    var result: [Module] = []

    func visit(_ name: String) throws {
      guard !finished.contains(name) else { return }
      guard visiting.insert(name).inserted else {
        throw ProjectError("Cycle in Hylo module imports at '\(name)'")
      }
      guard let module = modules[name] else {
        throw ProjectError("Cargo metadata imports undeclared Hylo module '\(name)'")
      }
      for dependency in module.imports {
        try visit(dependency)
      }
      visiting.remove(name)
      finished.insert(name)
      result.append(module)
    }

    for name in names {
      try visit(name)
    }
    return result
  }

  /// Resolve only local workspace metadata. This does not run a build script or compiler.
  static func load(from manifest: URL) throws -> CargoProject? {
    guard let cargo = cargoExecutable() else {
      throw ProjectError("Cargo was not found on the language server's PATH")
    }

    let command = Process()
    let stdout = Pipe()
    command.executableURL = cargo
    command.currentDirectoryURL = manifest.deletingLastPathComponent()
    command.arguments = [
      "metadata", "--format-version", "1", "--no-deps", "--offline",
      "--manifest-path", manifest.path,
    ]
    command.standardOutput = stdout
    command.standardError = FileHandle.nullDevice
    try command.run()
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    command.waitUntilExit()
    guard command.terminationStatus == 0 else {
      throw ProjectError(
        "Cargo metadata failed for \(manifest.path) (status \(command.terminationStatus))")
    }

    let metadata = try JSONDecoder().decode(Metadata.self, from: data)
    let package = metadata.packages.first {
      URL(fileURLWithPath: $0.manifestPath).resolvingSymlinksInPath() == manifest
    }
    guard let modules = package?.metadata?.hylo?.modules else { return nil }
    return try CargoProject(modules, relativeTo: manifest.deletingLastPathComponent())
  }

  static func cargoExecutable() -> URL? {
    #if os(Windows)
      let separator: Character = ";"
      let name = "cargo.exe"
    #else
      let separator: Character = ":"
      let name = "cargo"
    #endif
    let directories = ProcessInfo.processInfo.environment["PATH"]?.split(separator: separator) ?? []
    return
      directories
      .map { URL(fileURLWithPath: String($0)).appendingPathComponent(name) }
      .first { FileManager.default.isExecutableFile(atPath: $0.path) }
  }

  private static func sourceFiles(at paths: [URL]) throws -> [URL] {
    var result: Set<URL> = []
    for path in paths {
      var directory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: path.path, isDirectory: &directory) else {
        throw ProjectError("Hylo source path does not exist: \(path.path)")
      }
      if directory.boolValue {
        guard
          let files = FileManager.default.enumerator(
            at: path, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else {
          throw ProjectError("Cannot read Hylo source directory: \(path.path)")
        }
        for case let file as URL in files where file.pathExtension == "hylo" {
          let resolved = file.resolvingSymlinksInPath()
          if try resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            result.insert(resolved)
          }
        }
      } else {
        result.insert(path.resolvingSymlinksInPath())
      }
    }
    return result.sorted { $0.path < $1.path }
  }

  private struct Metadata: Decodable {
    struct Package: Decodable {
      struct PackageMetadata: Decodable {
        struct Hylo: Decodable {
          let modules: [String: ModuleDefinition]
        }
        let hylo: Hylo?
      }
      let manifestPath: String
      let metadata: PackageMetadata?

      enum CodingKeys: String, CodingKey {
        case manifestPath = "manifest_path"
        case metadata
      }
    }
    let packages: [Package]
  }

  private struct ModuleDefinition: Decodable {
    let sources: [String]
    let imports: [String]?
  }

  private struct ProjectError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

}
