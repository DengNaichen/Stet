import Foundation
import os
import Testing
@testable import Stet

struct HerdrScreenReaderTests {
    @Test(arguments: ["stable", "switched", "overlay", "timeout", "remote"])
    func screenStaysBoundToCapturedLocalPane(_ mode: String) async throws {
        let read = OSAllocatedUnfairLock(initialState: false)
        let reader = HerdrScreenReader(
            app: URL(filePath: "/fixture/Herdr"),
            run: { _, arguments in
                switch arguments.first {
                case "status":
                    let pane = mode == "switched" && read.withLock({ $0 }) ? "p2" : "p1"
                    let overlays = mode == "overlay" ? "[\"search\"]" : "[]"
                    return Data(
                        """
                        {"space":"s","tab":"tab","focused_pane":"\(pane)","overlays":\(overlays),"floats":{},"layout":"main"}
                        """.utf8)
                case "ls":
                    let machine = mode == "remote" ? "\"server\"" : "null"
                    return Data(
                        """
                        {"spaces":[{"id":"s","machine":\(machine),"active":true,"tabs":[{"id":"tab","active":true,"terminals":[{"pane":"p1","terminal":"t1"},{"pane":"p2","terminal":"t2"}]}]}]}
                        """.utf8)
                case "read":
                    #expect(arguments == ["read", "t1", "--lines", "0", "--json"])
                    read.withLock { $0 = true }
                    return mode == "timeout" ? nil : Data(#"{"complete":true,"how":"screen","text":"$ sample"}"#.utf8)
                default: Issue.record("Unexpected CLI invocation"); return nil
                }
            })
        let target = await reader.focusedTarget()
        if mode == "overlay" || mode == "remote" {
            #expect(target == nil)
            #expect(!read.withLock { $0 })
        } else {
            let bound = try #require(target)
            let screen = await reader.screen(of: bound)
            #expect(screen == (mode == "stable" ? "$ sample" : nil))
        }
    }

    @Test func slowCommandReturnsWithinTimeout() async {
        let start = ContinuousClock.now
        let data = await HerdrScreenReader.output(URL(filePath: "/bin/sleep"), ["10"], timeout: .milliseconds(40))
        #expect(data == nil)
        #expect(start.duration(to: .now) < .seconds(3))
    }
}
