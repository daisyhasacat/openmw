#include "stringrefid.hpp"
#include "serializerefid.hpp"

#include <charconv>
#include <mutex>
#include <ostream>
#include <shared_mutex>
#include <system_error>
#include <unordered_set>

#include "components/misc/strings/algorithm.hpp"
#include "components/misc/utf8stream.hpp"

namespace ESM
{
    namespace
    {
        using StringsSet = std::unordered_set<std::string, Misc::StringUtils::CiHash, Misc::StringUtils::CiEqual>;

        const std::string emptyString;

        // Nearly every lookup finds an existing id, and loading threads look ids up concurrently, so lookups share
        // the lock and only insertions take it exclusively. Elements of the set keep their address when it grows.
        struct RefIds
        {
            std::shared_mutex mMutex;
            StringsSet mStrings;
        };

        RefIds& getRefIds()
        {
            static RefIds refIds;
            return refIds;
        }

        const std::string* findString(std::string_view id)
        {
            RefIds& refIds = getRefIds();
            const std::shared_lock lock(refIds.mMutex);
            const auto it = refIds.mStrings.find(id);
            return it == refIds.mStrings.end() ? nullptr : &*it;
        }

        Misc::NotNullPtr<const std::string> getOrInsertString(std::string_view id)
        {
            if (const std::string* existing = findString(id))
                return existing;
            RefIds& refIds = getRefIds();
            const std::unique_lock lock(refIds.mMutex);
            return &*refIds.mStrings.emplace(id).first;
        }

        void addHex(unsigned char value, std::string& result)
        {
            const std::size_t size = 2 + getHexIntegralSize(value);
            const std::size_t shift = result.size();
            result.resize(shift + size);
            result[shift] = '\\';
            result[shift + 1] = 'x';
            const auto [end, ec] = std::to_chars(result.data() + shift + 2, result.data() + result.size(), value, 16);
            if (ec != std::errc())
                throw std::system_error(std::make_error_code(ec));
        }
    }

    StringRefId::StringRefId()
        : mValue(&emptyString)
    {
    }

    StringRefId::StringRefId(std::string_view value)
        : mValue(getOrInsertString(value))
    {
    }

    bool StringRefId::operator==(std::string_view rhs) const noexcept
    {
        return Misc::StringUtils::ciEqual(*mValue, rhs);
    }

    bool StringRefId::operator<(StringRefId rhs) const noexcept
    {
        return Misc::StringUtils::ciLess(*mValue, *rhs.mValue);
    }

    bool operator<(StringRefId lhs, std::string_view rhs) noexcept
    {
        return Misc::StringUtils::ciLess(*lhs.mValue, rhs);
    }

    bool operator<(std::string_view lhs, StringRefId rhs) noexcept
    {
        return Misc::StringUtils::ciLess(lhs, *rhs.mValue);
    }

    std::ostream& operator<<(std::ostream& stream, StringRefId value)
    {
        return stream << value.toDebugString();
    }

    std::string StringRefId::toDebugString() const
    {
        std::string result;
        result.reserve(2 + mValue->size());
        result.push_back('"');
        const unsigned char* ptr = reinterpret_cast<const unsigned char*>(mValue->data());
        const unsigned char* const end = reinterpret_cast<const unsigned char*>(mValue->data() + mValue->size());
        while (ptr != end)
        {
            if (Utf8Stream::isAscii(*ptr))
            {
                if (std::isprint(*ptr) && *ptr != '\t' && *ptr != '\n' && *ptr != '\r')
                    result.push_back(*ptr);
                else
                    addHex(*ptr, result);
                ++ptr;
                continue;
            }
            const auto [octets, first] = Utf8Stream::getOctetCount(*ptr);
            const auto [chr, next] = Utf8Stream::decode(ptr + 1, end, first, octets);
            if (chr == Utf8Stream::sBadChar())
            {
                while (ptr != std::min(end, ptr + octets))
                {
                    addHex(*ptr, result);
                    ++ptr;
                }
                continue;
            }
            result.append(ptr, next);
            ptr = next;
        }
        result.push_back('"');
        return result;
    }

    bool StringRefId::startsWith(std::string_view prefix) const
    {
        return Misc::StringUtils::ciStartsWith(*mValue, prefix);
    }

    bool StringRefId::endsWith(std::string_view suffix) const
    {
        return Misc::StringUtils::ciEndsWith(*mValue, suffix);
    }

    bool StringRefId::contains(std::string_view subString) const
    {
        return Misc::StringUtils::ciFind(*mValue, subString) != std::string_view::npos;
    }

    std::optional<StringRefId> StringRefId::deserializeExisting(std::string_view value)
    {
        const std::string* existing = findString(value);
        if (existing == nullptr)
            return {};
        StringRefId id;
        id.mValue = existing;
        return id;
    }

    std::size_t StringRefId::totalCount()
    {
        RefIds& refIds = getRefIds();
        const std::shared_lock lock(refIds.mMutex);
        return refIds.mStrings.size();
    }
}
