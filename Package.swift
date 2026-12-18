// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PasteJet",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "PasteJet", targets: ["PasteJet"])],
    targets: [.executableTarget(name: "PasteJet")]
)
