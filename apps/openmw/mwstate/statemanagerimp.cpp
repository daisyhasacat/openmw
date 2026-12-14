#include "statemanagerimp.hpp"

#include <filesystem>
#include <format>
#include <fstream>
#include <sstream>

#include <SDL_clipboard.h>

#include <components/debug/debuglog.hpp>

#include <components/esm3/actoridconverter.hpp>
#include <components/esm3/esmreader.hpp>
#include <components/esm3/esmwriter.hpp>
#include <components/esm3/loadcell.hpp>
#include <components/esm3/loadclas.hpp>

#include <components/l10n/manager.hpp>

#include <components/loadinglistener/loadinglistener.hpp>

#include <components/files/conversion.hpp>
#include <components/misc/algorithm.hpp>
#include <components/settings/values.hpp>

#include "../mwbase/dialoguemanager.hpp"
#include "../mwbase/environment.hpp"
#include "../mwbase/inputmanager.hpp"
#include "../mwbase/journal.hpp"
#include "../mwbase/luamanager.hpp"
#include "../mwbase/mechanicsmanager.hpp"
#include "../mwbase/scriptmanager.hpp"
#include "../mwbase/soundmanager.hpp"
#include "../mwbase/windowmanager.hpp"
#include "../mwbase/world.hpp"

#include "../mwworld/cellstore.hpp"
#include "../mwworld/class.hpp"
#include "../mwworld/datetimemanager.hpp"
#include "../mwworld/esmstore.hpp"
#include "../mwworld/globals.hpp"
#include "../mwworld/scene.hpp"
#include "../mwworld/worldmodel.hpp"

#include "../mwmechanics/actorutil.hpp"
#include "../mwmechanics/npcstats.hpp"

#include "../mwscript/globalscripts.hpp"

#include "../mwrender/screenshotmanager.hpp"

#include "quicksavemanager.hpp"

#ifdef OPENMW_USE_SAVESPACE
#include <savespace.h>
#endif

namespace
{
    void setUpSaveWriter(ESM::ESMWriter& writer, const std::vector<std::string>& contentFiles, size_t recordCount)
    {
        for (const std::string& contentFile : contentFiles)
            writer.addMaster(contentFile, 0); // not using the size information anyway -> use value of 0

        writer.setFormatVersion(ESM::CurrentSaveGameFormatVersion);

        // all unused
        writer.setVersion(0);
        writer.setType(0);
        writer.setAuthor("");
        writer.setDescription("");

        writer.setRecordCount(static_cast<int>(recordCount));
    }

    // Waits for the screenshot, which the main thread delivers by rendering the next frame. A saved game is still
    // written without one if it does not arrive, such as when the game exits first.
    std::vector<char> encodeSavedScreenshot(
        const std::shared_future<osg::ref_ptr<osg::Image>>& screenshot, int width, int height)
    {
        if (screenshot.wait_for(std::chrono::seconds(5)) != std::future_status::ready)
        {
            Log(Debug::Warning) << "Saving the game without a screenshot: it did not arrive in time";
            return {};
        }
        osg::ref_ptr<osg::Image> frame;
        try
        {
            frame = screenshot.get();
        }
        catch (const std::future_error&)
        {
            // The renderer went away before capturing a frame.
        }
        if (frame == nullptr)
            return {};
        return MWRender::encodeScreenshot(*frame, width, height);
    }

    // Writes the file header and the saved game record in front of the serialized game state. The file is written
    // under a temporary name first, so that a failed write does not trash a saved game it replaces.
    void writeSavedGame(const std::filesystem::path& path, const ESM::SavedGame& profile,
        const std::vector<std::string>& contentFiles, size_t recordCount, std::string_view gameState)
    {
        std::stringstream stream;
        ESM::ESMWriter writer;
        setUpSaveWriter(writer, contentFiles, recordCount);
        writer.save(stream);
        writer.startRecord(ESM::REC_SAVE);
        profile.save(writer);
        writer.endRecord(ESM::REC_SAVE);
        writer.close();

        if (stream.fail())
            throw std::runtime_error(
                "Write operation failed (memory stream): " + std::generic_category().message(errno));

        std::filesystem::path temporaryPath = path;
        temporaryPath += ".tmp";
        {
            std::ofstream filestream(temporaryPath, std::ios::binary);
            if (filestream.fail())
                throw std::runtime_error(std::format("Failed to open '{}' for writing: {}",
                    Files::pathToUnicodeString(temporaryPath), std::generic_category().message(errno)));
            filestream << stream.rdbuf();
            // MSVC copies a streambuf byte by byte, and one huge write can be slow on Windows, so write in chunks
            constexpr std::size_t chunkSize = 256 * 1024;
            for (std::size_t offset = 0; offset < gameState.size() && filestream; offset += chunkSize)
            {
                const std::string_view chunk = gameState.substr(offset, chunkSize);
                filestream.write(chunk.data(), static_cast<std::streamsize>(chunk.size()));
            }
            filestream.close();
            if (filestream.fail())
            {
                const std::string message = std::generic_category().message(errno);
                std::error_code ignored;
                std::filesystem::remove(temporaryPath, ignored);
                throw std::runtime_error("Write operation failed (file stream): " + message);
            }
        }
        std::filesystem::rename(temporaryPath, path);
    }
}

