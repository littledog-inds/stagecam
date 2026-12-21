import Testing
@testable import StageCamKit

@Suite("Skeleton")
struct SkeletonTests {
    @Test("OpenCine is pinned to a full commit SHA, never a branch or tag")
    func pinIsFullSHA() {
        #expect(OpenCinePin.isFullCommitSHA)
        #expect(OpenCinePin.shortRevision.count == 12)
        #expect(OpenCinePin.revision.hasPrefix(OpenCinePin.shortRevision))
    }

    @Test("Every expected OpenCine module is linked and its probe passes")
    func linkedModulesProbe() {
        let modules = LinkedModules.probe()
        let names = modules.map(\.name)
        for required in LinkedModules.requiredNames {
            #expect(names.contains(required), "\(required) is not linked")
        }
        #expect(Set(names).count == names.count, "duplicate probe names")
        for module in modules {
            #expect(module.ok, "\(module.name) probe failed: \(module.evidence)")
            #expect(!module.evidence.isEmpty)
        }
    }

    @Test("iPad defaults to controller, iPhone to camera")
    func defaultRoles() {
        #expect(DeviceRole.default(isPad: true) == .controller)
        #expect(DeviceRole.default(isPad: false) == .camera)
        for role in DeviceRole.allCases {
            #expect(!role.title.isEmpty)
            #expect(!role.summary.isEmpty)
        }
    }
}
