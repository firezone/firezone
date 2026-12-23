//! A fast, randomly seeded [`BuildHasher`] for hash maps whose keys may be remotely influenced.

use std::{hash::BuildHasher, sync::LazyLock};

use foldhash::{
    SharedSeed,
    fast::{FoldHasher, SeedableRandomState},
};

/// Mixed into every input; it must be secret, otherwise inputs can be chosen to collide regardless of the per-hasher seed.
static SHARED_SEED: LazyLock<SharedSeed> = LazyLock::new(|| SharedSeed::from_u64(seed()));

/// Builds `foldhash` hashers whose per-hasher and shared seeds are drawn from `std`'s [`RandomState`](std::hash::RandomState).
///
/// The fuzzer builds with `--cfg deterministic_hash`, which fixes both seeds instead.
/// Iteration order then depends only on a map's contents, not on how many hashers the process built before.
#[derive(Clone, Debug)]
pub struct FastRandomState(SeedableRandomState);

impl Default for FastRandomState {
    fn default() -> Self {
        Self(SeedableRandomState::with_seed(
            seed(),
            LazyLock::force(&SHARED_SEED),
        ))
    }
}

#[cfg(not(deterministic_hash))]
fn seed() -> u64 {
    std::hash::RandomState::new().hash_one(())
}

#[cfg(deterministic_hash)]
fn seed() -> u64 {
    0
}

impl BuildHasher for FastRandomState {
    type Hasher = FoldHasher<'static>;

    #[inline]
    fn build_hasher(&self) -> Self::Hasher {
        self.0.build_hasher()
    }
}