void MWState::StateManager::finishPendingSave(bool renderFrames)
{
    if (!mPendingSave)
        return;
    PendingSave pending = std::move(*mPendingSave);
    mPendingSave.reset();

    if (renderFrames && pending.mScreenshot.wait_for(std::chrono::seconds(0)) != std::future_status::ready)
        MWBase::Environment::get().getWorld()->waitForScreenshot(pending.mScreenshot);

    try
    {
        std::vector<char> screenshot = pending.mResult.get();
        if (const Slot* slot = pending.mCharacter->findSlot(pending.mPath))
            pending.mCharacter->setScreenshot(slot, std::move(screenshot));

        const auto finish = std::chrono::steady_clock::now();
        Log(Debug::Info)
            << '\'' << pending.mDescription << "' is saved in "
            << std::chrono::duration_cast<std::chrono::duration<float, std::milli>>(finish - pending.mStart).count()
            << "ms";

        notifySavesChanged();
    }
    catch (const std::exception& e)
    {
        std::stringstream error;
        error << "Failed to save game: " << e.what();

        Log(Debug::Error) << error.str();

        if (renderFrames)
        {
            std::vector<std::string> buttons;
            buttons.emplace_back("#{Interface:OK}");
            MWBase::Environment::get().getWindowManager()->interactiveMessageBox(error.str(), buttons);
        }

        // If no file was written, clean up the slot
        const Slot* slot = pending.mCharacter->findSlot(pending.mPath);
        if (slot != nullptr && !std::filesystem::exists(pending.mPath))
        {
            if (mLastSavegame == pending.mPath)
                mLastSavegame.clear();
            pending.mCharacter->deleteSlot(slot);
            pending.mCharacter->cleanup();
        }
    }
}

void MWState::StateManager::cleanup(bool force)
{
    finishPendingSave(true);

    if (mState != State_NoGame || force)
    {
        MWBase::Environment::get().getSoundManager()->clear();
        MWBase::Environment::get().getDialogueManager()->clear();
        MWBase::Environment::get().getJournal()->clear();
        MWBase::Environment::get().getScriptManager()->clear();
        MWBase::Environment::get().getWindowManager()->clear();
        MWBase::Environment::get().getWorld()->clear();
        MWBase::Environment::get().getInputManager()->clear();
        MWBase::Environment::get().getMechanicsManager()->clear();

        mCharacterManager.setCurrentCharacter(nullptr);
        mTimePlayed = 0;
        mLastSavegame.clear();

        mState = State_NoGame;
        MWBase::Environment::get().getLuaManager()->noGame();
    }
    else
    {
        // TODO: do we need this cleanup?
        MWBase::Environment::get().getLuaManager()->clear();
    }
}

std::map<int, int> MWState::StateManager::buildContentFileIndexMap(const ESM::ESMReader& reader) const
{
    const std::vector<std::string>& current = MWBase::Environment::get().getWorld()->getContentFiles();

    const std::vector<ESM::Header::MasterData>& prev = reader.getGameFiles();

    std::map<int, int> map;

    for (int iPrev = 0; iPrev < static_cast<int>(prev.size()); ++iPrev)
    {
        for (int iCurrent = 0; iCurrent < static_cast<int>(current.size()); ++iCurrent)
            if (Misc::StringUtils::ciEqual(prev[iPrev].name, current[iCurrent]))
            {
                map.insert(std::make_pair(iPrev, iCurrent));
                break;
            }
    }

    return map;
}

MWState::StateManager::StateManager(const std::filesystem::path& saves, const std::vector<std::string>& contentFiles)
    : mQuitRequest(false)
    , mAskLoadRecent(false)
    , mState(State_NoGame)
    , mCharacterManager(saves, contentFiles)
    , mTimePlayed(0)
{
#ifdef OPENMW_USE_SAVESPACE
    startSaveSpace(saves);
#endif
}

MWState::StateManager::~StateManager()
{
    finishPendingSave(false);
#ifdef OPENMW_USE_SAVESPACE
    // Waits for a sync in progress, and uploads a save made just before quitting.
    savespace_client_free(mSaveSpace);
#endif
}

void MWState::StateManager::notifySavesChanged()
{
#ifdef OPENMW_USE_SAVESPACE
    if (mSaveSpace != nullptr)
        savespace_notify(mSaveSpace);
#endif
}

