use core::fmt;
use fast_random_state::FastRandomState;
use jiff::{SignedDuration, Timestamp};
use std::{
    collections::{BTreeMap, HashMap, VecDeque, btree_map},
    hash::Hash,
    mem,
};

/// Sentinel TTL used by callers that don't have an explicit expiry. Picked
/// large enough to behave like "never" within any realistic session
/// lifetime, small enough that `Timestamp + SignedDuration` doesn't overflow.
pub const NEVER_EXPIRES_TTL: SignedDuration = SignedDuration::from_secs(60 * 60 * 24 * 365 * 100);

/// A map that automatically removes entries after a given expiration time.
#[derive(Debug)]
pub struct ExpiringMap<K, V> {
    inner: HashMap<K, Entry<V>, FastRandomState>,
    expiration: BTreeMap<Timestamp, Vec<K>>,

    events: VecDeque<Event<K, V>>,
}

impl<K, V> Default for ExpiringMap<K, V> {
    fn default() -> Self {
        Self {
            inner: HashMap::default(),
            expiration: BTreeMap::default(),
            events: VecDeque::default(),
        }
    }
}

impl<K, V> ExpiringMap<K, V>
where
    K: Eq + Hash + Clone + fmt::Debug,
    V: fmt::Debug,
{
    pub fn insert(
        &mut self,
        key: K,
        value: V,
        now: Timestamp,
        ttl: SignedDuration,
    ) -> Option<(V, Timestamp, Timestamp)> {
        let expiration = now + ttl;
        let entry = Entry {
            value,
            inserted_at: now,
            expires_at: expiration,
        };
        let old_entry = self.inner.insert(key.clone(), entry);

        // Remove the key from its previous expiration bucket to prevent
        // `handle_timeout` from evicting the renewed entry early.
        if let Some(ref old) = old_entry {
            remove_from_expiration_bucket(&mut self.expiration, &key, old.expires_at);
        }

        self.expiration.entry(expiration).or_default().push(key);

        old_entry.map(|e| (e.value, e.inserted_at, e.expires_at))
    }

    pub fn get(&self, key: &K) -> Option<&Entry<V>> {
        self.inner.get(key)
    }

    /// Mutable access to the value alone — never the expiry. Mutating the
    /// value can't perturb the expiration index, so callers don't have to
    /// re-bucket anything.
    pub fn get_mut(&mut self, key: &K) -> Option<&mut V> {
        self.inner.get_mut(key).map(|e| &mut e.value)
    }

    pub fn contains_key(&self, key: &K) -> bool {
        self.inner.contains_key(key)
    }

    pub fn iter(&self) -> impl Iterator<Item = (&K, &V)> {
        self.inner.iter().map(|(k, e)| (k, &e.value))
    }

    pub fn values(&self) -> impl Iterator<Item = &V> {
        self.inner.values().map(|e| &e.value)
    }

    /// Set the expiration of an existing entry to `expires_at`. Returns
    /// `true` if the entry exists.
    ///
    /// An `expires_at` in the past evicts the entry on the next
    /// `handle_timeout` call.
    pub fn update_expiry_at(&mut self, key: &K, expires_at: Timestamp, now: Timestamp) -> bool {
        self.update_expiry(key, now, expires_at.duration_since(now))
    }

    /// Push back (or move forward) the expiration of an existing entry to
    /// `now + ttl`, re-bucketing it in the expiration index. Returns `true`
    /// if the entry exists.
    pub fn update_expiry(&mut self, key: &K, now: Timestamp, ttl: SignedDuration) -> bool {
        let new_expiration = now + ttl;
        let Some(entry) = self.inner.get_mut(key) else {
            return false;
        };

        let old_expiration = entry.expires_at;
        entry.expires_at = new_expiration;

        remove_from_expiration_bucket(&mut self.expiration, key, old_expiration);
        self.expiration
            .entry(new_expiration)
            .or_default()
            .push(key.clone());

        true
    }

    pub fn remove(&mut self, key: &K) -> Option<Entry<V>> {
        let entry = self.inner.remove(key)?;
        remove_from_expiration_bucket(&mut self.expiration, key, entry.expires_at);
        Some(entry)
    }

    /// Removes and returns all entries for which `predicate` returns `true`.
    ///
    /// Removed entries do NOT produce [`Event::EntryExpired`].
    pub fn extract_if<F>(&mut self, mut predicate: F) -> impl Iterator<Item = (K, V)>
    where
        F: FnMut(&K, &V) -> bool,
    {
        let expiration = &mut self.expiration;
        self.inner
            .extract_if(move |k, entry| predicate(k, &entry.value))
            .map(move |(key, entry)| {
                remove_from_expiration_bucket(expiration, &key, entry.expires_at);
                (key, entry.value)
            })
    }

    pub fn poll_timeout(&self) -> Option<Timestamp> {
        self.expiration.keys().next().cloned()
    }

    pub fn clear(&mut self) {
        self.inner.clear();
        self.expiration.clear();
        self.events.clear();
    }

    pub fn is_empty(&self) -> bool {
        self.inner.is_empty()
    }

    pub fn handle_timeout(&mut self, now: Timestamp) {
        let mut not_yet_expired = self.expiration.split_off(&now);
        let now_entry = not_yet_expired.remove(&now);

        for key in mem::replace(&mut self.expiration, not_yet_expired)
            .into_values()
            .chain(now_entry)
            .flatten()
        {
            let Some(entry) = self.inner.remove(&key) else {
                continue;
            };

            self.events.push_back(Event::EntryExpired {
                key,
                value: entry.value,
            });
        }
    }

    pub fn poll_event(&mut self) -> Option<Event<K, V>> {
        self.events.pop_front()
    }
}

