#ifndef GAME_STATE_CHARACTER_H
#define GAME_STATE_CHARACTER_H

#include <filesystem>
#include <string_view>

#include <components/esm3/savedgame.hpp>

namespace MWState
{
    struct Slot
    {
        std::filesystem::path mPath;
        ESM::SavedGame mProfile;
        std::filesystem::file_time_type mTimeStamp;
    };

    std::string_view getFirstGameFile(const std::vector<std::string>& contentFiles);

    class Character
    {
    public:
        typedef std::vector<Slot>::const_reverse_iterator SlotIterator;

    private:
        std::filesystem::path mPath;
        std::vector<Slot> mSlots;

        void addSlot(const std::filesystem::path& path, const std::string& game);

        void addSlot(const ESM::SavedGame& profile);

        /// Add a slot for every save of \a game in the directory.
        void scan(const std::string& game);

    public:
        Character(const std::filesystem::path& saves, const std::string& game);

        /// Re-read the slots from the directory, e.g. after saves were changed by another program.
        ///
        /// \attention Invalidates all slot pointers and iterators of this character.
        void reload(const std::string& game);

        void cleanup();
        ///< Delete the directory we used, if it is empty

        const Slot* createSlot(const ESM::SavedGame& profile);
        ///< Create new slot.
        ///
        /// \attention The ownership of the slot is not transferred.

        /// \note Slot must belong to this character.
        ///
        /// \attention The \a slot pointer will be invalidated by this call.
        void deleteSlot(const Slot* slot);

        const Slot* updateSlot(const Slot* slot, const ESM::SavedGame& profile);
        /// \note Slot must belong to this character.
        ///
        /// \attention The \a slot pointer will be invalidated by this call.

        /// The slot saved to \a path, or null.
        const Slot* findSlot(const std::filesystem::path& path) const;

        /// Set the screenshot of a slot whose saved game was written after the slot was created.
        ///
        /// \note Slot must belong to this character.
        void setScreenshot(const Slot* slot, std::vector<char> screenshot);

        SlotIterator begin() const;
        ///<  Any call to createSlot and updateSlot can invalidate the returned iterator.

        SlotIterator end() const;

        const std::filesystem::path& getPath() const;

        const ESM::SavedGame& getSignature() const;
        ///< Return signature information for this character.
        ///
        /// \attention This function must not be called if there are no slots.

        friend bool operator<(const Character& left, const Character& right);
    };

    bool operator<(const Slot& left, const Slot& right);
    bool operator<(const Character& left, const Character& right);
}

#endif