#ifdef OPENMW_USE_SAVESPACE
void MWState::StateManager::startSaveSpace(const std::filesystem::path& saves)
{
    // Saves are <character>/<slot>.omwsave. They are written as <slot>.omwsave.tmp first, which SaveSpace never syncs.
    const char* include[] = { "*/*.omwsave" };
    const std::string savesDir = Files::pathToUnicodeString(saves);
    mSaveSpace = savespace_client_new(nullptr, "openmw", savesDir.c_str(), include, std::size(include));
    if (mSaveSpace == nullptr)
    {
        Log(Debug::Error) << "SaveSpace: cannot sync saves in " << saves;
        return;
    }

    if (!savespace_is_logged_in(mSaveSpace))
        Log(Debug::Info) << "SaveSpace: not logged in, saves are not synced (log in with `savespace login <server>`)";
    else
    {
        // Sync once before the menus list the saves, so the latest saves from other devices are there from the start.
        savespace_sync_result result{};
        if (savespace_sync(mSaveSpace, &result) == SAVESPACE_OK)
        {
            Log(Debug::Info) << "SaveSpace: saves synced (" << result.downloaded << " downloaded, " << result.uploaded
                             << " uploaded, " << result.conflicts << " conflicts)";
            mSaveSpaceConflicts += result.conflicts;
            if (result.local_changed)
                mCharacterManager.rescan();
        }
        else
            Log(Debug::Warning) << "SaveSpace: sync failed: " << savespace_last_error(mSaveSpace);
    }

    // From now on: after every save and delete, when another device saves, and every minute as a fallback.
    savespace_start(mSaveSpace, &StateManager::onSaveSpaceEvent, this, 60);
}

void MWState::StateManager::onSaveSpaceEvent(
    void* userData, const char* /*gameId*/, int status, const savespace_sync_result* result, const char* message)
{
    // Runs on SaveSpace's thread: only log and set flags, update() acts on them.
    auto* self = static_cast<StateManager*>(userData);
    if (status != SAVESPACE_OK)
    {
        Log(Debug::Warning) << "SaveSpace: sync failed: " << message;
        return;
    }
    if (result->uploaded + result->downloaded + result->deleted_local + result->deleted_remote + result->conflicts > 0)
        Log(Debug::Info) << "SaveSpace: " << result->uploaded << " uploaded, " << result->downloaded << " downloaded, "
                         << result->deleted_local << " removed (deleted on another device), " << result->deleted_remote
                         << " deletions sent, " << result->conflicts << " conflicts";
    self->mSaveSpaceConflicts += result->conflicts;
    if (result->local_changed)
        self->mSaveSpaceChanged = true;
}

void MWState::StateManager::applySaveSpaceChanges()
{
    // Pending saves, load requests and the save/load dialog hold pointers into the character list.
    if (mPendingSave || mLoadRequest || mAskLoadRecent || mSaveListInUse || !mSaveSpaceChanged.exchange(false))
        return;

    try
    {
        mCharacterManager.rescan();
    }
    catch (const std::exception& e)
    {
        Log(Debug::Error) << "SaveSpace: failed to rescan saves: " << e.what();
    }

    // Another device may have deleted the last save.
    if (!mLastSavegame.empty() && !std::filesystem::exists(mLastSavegame))
        mLastSavegame.clear();

    if (const unsigned conflicts = mSaveSpaceConflicts.exchange(0); conflicts > 0)
        MWBase::Environment::get().getWindowManager()->messageBox(std::format(
            "{} saved game(s) changed on another device too. Both versions were kept: look for \"conflict from\" "
            "in the saved games list.",
            conflicts));
}
#endif

void MWState::StateManager::requestQuit()
{
    finishPendingSave(true);
    mQuitRequest = true;
}

bool MWState::StateManager::hasQuitRequest() const
{
    return mQuitRequest;
}

void MWState::StateManager::askLoadRecent()
{
    if (MWBase::Environment::get().getWindowManager()->getMode() == MWGui::GM_MainMenu)
        return;

    if (!mAskLoadRecent)
    {
        if (mLastSavegame.empty()) // no saves
        {
            MWBase::Environment::get().getWindowManager()->pushGuiMode(MWGui::GM_MainMenu);
        }
        else
        {
            std::string saveName = Files::pathToUnicodeString(mLastSavegame.filename());
            // Assume the last saved game belongs to the current character's slot list.
            const Character* character = getCurrentCharacter();
            if (character)
            {
                for (const auto& slot : *character)
                {
                    if (slot.mPath == mLastSavegame)
                    {
                        saveName = slot.mProfile.mDescription;
                        break;
                    }
                }
            }

            std::vector<std::string> buttons;
            buttons.emplace_back("#{Interface:Yes}");
            buttons.emplace_back("#{Interface:No}");
            auto l10n = MWBase::Environment::get().getL10nManager()->getContext("OMWEngine");
            std::string message = l10n->formatMessage("AskLoadLastSave", { "save" }, { L10n::toUnicode(saveName) });
            MWBase::Environment::get().getWindowManager()->interactiveMessageBox(message, buttons);
            mAskLoadRecent = true;
        }
    }
}

MWState::StateManager::State MWState::StateManager::getState() const
{
    return mState;
}

void MWState::StateManager::newGame(bool bypass)
{
    cleanup();

    if (!bypass)
        MWBase::Environment::get().getWindowManager()->setNewGame(true);

    try
    {
        Log(Debug::Info) << "Starting a new game";
        MWBase::Environment::get().getScriptManager()->getGlobalScripts().addStartup();
        MWBase::Environment::get().getWorld()->startNewGame(bypass);

        mState = State_Running;
        MWBase::Environment::get().getLuaManager()->gameLoaded();

        MWBase::Environment::get().getWindowManager()->fadeScreenOut(0);
        MWBase::Environment::get().getWindowManager()->fadeScreenIn(1);
    }
    catch (std::exception& e)
    {
        std::stringstream error;
        error << "Failed to start new game: " << e.what();

        Log(Debug::Error) << error.str();
        cleanup(true);

        MWBase::Environment::get().getWindowManager()->pushGuiMode(MWGui::GM_MainMenu);

        std::vector<std::string> buttons;
        buttons.emplace_back("#{Interface:OK}");
        MWBase::Environment::get().getWindowManager()->interactiveMessageBox(error.str(), buttons);
    }
}

