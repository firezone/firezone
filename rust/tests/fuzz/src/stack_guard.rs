/// Replaces the per-process random stack protector canary with a constant.
///
/// The plugin instruments `select`s, and LLVM speculates some of them (such as
/// derived `Ord` on enums) on uninitialized stack slots. Canaries left in those
/// slots by C frames would otherwise make the coverage differ between processes.
pub fn fix() {
    // SAFETY: No live frame checks the canary: glibc's frames below `main` never return.
    unsafe { std::arch::asm!("mov qword ptr fs:0x28, {}", in(reg) 0x0123_4567_89ab_cd00_u64) };
}
