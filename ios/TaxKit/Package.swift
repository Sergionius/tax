// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TaxKit",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(name: "TaxDomain", targets: ["TaxDomain"]),
        .library(name: "TaxInfrastructure", targets: ["TaxInfrastructure"]),
        .library(name: "TaxTerminal", targets: ["TaxTerminal"]),
        .library(name: "TaxPresentation", targets: ["TaxPresentation"])
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.20.0")
    ],
    targets: [
        .target(name: "TaxDomain"),
        .target(
            name: "TaxInfrastructure",
            dependencies: [
                "TaxDomain"
            ]
        ),
        .target(
            name: "TaxTerminal",
            dependencies: [
                "TaxDomain",
                .product(name: "SwiftTerm", package: "SwiftTerm")
            ]
        ),
        .target(
            name: "TaxPresentation",
            dependencies: ["TaxDomain", "TaxTerminal"]
        ),
        .testTarget(name: "TaxDomainTests", dependencies: ["TaxDomain"]),
        .testTarget(
            name: "TaxInfrastructureTests",
            dependencies: [
                "TaxDomain",
                "TaxInfrastructure"
            ]
        ),
        .testTarget(name: "TaxTerminalTests", dependencies: ["TaxTerminal"]),
        .testTarget(name: "TaxPresentationTests", dependencies: ["TaxPresentation", "TaxDomain", "TaxTerminal"])
    ],
    swiftLanguageModes: [.v6]
)