void MWState::StateManager::endGame()
{
    mState = State_Ended;
    MWBase::Environment::get().getLuaManager()->gameEnded();
}

void MWState::StateManager::resumeGame()
{
    mState = State_Running;
    MWBase::Environment::get().getLuaManager()->gameLoaded();
}

void MWState::StateManager::saveGame(std::string_view description, const Slot* slot)
{
    // Slot pointers stay valid while no other save changes the slots.
    const std::filesystem::path slotPath = slot != nullptr ? slot->mPath : std::filesystem::path();
    finishPendingSave(true);
    if (slot != nullptr)
    {
        const Character* current = getCurrentCharacter();
        slot = current != nullptr ? current->findSlot(slotPath) : nullptr;
    }

    MWBase::Environment::get().getLuaManager()->applyDelayedActions();

    MWState::Character* character = getCurrentCharacter();

    try
    {
        const auto start = std::chrono::steady_clock::now();

        MWBase::Environment::get().getWindowManager()->asyncPrepareSaveMap();

        if (!character)
        {
            MWWorld::ConstPtr player = MWMechanics::getPlayer();
            const std::string& name = player.get<ESM::NPC>()->mBase->mName;

            character = mCharacterManager.createCharacter(name);
            mCharacterManager.setCurrentCharacter(character);
        }

        ESM::SavedGame profile;

        MWBase::World& world = *MWBase::Environment::get().getWorld();

        MWWorld::Ptr player = world.getPlayerPtr();

        profile.mContentFiles = world.getContentFiles();

        profile.mPlayerName = player.get<ESM::NPC>()->mBase->mName;
        profile.mPlayerLevel = player.getClass().getNpcStats(player).getLevel();

        const ESM::RefId& classId = player.get<ESM::NPC>()->mBase->mClass;
        if (world.getStore().get<ESM::Class>().isDynamic(classId))
            profile.mPlayerClassName = world.getStore().get<ESM::Class>().find(classId)->mName;
        else
            profile.mPlayerClassId = classId;

        const MWMechanics::CreatureStats& stats = player.getClass().getCreatureStats(player);

        profile.mPlayerCellName = world.getCellName();
        profile.mInGameTime = world.getTimeManager()->getEpochTimeStamp();
        profile.mTimePlayed = mTimePlayed;
        profile.mDescription = description;
        profile.mCurrentDay = world.getTimeManager()->getTimeStamp().getDay();
        profile.mCurrentHealth = stats.getHealth().getCurrent();
        profile.mMaximumHealth = stats.getHealth().getModified();

        // The screenshot is taken from the next frame and added when the file is written.
        if (!slot)
            slot = character->createSlot(profile);
        else
            slot = character->updateSlot(slot, profile);

        // Make sure the animation state held by references is up to date before saving the game.
        MWBase::Environment::get().getMechanicsManager()->persistAnimationStates();

        Log(Debug::Info) << "Writing saved game '" << description << "' for character '" << profile.mPlayerName << "'";

        // Write the game state to a memory stream now, while it is consistent. The file header and the saved game
        // record, which holds the screenshot, are written in front of it once the screenshot is ready.
        std::stringstream stream;

        ESM::ESMWriter writer;
        const std::vector<std::string> contentFiles = MWBase::Environment::get().getWorld()->getContentFiles();

        size_t recordCount = 1 // saved game header
            + MWBase::Environment::get().getJournal()->countSavedGameRecords()
            + MWBase::Environment::get().getLuaManager()->countSavedGameRecords()
            + MWBase::Environment::get().getWorld()->countSavedGameRecords()
            + MWBase::Environment::get().getScriptManager()->getGlobalScripts().countSavedGameRecords()
            + MWBase::Environment::get().getDialogueManager()->countSavedGameRecords()
            + MWBase::Environment::get().getMechanicsManager()->countSavedGameRecords()
            + MWBase::Environment::get().getInputManager()->countSavedGameRecords()
            + MWBase::Environment::get().getWindowManager()->countSavedGameRecords();
        setUpSaveWriter(writer, contentFiles, recordCount);

        // This header is replaced by the background writer's identical one.
        writer.save(stream);
        const std::streamoff headerSize = stream.tellp();

        {
            Loading::Listener& listener = *MWBase::Environment::get().getWindowManager()->getLoadingScreen();
            // Using only Cells for progress information, since they typically have the largest records by far
            listener.setProgressRange(MWBase::Environment::get().getWorld()->countSavedGameCells());
            listener.setLabel("#{OMWEngine:SavingInProgress}", true);

            Loading::ScopedLoad load(&listener);

            MWBase::Environment::get().getJournal()->write(writer, listener);
            MWBase::Environment::get().getDialogueManager()->write(writer, listener);
            // LuaManager::write should be called before World::write because world also saves
            // local scripts that depend on LuaManager.
            MWBase::Environment::get().getLuaManager()->write(writer, listener);
            MWBase::Environment::get().getWorld()->write(writer, listener);
            MWBase::Environment::get().getScriptManager()->getGlobalScripts().write(writer, listener);
            MWBase::Environment::get().getMechanicsManager()->write(writer, listener);
            MWBase::Environment::get().getInputManager()->write(writer, listener);
            MWBase::Environment::get().getWindowManager()->write(writer, listener);
        }

        // Ensure we have written the number of records that was estimated: one extra for the TES3 record, and one
        // fewer for the saved game record, which is written later.
        if (static_cast<size_t>(writer.getRecordCount()) != recordCount)
            Log(Debug::Warning) << "Warning: number of written savegame records does not match. Estimated: "
                                << recordCount + 1 << ", written: " << writer.getRecordCount() + 1;

        writer.close();

        if (stream.fail())
            throw std::runtime_error(
                "Write operation failed (memory stream): " + std::generic_category().message(errno));

        Settings::saves().mCharacter.set(Files::pathToUnicodeString(slot->mPath.parent_path().filename()));
        mLastSavegame = slot->mPath;

        // Requested once the saving screen is gone, so that the next frame shows the scene.
        constexpr int screenshotW = 259 * 2, screenshotH = 133 * 2; // *2 to get some nice antialiasing
        std::shared_future<osg::ref_ptr<osg::Image>> screenshot
            = MWBase::Environment::get().getWorld()->requestScreenshot(screenshotW, screenshotH);

        mPendingSave = PendingSave{ .mDescription = std::string(description),
            .mCharacter = character,
            .mPath = slot->mPath,
            .mStart = start,
            .mScreenshot = screenshot,
            .mResult = {} };
        mPendingSave->mResult = std::async(std::launch::async,
            [profile = slot->mProfile, contentFiles, recordCount, body = std::move(stream).str(), headerSize,
                screenshot, path = slot->mPath]() mutable {
                profile.mScreenshot = encodeSavedScreenshot(screenshot, screenshotW, screenshotH);
                writeSavedGame(path, profile, contentFiles, recordCount,
                    std::string_view(body).substr(static_cast<std::size_t>(headerSize)));
                return std::move(profile.mScreenshot);
            });

        Log(Debug::Info) << "Game state for '" << description << "' serialized in "
                         << std::chrono::duration_cast<std::chrono::duration<float, std::milli>>(
                                std::chrono::steady_clock::now() - start)
                                .count()
                         << "ms; writing it in the background";
    }
    catch (const std::exception& e)
    {
        std::stringstream error;
        error << "Failed to save game: " << e.what();

        Log(Debug::Error) << error.str();

        std::vector<std::string> buttons;
        buttons.emplace_back("#{Interface:OK}");
        MWBase::Environment::get().getWindowManager()->interactiveMessageBox(error.str(), buttons);

        // If no file was written, clean up the slot
        if (character && slot && !std::filesystem::exists(slot->mPath))
        {
            character->deleteSlot(slot);
            character->cleanup();
        }
    }
}