fn remove_from_expiration_bucket<K: Eq>(
    expiration: &mut BTreeMap<Timestamp, Vec<K>>,
    key: &K,
    expires_at: Timestamp,
) {
    if let btree_map::Entry::Occupied(mut bucket) = expiration.entry(expires_at) {
        let keys = bucket.get_mut();
        if let Some(pos) = keys.iter().position(|k| k == key) {
            keys.swap_remove(pos);
        }
        if bucket.get().is_empty() {
            bucket.remove();
        }
    }
}

#[derive(Debug, PartialEq, Clone)]
pub struct Entry<V> {
    pub value: V,
    pub inserted_at: Timestamp,
    pub expires_at: Timestamp,
}

#[derive(Debug)]
pub enum Event<K, V> {
    EntryExpired { key: K, value: V },
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn poll_timeout_returns_next_expiration() {
        let mut map = ExpiringMap::default();

        map.insert(
            "key1",
            "value1",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "key2",
            "value2",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(2),
        );

        assert_eq!(
            map.poll_timeout(),
            Some(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(1))
        );
    }

    #[test]
    fn handle_timeout_removes_expired_entries() {
        let mut map = ExpiringMap::default();

        map.insert(
            "key1",
            "value1",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "key2",
            "value2",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(2),
        );

        map.handle_timeout(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(1));

        assert_eq!(map.get(&"key1"), None);
        assert_eq!(map.get(&"key2").unwrap().value, "value2");
    }

    #[test]
    fn removing_item_updates_expiration() {
        let mut map = ExpiringMap::default();

        map.insert(
            "key1",
            "value1",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "key2",
            "value2",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(2),
        );

        map.remove(&"key1");

        assert_eq!(
            map.poll_timeout(),
            Some(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(2))
        );
    }

    #[test]
    fn expiring_all_items_empties_map() {
        let mut map = ExpiringMap::default();

        map.insert(
            "key1",
            "value1",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "key2",
            "value2",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "key3",
            "value3",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "key4",
            "value4",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "key5",
            "value5",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );

        while let Some(timeout) = map.poll_timeout() {
            map.handle_timeout(timeout);
        }

        assert!(map.is_empty())
    }

    #[test]
    fn can_handle_multiple_items_at_same_timestamp() {
        let mut map = ExpiringMap::default();

        map.insert(
            "key1",
            "value1",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "key2",
            "value2",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "key3",
            "value3",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );

        map.handle_timeout(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(1));

        assert!(map.is_empty())
    }

