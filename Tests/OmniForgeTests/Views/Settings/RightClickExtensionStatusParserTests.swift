import XCTest
@testable import OmniForge

final class RightClickExtensionStatusParserTests: XCTestCase {
    func test_plusPrefixMarksExtensionAsEnabled() {
        let output = """
        +    com.vivo.pcsuite.pcsuite-ex(1.0)
             com.aone.keka.KekaFinderIntegration(1.6.8)
        +    app.omniforge.FinderSync(4.5.0)
        """
        XCTAssertTrue(RightClickExtensionStatusParser.isEnabled(pluginkitOutput: output))
    }

    func test_unmarkedOrMinusPrefixIsTreatedAsDisabled() {
        let unmarked = """
             com.aone.keka.KekaFinderIntegration(1.6.8)
             app.omniforge.FinderSync(4.5.0)
        """
        XCTAssertFalse(RightClickExtensionStatusParser.isEnabled(pluginkitOutput: unmarked))

        let disabled = """
        -    app.omniforge.FinderSync(4.5.0)
        """
        XCTAssertFalse(RightClickExtensionStatusParser.isEnabled(pluginkitOutput: disabled))
    }

    func test_emptyOrOtherEnabledPluginReturnsFalse() {
        XCTAssertFalse(RightClickExtensionStatusParser.isEnabled(pluginkitOutput: ""))
        let other = "+    com.other.FinderSync(1.0)"
        XCTAssertFalse(RightClickExtensionStatusParser.isEnabled(pluginkitOutput: other))
    }
}