void MWState::StateManager::quickSave(std::string name)
{
    if (!(mState == State_Running
            && MWBase::Environment::get().getWorld()->getGlobalInt(MWWorld::Globals::sCharGenState) == -1 // char gen
            && MWBase::Environment::get().getWindowManager()->isSavingAllowed()))
    {
        // You can not save your game right now
        MWBase::Environment::get().getWindowManager()->messageBox("#{OMWEngine:SaveGameDenied}");
        return;
    }

    Character* currentCharacter = getCurrentCharacter(); // Get current character
    QuickSaveManager saveFinder(name, Settings::saves().mMaxQuicksaves);

    if (currentCharacter)
    {
        for (auto& save : *currentCharacter)
        {
            // Visiting slots allows the quicksave finder to find the oldest quicksave
            saveFinder.visitSave(&save);
        }
    }

    // Once all the saves have been visited, the save finder can tell us which
    // one to replace (or create)
    saveGame(name, saveFinder.getNextQuickSaveSlot());
}

void MWState::StateManager::loadGame(const std::filesystem::path& filepath)
{
    for (const auto& character : mCharacterManager)
    {
        for (const auto& slot : character)
        {
            if (std::filesystem::equivalent(slot.mPath, filepath))
            {
                loadGame(&character, slot.mPath);
                return;
            }
        }
    }

    MWState::Character* character = getCurrentCharacter();
    loadGame(character, filepath);
}

struct SaveFormatVersionError : public std::exception
{
    using std::exception::exception;

    SaveFormatVersionError(ESM::FormatVersion savegameFormat, const std::string& message)
        : mSavegameFormat(savegameFormat)
        , mErrorMessage(message)
    {
    }

    const char* what() const noexcept override { return mErrorMessage.c_str(); }
    ESM::FormatVersion getFormatVersion() const { return mSavegameFormat; }

protected:
    ESM::FormatVersion mSavegameFormat = ESM::DefaultFormatVersion;
    std::string mErrorMessage;
};

struct SaveVersionTooOldError : SaveFormatVersionError
{
    SaveVersionTooOldError(ESM::FormatVersion savegameFormat)
        : SaveFormatVersionError(savegameFormat, "format version " + std::to_string(savegameFormat) + " is too old")
    {
    }
};

