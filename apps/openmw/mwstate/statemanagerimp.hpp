#ifndef GAME_STATE_STATEMANAGER_H
#define GAME_STATE_STATEMANAGER_H

#include <atomic>
#include <chrono>
#include <filesystem>
#include <future>
#include <map>
#include <optional>
#include <utility>
#include <vector>

#include <osg/ref_ptr>

#include "../mwbase/statemanager.hpp"

#include "charactermanager.hpp"

namespace osg
{
    class Image;
}

#ifdef OPENMW_USE_SAVESPACE
struct savespace_client;
struct savespace_sync_result;
#endif

namespace MWState
{
    class StateManager : public MWBase::StateManager
    {
    private:
        struct NewGameRequest
        {
            bool mBypass;
        };

        bool mQuitRequest;
        bool mAskLoadRecent;
        std::optional<NewGameRequest> mNewGameRequest;
        std::optional<std::pair<const Character*, std::filesystem::path>> mLoadRequest;
        State mState;
        CharacterManager mCharacterManager;
        double mTimePlayed;
        std::filesystem::path mLastSavegame;

        /// A saved game whose state is serialized, waiting for its screenshot and being written in the background.
        struct PendingSave
        {
            std::string mDescription;
            Character* mCharacter;
            std::filesystem::path mPath;
            std::chrono::steady_clock::time_point mStart;
            std::shared_future<osg::ref_ptr<osg::Image>> mScreenshot;
            // The encoded screenshot, once the file is written
            std::future<std::vector<char>> mResult;
        };
        std::optional<PendingSave> mPendingSave;

        /// A window shows the saved games and holds pointers to them (see setSaveListInUse).
        bool mSaveListInUse = false;

#ifdef OPENMW_USE_SAVESPACE
        /// Cloud saves (SaveSpace, see docs/savespace.md). Syncs the saves directory in the background.
        savespace_client* mSaveSpace = nullptr;
        /// Set from SaveSpace's thread when saves on disk changed; the character list is rescanned in update().
        std::atomic<bool> mSaveSpaceChanged{ false };
        /// Saves changed on two devices at once since the player was last told.
        std::atomic<unsigned> mSaveSpaceConflicts{ 0 };

        void startSaveSpace(const std::filesystem::path& saves);

        static void onSaveSpaceEvent(
            void* userData, const char* gameId, int status, const savespace_sync_result* result, const char* message);

        /// Rescan the saves if SaveSpace changed them and nothing holds pointers into the character list.
        void applySaveSpaceChanges();
#endif

        /// Let SaveSpace upload or delete saves after the saves directory changed.
        void notifySavesChanged();

        /// Wait for the pending save, if any, to be written. With renderFrames, frames are rendered meanwhile if its
        /// screenshot has yet to arrive, and failures are reported to the player.
        void finishPendingSave(bool renderFrames);

        void cleanup(bool force = false);

        void printSavegameFormatError(const std::string& exceptionText, const std::string& messageBoxText);

        bool confirmLoading(const std::vector<std::string_view>& missingFiles) const;

        std::map<int, int> buildContentFileIndexMap(const ESM::ESMReader& reader) const;

    public:
        StateManager(const std::filesystem::path& saves, const std::vector<std::string>& contentFiles);

        ~StateManager() override;

        void requestQuit() override;

        bool hasQuitRequest() const override;

        void askLoadRecent() override;

        void requestNewGame(bool bypass) override { mNewGameRequest = NewGameRequest{ .mBypass = bypass }; }

        void requestLoad(const Character* character, const std::filesystem::path& filepath) override
        {
            mLoadRequest.emplace(character, filepath);
        }

        State getState() const override;

        void newGame(bool bypass = false) override;
        ///< Start a new game.
        ///
        /// \param bypass Skip new game mechanics.

        void endGame();

        void resumeGame() override;

        void deleteGame(const MWState::Character* character, const MWState::Slot* slot) override;
        ///< Delete a saved game slot from this character. If all save slots are deleted, the character will be deleted
        ///< too.

        void saveGame(std::string_view description, const Slot* slot = nullptr) override;
        ///< Write a saved game to \a slot or create a new slot if \a slot == 0.
        ///
        /// \note Slot must belong to the current character.

        /// Saves a file, using supplied filename, overwritting if needed
        /** This is mostly used for quicksaving and autosaving, for they use the same name over and over again
            \param name Name of save, defaults to "Quicksave"**/
        void quickSave(std::string name = "Quicksave") override;

        /// Loads the last saved file
        /** Used for quickload **/
        void quickLoad() override;

        void loadGame(const std::filesystem::path& filepath) override;
        ///< Load a saved game directly from the given file path. This will search the CharacterManager
        /// for a Character containing this save file, and set this Character current if one was found.
        /// Otherwise, a new Character will be created.

        void loadGame(const Character* character, const std::filesystem::path& filepath) override;
        ///< Load a saved game file belonging to the given character.

        Character* getCurrentCharacter() override;
        ///< @note May return null.

        CharacterIterator characterBegin() override;
        ///< Any call to SaveGame and getCurrentCharacter can invalidate the returned
        /// iterator.

        CharacterIterator characterEnd() override;

        void setSaveListInUse(bool inUse) override { mSaveListInUse = inUse; }

        void update(float duration);
    };
}

#endif
