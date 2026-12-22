//
//  CopyArbiterTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

#if os(macOS)
  import Foundation
  import Testing

  @testable import FirezoneKit

  @Suite("Which copy of the app runs")
  struct CopyArbiterTests {
    @Test("the launchd copy takes over from the copy the user opened")
    func launchdCopyTakesOver() {
      let opened = Copy(pid: 10, expectsLaunchdCopy: true)
      let launchd = Copy(pid: 11, isLaunchdCopy: true)

      #expect(opened.decide(others: [], at: 0) == .wait)
      #expect(opened.decide(others: [11], at: 1) == .wait)
      #expect(launchd.decide(others: [10], at: 1) == .wait)
      #expect(opened.decide(others: [11], at: 2) == .yield)
      #expect(launchd.decide(others: [], at: 2) == .run)
    }

    @Test("a copy runs at once if launchd won't start one, and yields to a late one")
    func runsWithoutLaunchd() {
      let opened = Copy(pid: 10)

      #expect(opened.decide(others: [], at: 0) == .run)
      #expect(opened.decide(others: [11], at: 60) == .wait)
      #expect(opened.decide(others: [11], at: 61) == .yield)
    }

    @Test("a copy stops waiting for a launchd copy that never comes")
    func stopsWaitingForLaunchd() {
      let opened = Copy(pid: 10, expectsLaunchdCopy: true)

      #expect(opened.decide(others: [], at: 2) == .wait)
      #expect(opened.decide(others: [], at: 3) == .run)
    }

    @Test("exactly one of two copies the user opened is left")
    func oneOfTwoOpenedCopiesIsLeft() {
      let first = Copy(pid: 10)
      let second = Copy(pid: 11)
      _ = first.decide(others: [11], at: 0)
      _ = second.decide(others: [10], at: 0)

      #expect(first.decide(others: [11], at: 1) == .yield)
      #expect(second.decide(others: [10], at: 1) == .wait)
      #expect(second.decide(others: [], at: 1.5) == .run)
    }

    @Test("next to a copy that never exits, no other runs")
    func neverRunsNextToAnotherCopy() {
      let opened = Copy(pid: 10)
      let launchd = Copy(pid: 11, isLaunchdCopy: true)
      _ = opened.decide(others: [5], at: 0)

      #expect(opened.decide(others: [5], at: 2) == .yield)
      #expect(launchd.decide(others: [5], at: 3600) == .wait)
    }

    @Test("an outdated copy makes way for the version on disk if something will run it")
    func outdatedCopyIsReplaced() {
      let opened = Copy(pid: 10)
      let launchd = Copy(pid: 11, isLaunchdCopy: true)

      #expect(launchd.decide(others: [], at: 0, isOutdated: true) == .replace)
      #expect(opened.decide(others: [], at: 0, isOutdated: true) == .run)
      #expect(opened.decide(others: [12], at: 1, isOutdated: true) == .replace)
    }

    @Test("a copy the user opened asks them to quit one of an older release")
    func asksToQuitOlderCopy() {
      let opened = Copy(pid: 10, expectsLaunchdCopy: true)

      #expect(opened.decide(others: [5], at: 0, hasOlder: true) == .wait)
      #expect(opened.decide(others: [5], at: 6, hasOlder: true) == .askToQuitOlder)
      #expect(opened.decide(others: [], at: 7) == .wait)
      #expect(opened.decide(others: [], at: 10) == .run)
    }

    private final class Copy {
      private let launchedAt = ContinuousClock.now
      private var arbiter: CopyArbiter

      init(pid: pid_t, isLaunchdCopy: Bool = false, expectsLaunchdCopy: Bool = false) {
        arbiter = CopyArbiter(
          isLaunchdCopy: isLaunchdCopy, pid: pid, expectsLaunchdCopy: expectsLaunchdCopy,
          now: launchedAt)
      }

      func decide(
        others: Set<pid_t>, at seconds: Double, hasOlder: Bool = false, isOutdated: Bool = false
      ) -> CopyArbiter.Decision {
        arbiter.decide(
          others: others, hasOlder: hasOlder, isOutdated: isOutdated,
          now: launchedAt + .seconds(seconds))
      }
    }
  }
#endif