struct SaveVersionTooNewError : SaveFormatVersionError
{
    SaveVersionTooNewError(ESM::FormatVersion savegameFormat)
        : SaveFormatVersionError(savegameFormat, "format version " + std::to_string(savegameFormat) + " is too new")
    {
    }
};

void MWState::StateManager::loadGame(const Character* character, const std::filesystem::path& filepath)
{
    try
    {
        cleanup();

        Log(Debug::Info) << "Reading save file " << filepath.filename();

        ESM::ESMReader reader;
        reader.open(filepath);

        ESM::FormatVersion version = reader.getFormatVersion();
        if (version > ESM::CurrentSaveGameFormatVersion)
            throw SaveVersionTooNewError(version);
        else if (version < ESM::MinSupportedSaveGameFormatVersion)
            throw SaveVersionTooOldError(version);

        std::map<int, int> contentFileMap = buildContentFileIndexMap(reader);
        reader.setContentFileMapping(&contentFileMap);
        MWBase::Environment::get().getLuaManager()->setContentFileMapping(contentFileMap);

        ESM::ActorIdConverter actorIdConverter;
        if (version <= ESM::MaxActorIdSaveGameFormatVersion)
            reader.mActorIdConverter = &actorIdConverter;

        Loading::Listener& listener = *MWBase::Environment::get().getWindowManager()->getLoadingScreen();

        listener.setProgressRange(100);
        listener.setLabel("#{OMWEngine:LoadingInProgress}");

        Loading::ScopedLoad load(&listener);

        bool firstPersonCam = false;

        size_t total = reader.getFileSize();
        int currentPercent = 0;
        while (reader.hasMoreRecs())
        {
            ESM::NAME n = reader.getRecName();
            reader.getRecHeader();

            switch (n.toInt())
            {
                case ESM::REC_SAVE:
                {
                    ESM::SavedGame profile;
                    profile.load(reader);
                    const auto& selectedContentFiles = MWBase::Environment::get().getWorld()->getContentFiles();
                    auto missingFiles = profile.getMissingContentFiles(selectedContentFiles);
                    if (!missingFiles.empty() && !confirmLoading(missingFiles))
                    {
                        cleanup(true);
                        MWBase::Environment::get().getWindowManager()->pushGuiMode(MWGui::GM_MainMenu);
                        return;
                    }
                    mTimePlayed = profile.mTimePlayed;
                    Log(Debug::Info) << "Loading saved game '" << profile.mDescription << "' for character '"
                                     << profile.mPlayerName << "'";
                }
                break;

                case ESM::REC_JOUR:
                case ESM::REC_QUES:

                    MWBase::Environment::get().getJournal()->readRecord(reader, n.toInt());
                    break;

                case ESM::REC_DIAS:

                    MWBase::Environment::get().getDialogueManager()->readRecord(reader, n.toInt());
                    break;

                case ESM::REC_ALCH:
                case ESM::REC_MISC:
                case ESM::REC_ACTI:
                case ESM::REC_ARMO:
                case ESM::REC_BOOK:
                case ESM::REC_CLAS:
                case ESM::REC_CLOT:
                case ESM::REC_ENCH:
                case ESM::REC_NPC_:
                case ESM::REC_SPEL:
                case ESM::REC_WEAP:
                case ESM::REC_GLOB:
                case ESM::REC_PLAY:
                case ESM::REC_CSTA:
                case ESM::REC_WTHR:
                case ESM::REC_DYNA:
                case ESM::REC_ACTC:
                case ESM::REC_PROJ:
                case ESM::REC_MPRJ:
                case ESM::REC_ENAB:
                case ESM::REC_LEVC:
                case ESM::REC_LEVI:
                case ESM::REC_LIGH:
                case ESM::REC_CREA:
                case ESM::REC_CONT:
                case ESM::REC_RAND:
                case ESM::REC_STAT:
                case ESM::REC_DOOR:
                case ESM::REC_PROB:
                case ESM::REC_INGR:
                    MWBase::Environment::get().getWorld()->readRecord(reader, n.toInt());
                    break;

                case ESM::REC_CAM_:
                    reader.getHNT(firstPersonCam, "FIRS");
                    break;

                case ESM::REC_GSCR:

                    MWBase::Environment::get().getScriptManager()->getGlobalScripts().readRecord(reader, n.toInt());
                    break;

                case ESM::REC_GMAP:
                case ESM::REC_KEYS:
                case ESM::REC_ASPL:
                case ESM::REC_MARK:

                    MWBase::Environment::get().getWindowManager()->readRecord(reader, n.toInt());
                    break;

                case ESM::REC_DCOU:
                case ESM::REC_STLN:

                    MWBase::Environment::get().getMechanicsManager()->readRecord(reader, n.toInt());
                    break;

                case ESM::REC_INPU:
                    MWBase::Environment::get().getInputManager()->readRecord(reader, n.toInt());
                    break;

                case ESM::REC_LUAM:
                    MWBase::Environment::get().getLuaManager()->readRecord(reader, n.toInt());
                    break;

                default:

                    // ignore invalid records
                    Log(Debug::Warning) << "Warning: Ignoring unknown record: " << n.toStringView();
                    reader.skipRecord();
            }
            int progressPercent = static_cast<int>(float(reader.getFileOffset()) / total * 100);
            if (progressPercent > currentPercent)
            {
                listener.increaseProgress(progressPercent - currentPercent);
                currentPercent = progressPercent;
            }
        }
        mCharacterManager.setCurrentCharacter(character);

        mState = State_Running;

        if (character)
            Settings::saves().mCharacter.set(Files::pathToUnicodeString(character->getPath().filename()));
        mLastSavegame = filepath;

        MWBase::Environment::get().getWindowManager()->setNewGame(false);
        MWBase::Environment::get().getWorld()->saveLoaded(reader);
        actorIdConverter.apply();
        MWBase::Environment::get().getWorld()->setupPlayer();
        MWBase::Environment::get().getWorld()->renderPlayer();
        MWBase::Environment::get().getWindowManager()->updatePlayer();
        MWBase::Environment::get().getMechanicsManager()->playerLoaded();
        MWBase::Environment::get().getWorld()->toggleVanityMode(false);

        if (firstPersonCam != MWBase::Environment::get().getWorld()->isFirstPerson())
            MWBase::Environment::get().getWorld()->togglePOV();

        MWWorld::ConstPtr ptr = MWMechanics::getPlayer();

        if (ptr.isInCell())
        {
            const ESM::RefId cellId = ptr.getCell()->getCell()->getId();

            // Use detectWorldSpaceChange=false, otherwise some of the data we just loaded would be cleared again
            MWBase::Environment::get().getWorld()->changeToCell(cellId, ptr.getRefData().getPosition(), false, false);
        }
        else
        {
            // Cell no longer exists (i.e. changed game files), choose a default cell
            Log(Debug::Warning) << "Player character's cell no longer exists, changing to the default cell";
            ESM::ExteriorCellLocation cellIndex(0, 0, ESM::Cell::sDefaultWorldspaceId);
            MWWorld::CellStore& cell = MWBase::Environment::get().getWorldModel()->getExterior(cellIndex);
            const osg::Vec2f posFromIndex = ESM::indexToPosition(cellIndex, false);
            ESM::Position pos;
            pos.pos[0] = posFromIndex.x();
            pos.pos[1] = posFromIndex.y();
            pos.pos[2] = 0; // should be adjusted automatically (adjustPlayerPos=true)
            pos.rot[0] = 0;
            pos.rot[1] = 0;
            pos.rot[2] = 0;
            MWBase::Environment::get().getWorld()->changeToCell(cell.getCell()->getId(), pos, true, false);
        }

        MWBase::Environment::get().getWorld()->updateProjectilesCasters();

        // Vanilla MW will restart startup scripts when a save game is loaded. This is unintuitive,
        // but some mods may be using it as a reload detector.
        MWBase::Environment::get().getScriptManager()->getGlobalScripts().addStartup();

        // Since we passed "changeEvent=false" to changeCell, we shouldn't have triggered the cell change flag.
        // But make sure the flag is cleared anyway in case it was set from an earlier game.
        MWBase::Environment::get().getWorldScene()->markCellAsUnchanged();

        MWBase::Environment::get().getLuaManager()->gameLoaded();
        for (int actorId : actorIdConverter.mGraveyard)
        {
            auto mapped = actorIdConverter.mMappings.find(actorId);
            if (mapped != actorIdConverter.mMappings.end())
                MWBase::Environment::get().getMechanicsManager()->cleanupSummonedCreature(mapped->second);
        }
    }
    catch (const SaveVersionTooNewError& e)
    {
        std::string error = "#{OMWEngine:LoadingRequiresNewVersionError}";
        printSavegameFormatError(e.what(), error);
    }
    catch (const SaveVersionTooOldError& e)
    {
        const char* release;
        // Report the last version still capable of reading this save
        if (e.getFormatVersion() < ESM::OpenMW0_49MinSaveGameFormatVersion)
            release = "OpenMW 0.48.0";
        else
        {
            // Insert additional else if statements above to cover future releases
            static_assert(ESM::MinSupportedSaveGameFormatVersion <= ESM::OpenMW0_49MinSaveGameFormatVersion);
            release = "OpenMW 0.53.0";
        }
        auto l10n = MWBase::Environment::get().getL10nManager()->getContext("OMWEngine");
        std::string error = l10n->formatMessage("LoadingRequiresOldVersionError", { "version" }, { release });
        printSavegameFormatError(e.what(), error);
    }
    catch (const std::exception& e)
    {
        std::string error = "#{OMWEngine:LoadingFailed}: " + std::string(e.what());
        printSavegameFormatError(e.what(), error);
    }
}