    #[test]
    fn reinsert_with_new_ttl_does_not_evict_early() {
        let mut map = ExpiringMap::default();

        map.insert(
            "key",
            "v1",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        // Re-insert the same key with a longer TTL.
        map.insert(
            "key",
            "v2",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(3),
        );

        // When the original expiration fires, the entry must survive.
        map.handle_timeout(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(1));
        assert_eq!(
            map.get(&"key").unwrap().value,
            "v2",
            "re-inserted key must not be evicted by the old expiration bucket"
        );

        // It should expire at the new TTL.
        map.handle_timeout(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(3));
        assert!(map.get(&"key").is_none());
    }

    #[test]
    fn reinsert_with_shorter_ttl_expires_at_new_time() {
        let mut map = ExpiringMap::default();

        map.insert(
            "key",
            "v1",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(5),
        );
        map.insert(
            "key",
            "v2",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );

        map.handle_timeout(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(1));
        assert!(
            map.get(&"key").is_none(),
            "entry must expire at the shorter TTL"
        );

        // The old 5s bucket must be gone too.
        assert_eq!(map.poll_timeout(), None);
    }

    #[test]
    fn reinsert_with_same_ttl_does_not_duplicate_expiration_entry() {
        let mut map = ExpiringMap::default();

        map.insert(
            "key",
            "v1",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "key",
            "v2",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );

        map.handle_timeout(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(1));
        assert!(map.get(&"key").is_none());
        assert_eq!(
            map.poll_timeout(),
            None,
            "no stale expiration buckets should remain"
        );
    }

    #[test]
    fn extract_if_removing_everything_leaves_empty_map() {
        let mut map = ExpiringMap::default();

        map.insert("a", 1, Timestamp::UNIX_EPOCH, SignedDuration::from_secs(1));
        map.insert("b", 2, Timestamp::UNIX_EPOCH, SignedDuration::from_secs(2));

        let removed = map.extract_if(|_, _| true).count();

        assert_eq!(removed, 2);
        assert!(map.is_empty());
        assert_eq!(map.poll_timeout(), None, "expiration index must be empty");
    }

    #[test]
    fn extract_if_removing_nothing_preserves_all_entries() {
        let mut map = ExpiringMap::default();

        map.insert("a", 1, Timestamp::UNIX_EPOCH, SignedDuration::from_secs(1));
        map.insert("b", 2, Timestamp::UNIX_EPOCH, SignedDuration::from_secs(2));

        let removed = map.extract_if(|_, _| false).count();

        assert_eq!(removed, 0);
        assert_eq!(map.get(&"a").unwrap().value, 1);
        assert_eq!(map.get(&"b").unwrap().value, 2);
        assert_eq!(
            map.poll_timeout(),
            Some(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(1))
        );
    }

    #[test]
    fn extract_if_multiple_entries_in_same_expiration_bucket() {
        let mut map = ExpiringMap::default();

        map.insert(
            "keep",
            1,
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "drop1",
            2,
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "drop2",
            3,
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );

        let removed = map.extract_if(|k, _| *k != "keep").count();

        assert_eq!(removed, 2);
        assert_eq!(map.get(&"keep").unwrap().value, 1);
        assert_eq!(map.get(&"drop1"), None);
        assert_eq!(map.get(&"drop2"), None);

        // The bucket should still exist for "keep".
        assert_eq!(
            map.poll_timeout(),
            Some(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(1))
        );
    }

    #[test]
    fn extract_if_drops_matching_entries_and_updates_expiration_index() {
        let mut map = ExpiringMap::default();

        map.insert(
            "keep",
            "value1",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(1),
        );
        map.insert(
            "drop",
            "value2",
            Timestamp::UNIX_EPOCH,
            SignedDuration::from_secs(2),
        );

        let removed = map.extract_if(|k, _| *k == "drop").collect::<Vec<_>>();

        assert_eq!(removed, vec![("drop", "value2")]);
        assert_eq!(map.get(&"keep").unwrap().value, "value1");
        assert_eq!(map.get(&"drop"), None);
        assert_eq!(
            map.poll_timeout(),
            Some(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(1)),
            "expiration index must drop the removed entry"
        );
    }

    #[test]
    fn update_expiry_pushes_entry_into_new_bucket() {
        let mut map = ExpiringMap::default();
        map.insert("k", 1, Timestamp::UNIX_EPOCH, SignedDuration::from_secs(1));

        let updated = map.update_expiry(&"k", Timestamp::UNIX_EPOCH, SignedDuration::from_secs(10));
        assert!(updated);
        assert_eq!(
            map.get(&"k").unwrap().expires_at,
            Timestamp::UNIX_EPOCH + SignedDuration::from_secs(10)
        );

        // Original 1s expiry no longer evicts the entry.
        map.handle_timeout(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(1));
        assert!(map.contains_key(&"k"));

        // It expires at the new bucket.
        map.handle_timeout(Timestamp::UNIX_EPOCH + SignedDuration::from_secs(10));
        assert!(!map.contains_key(&"k"));
    }

    #[test]
    fn update_expiry_returns_false_for_unknown_key() {
        let mut map = ExpiringMap::<&'static str, ()>::default();
        let updated =
            map.update_expiry(&"nope", Timestamp::UNIX_EPOCH, SignedDuration::from_secs(1));
        assert!(!updated);
    }

    #[test]
    fn clear_resets_expiration_index() {
        let mut map = ExpiringMap::default();

        map.insert("a", 1, Timestamp::UNIX_EPOCH, SignedDuration::from_secs(1));
        map.insert("b", 2, Timestamp::UNIX_EPOCH, SignedDuration::from_secs(2));

        map.clear();

        assert!(map.is_empty());
        assert_eq!(map.poll_timeout(), None, "expiration index must be cleared");
    }
}
