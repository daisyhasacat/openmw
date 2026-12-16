#ifndef OPENMW_COMPONENTS_METAL_INCREMENTALSWEEP_H
#define OPENMW_COMPONENTS_METAL_INCREMENTALSWEEP_H

#include <cstddef>
#include <unordered_map>
#include <utility>
#include <vector>

namespace Metal
{
    /// Removes the expired entries of a slice of an unordered map's buckets, so that a cache can be swept over
    /// several frames instead of all at once: a full sweep of a large cache, and releasing everything it found, can
    /// take tens of milliseconds. `cursor` is the next bucket to look at; a full pass takes `frames` calls.
    /// `erased` is called with each expired value before it is removed.
    template <class Key, class Value, class Hash, class Equal, class Allocator, class Expired, class Erased>
    void sweepBuckets(std::unordered_map<Key, Value, Hash, Equal, Allocator>& map, std::size_t& cursor,
        std::size_t frames, Expired&& expired, std::vector<Key>& scratch, Erased&& erased)
    {
        const std::size_t count = map.bucket_count();
        if (count == 0 || map.empty())
            return;
        // Rehashing changes the bucket count; the sweep then continues from the same relative place.
        cursor %= count;
        const std::size_t buckets = (count + frames - 1) / frames;
        scratch.clear();
        for (std::size_t i = 0; i < buckets; ++i)
        {
            const std::size_t bucket = (cursor + i) % count;
            for (auto it = map.begin(bucket); it != map.end(bucket); ++it)
                if (expired(*it))
                {
                    erased(it->second);
                    scratch.push_back(it->first);
                }
        }
        cursor = (cursor + buckets) % count;
        for (const Key& key : scratch)
            map.erase(key);
    }

    template <class Key, class Value, class Hash, class Equal, class Allocator, class Expired>
    void sweepBuckets(std::unordered_map<Key, Value, Hash, Equal, Allocator>& map, std::size_t& cursor,
        std::size_t frames, Expired&& expired, std::vector<Key>& scratch)
    {
        sweepBuckets(map, cursor, frames, std::forward<Expired>(expired), scratch, [](const Value&) {});
    }
}

#endif