void MWState::StateManager::printSavegameFormatError(
    const std::string& exceptionText, const std::string& messageBoxText)
{
    Log(Debug::Error) << "Failed to load saved game: " << exceptionText;

    cleanup(true);

    MWBase::Environment::get().getWindowManager()->pushGuiMode(MWGui::GM_MainMenu);

    std::vector<std::string> buttons;
    buttons.emplace_back("#{Interface:OK}");

    MWBase::Environment::get().getWindowManager()->interactiveMessageBox(messageBoxText, buttons);
}

void MWState::StateManager::quickLoad()
{
    if (Character* currentCharacter = getCurrentCharacter())
    {
        if (currentCharacter->begin() == currentCharacter->end())
            return;
        // use requestLoad, otherwise we can crash by loading during the wrong part of the frame
        requestLoad(currentCharacter, currentCharacter->begin()->mPath);
    }
}

void MWState::StateManager::deleteGame(const MWState::Character* character, const MWState::Slot* slot)
{
    const std::filesystem::path savePath = slot->mPath;
    if (mPendingSave)
    {
        // Finishing the pending save can change the slots.
        finishPendingSave(true);
        slot = character->findSlot(savePath);
        if (slot == nullptr)
            return;
    }
    mCharacterManager.deleteSlot(slot, character);
    if (mLastSavegame == savePath)
    {
        if (character != nullptr)
            mLastSavegame = character->begin()->mPath;
        else
            mLastSavegame.clear();
    }
    notifySavesChanged();
}

