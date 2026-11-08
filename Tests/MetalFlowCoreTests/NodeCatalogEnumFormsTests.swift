import Foundation
import Testing
@testable import MetalFlowCore

@Suite struct NodeCatalogEnumFormsTests {
    /// Decodes `json` into the Swift type behind `doc` and encodes it back, as JSON.
    private func roundTrip(_ doc: EnumFieldDoc, _ json: String) throws -> JSON {
        let data = Data(json.utf8)
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        let out: Data
        switch doc {
        case .flowInputSource: out = try encoder.encode(try decoder.decode(InputSource.self, from: data))
        case .flowInputBinding, .nodeInput: out = try encoder.encode(try decoder.decode(InputBinding.self, from: data))
        case .repoMode: out = try encoder.encode(try decoder.decode(RepoMode.self, from: data))
        }
        return try JSON.parse(out)
    }

    @Test func everyDocumentedFormDecodesIntoTheRealTypeAndEncodesBack() throws {
        for doc in EnumFieldDoc.allCases {
            for form in doc.forms {
                #expect(try roundTrip(doc, form.json) == (try JSON.parse(Data(form.json.utf8))), "\(doc) \(form.json)")
            }
        }
    }

    @Test func aBareStringIsNotAValidForm() {
        #expect(throws: (any Error).self) { _ = try JSONDecoder().decode(InputSource.self, from: Data(#""text""#.utf8)) }
    }

    @Test func everyCaseOfTheEnumsIsDocumented() {
        let source = Set(EnumFieldDoc.flowInputSource.forms.map(\.json))
        #expect(source == [#"{"text":{}}"#, #"{"githubIssue":{}}"#])
        let keys = { (doc: EnumFieldDoc) in Set(doc.forms.compactMap { (try? JSON.parse(Data($0.json.utf8)))?.objectValue?.keys.first }) }
        #expect(keys(.repoMode) == ["exposed", "fixed", "thisRepo"])
        #expect(keys(.flowInputBinding) == ["exposed", "fixed"] && keys(.nodeInput) == ["exposed", "fixed"])
    }

    @Test func theCatalogTextIsGeneratedFromTheTable() throws {
        func field(_ key: String, _ name: String) throws -> NodeConfigField {
            try #require(NodeCatalog.all.first { $0.key == key }?.fields.first { $0.name == name })
        }
        for (key, name, doc) in [("flowInput", "source", EnumFieldDoc.flowInputSource), ("flowInput", "binding", .flowInputBinding), ("repo", "mode", .repoMode)] {
            let f = try field(key, name)
            #expect(f.type == "object", "\(key).\(name)")
            for form in doc.forms { #expect(f.meaning.contains(form.json), "\(key).\(name) \(form.json)") }
        }
        for form in EnumFieldDoc.nodeInput.forms { #expect(NodeCatalog.flowGuide.contains(form.json)) }
    }

    @Test func noCatalogFieldDocumentsAnEnumAsAString() {
        for info in NodeCatalog.all {
            for f in info.fields where f.type == "string" {
                #expect(!f.meaning.contains(#""text""#) && !f.meaning.contains(#""githubIssue""#), "\(info.key).\(f.name)")
            }
        }
    }
}
