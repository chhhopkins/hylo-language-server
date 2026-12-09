# Hylo Language Server

Language server for the [Hylo](https://github.com/hylo-lang/hylo) programming language.

The [Hylo VSCode extension](https://github.com/hylo-lang/vscode-hylo) dynamically downloads the LSP binaries for the current OS and architecture. Currently, we support Linux, macOS, and Windows, amd64 (x64) and aarch64 (arm64).

## Supported IDEs
We currently support Neovim and VSCode, but eventually we plan to add support for many more. If you'd like to add support for another IDE, please open an issue or join our [Slack](https://hylo-lang.slack.com/).

## Features

The Hylo language server currently supports the following LSP features:

- Go to definition
- Diagnostics
- Document highlight (for highlighting names referring to the same entity as the cursor)
- Document symbols (for showing the outline of the document)
- Hover with function signatures, documentation, and source locations
- Find references
- Rename
- Semantic tokens (used for semantic syntax highlighting)

### Custom commands
Custom commands are available through the `executeCommand` LSP request.

#### `givens`
Lists the givens (the available implicit context) at the cursor position.

Arguments:
- `0`: `LSP.Location` - the location of the cursor

Returns:
- `string[]` - the list of stringified givens at the cursor position

## Cargo projects

Open the package directory in your editor with Cargo on the language server's `PATH`. Declare the
Hylo sources and their direct imports in `Cargo.toml`.

```toml
[package.metadata.hylo.modules.Library]
sources = ["Sources/Library"]

[package.metadata.hylo.modules.App]
sources = ["Sources/App/main.hylo"]
imports = ["Library"]
```

Source paths are relative to the package manifest. They may point to a Hylo file or a directory.
The server reads local Cargo metadata and analyzes these modules in memory. Your Cargo build script
continues to handle native libraries and linking.

## Developing

Build the server with Swift 6.3 or newer. The VSCode extension also uses Node.js.

To build and install a local dev version of the LSP + VSCode extension that has the LSP executables bundled:

```sh
./dev-build-and-install-vscode-extension.sh
```

To test out a released version of the LSP together with your latest local changes to the VSCode extension, you can use the following script:

```sh
./release-build-and-install-vscode-extension.sh
```
### Code formatting
The project uses `swift-format` bundled by the Swift toolchain to enforce a consistent code style.

- Use `./format.sh` to format the code.
- Use `./lint.sh` to check the code.

## Installing the Cargo-aware preview

The preview archive targets Apple Silicon on macOS 26 or newer. Download the
`hylo-language-server-macos-arm64.tar.gz` archive from this fork's
[releases](https://github.com/ChopkinsAtMethod/hylo-language-server/releases).
Extract it into its own directory and keep `Hylo_StandardLibrary.bundle` next to
the executable. The corresponding `.sha256` file lists the checksum for each
archive.

Configure your editor to launch the extracted `hylo-language-server` with
`--stdio`. In Zed, set the binary path in `lsp.hylo-lsp.binary.path`.
Cargo must be on the language server's PATH for Cargo project discovery.
Hylo compiler version 0.0.9 is the tested build toolchain.

## Publishing

A version tag such as `v0.1.0-cargo.1` triggers the release workflow. It runs Swift
tests, builds the server on macOS ARM64, and attaches verified archives to a
draft GitHub release. Review the draft and smoke-test an extracted archive
against a Cargo project before publishing.