MWState::Character* MWState::StateManager::getCurrentCharacter()
{
    return mCharacterManager.getCurrentCharacter();
}

MWState::StateManager::CharacterIterator MWState::StateManager::characterBegin()
{
    return mCharacterManager.begin();
}

MWState::StateManager::CharacterIterator MWState::StateManager::characterEnd()
{
    return mCharacterManager.end();
}

void MWState::StateManager::update(float duration)
{
    mTimePlayed += duration;

    if (mPendingSave && mPendingSave->mResult.wait_for(std::chrono::seconds(0)) == std::future_status::ready)
        finishPendingSave(true);

    // Note: It would be nicer to trigger this from InputManager, i.e. the very beginning of the frame update.
    if (mAskLoadRecent)
    {
        int iButton = MWBase::Environment::get().getWindowManager()->readPressedButton();
        MWState::Character* curCharacter = getCurrentCharacter();
        if (iButton == 0 && curCharacter)
        {
            mAskLoadRecent = false;
            // Load last saved game for current character
            // loadGame resets the game state along with mLastSavegame so we want to preserve it
            const std::filesystem::path filePath = std::move(mLastSavegame);
            loadGame(curCharacter, filePath);
        }
        else if (iButton == 1)
        {
            mAskLoadRecent = false;
            MWBase::Environment::get().getWindowManager()->pushGuiMode(MWGui::GM_MainMenu);
        }
    }

    if (mNewGameRequest.has_value())
    {
        MWBase::Environment::get().getWindowManager()->removeGuiMode(MWGui::GM_MainMenu);
        newGame(mNewGameRequest->mBypass);
        mNewGameRequest = std::nullopt;
    }

    if (mLoadRequest)
    {
        MWBase::Environment::get().getWindowManager()->removeGuiMode(MWGui::GM_MainMenu);
        const Character* character = mLoadRequest->first;
        // The character may have been deleted after the request was made
        const bool validCharacter = std::ranges::find_if(mCharacterManager, [=](const Character& c) {
            return &c == character;
        }) != mCharacterManager.end();
        if (!validCharacter)
            character = getCurrentCharacter();
        loadGame(character, mLoadRequest->second);
        mLoadRequest = std::nullopt;
    }

#ifdef OPENMW_USE_SAVESPACE
    applySaveSpaceChanges();
#endif
}

bool MWState::StateManager::confirmLoading(const std::vector<std::string_view>& missingFiles) const
{
    std::ostringstream stream;
    for (auto& contentFile : missingFiles)
    {
        Log(Debug::Warning) << "Warning: Saved game dependency " << contentFile << " is missing.";
        stream << contentFile << "\n";
    }

    auto fullList = stream.str();
    if (!fullList.empty())
        fullList.pop_back();

    constexpr size_t missingPluginsDisplayLimit = 12;

    std::vector<std::string> buttons;
    buttons.emplace_back("#{Interface:Yes}");
    buttons.emplace_back("#{Interface:Copy}");
    buttons.emplace_back("#{Interface:No}");
    std::string message = "#{OMWEngine:MissingContentFilesConfirmation}";

    auto l10n = MWBase::Environment::get().getL10nManager()->getContext("OMWEngine");
    message += l10n->formatMessage("MissingContentFilesList", { "files" }, { static_cast<int>(missingFiles.size()) });
    auto cappedSize = std::min(missingFiles.size(), missingPluginsDisplayLimit);
    if (cappedSize == missingFiles.size())
    {
        message += fullList;
    }
    else
    {
        for (size_t i = 0; i < cappedSize - 1; ++i)
        {
            message += missingFiles[i];
            message += "\n";
        }

        message += "...";
    }

    message
        += l10n->formatMessage("MissingContentFilesListCopy", { "files" }, { static_cast<int>(missingFiles.size()) });

    int selectedButton = -1;
    while (true)
    {
        auto windowManager = MWBase::Environment::get().getWindowManager();
        windowManager->interactiveMessageBox(message, buttons, true, selectedButton);
        selectedButton = windowManager->readPressedButton();
        if (selectedButton == 0)
            break;

        if (selectedButton == 1)
        {
            SDL_SetClipboardText(fullList.c_str());
            continue;
        }

        return false;
    }

    return true;
}
