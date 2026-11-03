import XCTest
@testable import KookyKit

/// `SSHCommandDestination` reads the tab-naming destination out of a preexec
/// command line. Every case here is a spelling that appears in real shell
/// history; the failure mode is silent (tab keeps the old name), so the
/// negative cases matter as much as the positive ones.
final class SSHCommandDestinationTests: XCTestCase {
    func testBareDestination() {
        XCTAssertEqual(SSHCommandDestination.parse("ssh s-user@10.49.33.126"), "s-user@10.49.33.126")
        XCTAssertEqual(SSHCommandDestination.parse("ssh build-box"), "build-box")
    }

    func testAbsolutePathAndWhitespace() {
        XCTAssertEqual(SSHCommandDestination.parse("/usr/bin/ssh deploy@host"), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("  ssh   deploy@host  "), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("ssh\tdeploy@host"), "deploy@host")
    }

    func testOptionValuesAreSkipped() {
        XCTAssertEqual(SSHCommandDestination.parse("ssh -p 2222 deploy@host"), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("ssh -p2222 deploy@host"), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("ssh -v -A deploy@host"), "deploy@host")
        XCTAssertEqual(
            SSHCommandDestination.parse("ssh -o StrictHostKeyChecking=no deploy@host"),
            "deploy@host"
        )
        XCTAssertEqual(
            SSHCommandDestination.parse("ssh -oStrictHostKeyChecking=no deploy@host"),
            "deploy@host"
        )
        XCTAssertEqual(SSHCommandDestination.parse("ssh -i ~/.ssh/id_ed25519 deploy@host"), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("ssh -J bastion -p 2222 deploy@host"), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("ssh -64o Port=2222 deploy@host"), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("ssh -- deploy@host"), "deploy@host")
    }

    func testUserOptionComposesTheDestination() {
        XCTAssertEqual(SSHCommandDestination.parse("ssh -l deploy host"), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("ssh -ldeploy host"), "deploy@host")
        // An explicit `user@` already in the destination wins over `-l`.
        XCTAssertEqual(SSHCommandDestination.parse("ssh -l deploy root@host"), "root@host")
    }

    func testTrailingRemoteCommandIsIgnored() {
        XCTAssertEqual(SSHCommandDestination.parse("ssh deploy@host uptime"), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("ssh deploy@host -- tmux attach"), "deploy@host")
    }

    func testURIDestination() {
        XCTAssertEqual(SSHCommandDestination.parse("ssh ssh://deploy@host:2222/srv"), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("ssh ssh://build-box"), "build-box")
    }

    func testKookySSHIsTheSameGrammar() {
        XCTAssertEqual(SSHCommandDestination.parse("kooky-ssh deploy@host"), "deploy@host")
    }

    func testQuotedDestination() {
        XCTAssertEqual(SSHCommandDestination.parse("ssh \"deploy@host\""), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("ssh 'deploy@host'"), "deploy@host")
    }

    func testDispatchPrefixesAreStripped() {
        XCTAssertEqual(SSHCommandDestination.parse("command ssh deploy@host"), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("FOO=1 BAR=2 ssh deploy@host"), "deploy@host")
        XCTAssertEqual(SSHCommandDestination.parse("nohup ssh deploy@host"), "deploy@host")
    }

    func testNonSSHCommands() {
        XCTAssertNil(SSHCommandDestination.parse(""))
        XCTAssertNil(SSHCommandDestination.parse("echo ssh deploy@host"))
        XCTAssertNil(SSHCommandDestination.parse("ssh-keygen -t ed25519"))
        XCTAssertNil(SSHCommandDestination.parse("sshd"))
        XCTAssertNil(SSHCommandDestination.parse("vim notes.md"))
    }

    func testSSHWithoutADestination() {
        XCTAssertNil(SSHCommandDestination.parse("ssh"))
        XCTAssertNil(SSHCommandDestination.parse("ssh -V"))
        XCTAssertNil(SSHCommandDestination.parse("ssh -p 2222"))
        XCTAssertNil(SSHCommandDestination.parse("ssh -l deploy"))
    }
}
