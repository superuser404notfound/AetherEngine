import Foundation

/// CPU time of the calling thread, in seconds. A linear-time check reads this instead of the wall clock,
/// which on a busy machine also counts the time other processes ran.
func threadCPUSeconds() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000_000
}
