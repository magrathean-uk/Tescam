import Foundation
import Testing
@testable import Tescam

/// The cancel flag shared between threads (#28).
struct AtomicFlagTests {
  @Test func atomicFlagSurvivesConcurrentWritersAndReaders() async {
    let flag = AtomicFlag()
    #expect(!flag.value)
    await withTaskGroup(of: Void.self) { group in
      for i in 0..<8 {
        group.addTask {
          for _ in 0..<2_000 { if i == 0 { flag.value = true } else { _ = flag.value } }
        }
      }
    }
    #expect(flag.value)
    flag.value = false
    #expect(!flag.value)
  }
}
