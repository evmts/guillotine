//! Bounded map from a G2 point's exact 128-byte EIP-197 encoding to its
//! precomputed Miller-loop lines. The full encoding is the key, so a hit can
//! never stand in for a different point. Only points that already passed curve
//! and subgroup validation are inserted, so a hit also proves validity.

use std::collections::HashMap;
use std::hash::{BuildHasher, RandomState};
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, PoisonError, RwLock};

pub type Key = [u8; 128];

struct Entry<T> {
    lines: Arc<T>,
    used: AtomicU64,
}

/// `T` is the engine's prepared-lines type.
pub struct Cache<T> {
    capacity: usize,
    clock: AtomicU64,
    map: RwLock<HashMap<Key, Entry<T>>>,
    /// Hashes of points seen once. A point is prepared on its second sighting,
    /// so one-shot points (a proof's own B) never displace verifier keys.
    /// A hash collision only prepares a point early; it cannot change a result.
    seen: Vec<AtomicU64>,
    hasher: RandomState,
    pub hits: AtomicU64,
    pub misses: AtomicU64,
}

impl<T> Cache<T> {
    pub fn new(capacity: usize) -> Self {
        Cache {
            capacity,
            clock: AtomicU64::new(1),
            map: RwLock::new(HashMap::with_capacity(capacity)),
            seen: (0..1024).map(|_| AtomicU64::new(0)).collect(),
            hasher: RandomState::new(),
            hits: AtomicU64::new(0),
            misses: AtomicU64::new(0),
        }
    }

    pub fn get(&self, key: &Key) -> Option<Arc<T>> {
        let map = self.map.read().unwrap_or_else(PoisonError::into_inner);
        let Some(entry) = map.get(key) else {
            self.misses.fetch_add(1, Relaxed);
            return None;
        };
        entry.used.store(self.clock.fetch_add(1, Relaxed), Relaxed);
        self.hits.fetch_add(1, Relaxed);
        Some(entry.lines.clone())
    }

    /// Records a sighting of a validated point. True from the second one on.
    pub fn recurring(&self, key: &Key) -> bool {
        if self.capacity == 0 {
            return false;
        }
        let hash = self.hasher.hash_one(key) | 1;
        self.seen[(hash >> 32) as usize % self.seen.len()].swap(hash, Relaxed) == hash
    }

    /// Inserts lines for a point the caller has validated, evicting the least
    /// recently used entry when full.
    pub fn insert(&self, key: &Key, lines: Arc<T>) {
        let mut map = self.map.write().unwrap_or_else(PoisonError::into_inner);
        if map.len() >= self.capacity && !map.contains_key(key) {
            let oldest = map
                .iter()
                .min_by_key(|(_, e)| e.used.load(Relaxed))
                .map(|(k, _)| *k);
            if let Some(old) = oldest {
                map.remove(&old);
            }
        }
        let used = AtomicU64::new(self.clock.fetch_add(1, Relaxed));
        map.insert(*key, Entry { lines, used });
    }

    pub fn len(&self) -> usize {
        self.map
            .read()
            .unwrap_or_else(PoisonError::into_inner)
            .len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }
}
