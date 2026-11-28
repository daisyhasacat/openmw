#include "launchercore.h"

#include <csignal>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <filesystem>
#include <fstream>
#include <memory>
#include <set>
#include <sstream>
#include <string>
#include <string_view>

#include <boost/program_options/options_description.hpp>
#include <boost/program_options/variables_map.hpp>

#include <SDL.h>
#include <SDL_video.h>

#include <AL/alc.h>

#include <apps/openmw/mwsound/alext.h>

#include <components/bsa/bsafile.hpp>
#include <components/debug/debugging.hpp>
#include <components/debug/debuglog.hpp>
#include <components/esm/format.hpp>
#include <components/esm3/esmreader.hpp>
#include <components/esm3/loadcell.hpp>
#include <components/esm4/reader.hpp>
#include <components/files/configurationmanager.hpp>
#include <components/files/conversion.hpp>
#include <components/files/openfile.hpp>
#include <components/misc/display.hpp>
#include <components/navmeshtool/protocol.hpp>
#include <components/platform/platform.hpp>
#include <components/settings/settings.hpp>
#include <components/settings/values.hpp>
#include <components/toutf8/toutf8.hpp>
#include <components/version/version.hpp>

#ifndef ALC_ALL_DEVICES_SPECIFIER
#define ALC_ALL_DEVICES_SPECIFIER 0x1013
#endif

namespace
{
    std::unique_ptr<Files::ConfigurationManager> sConfigurationManager;

    char* copyString(std::string_view value)
    {
        char* result = static_cast<char*>(std::malloc(value.size() + 1));
        std::memcpy(result, value.data(), value.size());
        result[value.size()] = '\0';
        return result;
    }

    char* copyPath(const std::filesystem::path& path)
    {
        return copyString(Files::pathToUnicodeString(path));
    }

    // As QString::number formats it, such as 1.3
    std::string formatVersion(float version)
    {
        std::ostringstream stream;
        stream << version;
        return stream.str();
    }

    void setError(char** error, std::string_view message)
    {
        if (error != nullptr)
            *error = copyString(message);
    }

    const Files::ConfigurationManager& configuration()
    {
        if (sConfigurationManager == nullptr)
            throw std::logic_error("lc_init has not been called");
        return *sConfigurationManager;
    }

    // Runs a settings access, logging failures such as a setting that does not exist or has another type.
    template <class Function>
    bool trySetting(const char* category, const char* name, Function&& function)
    {
        try
        {
            function();
            return true;
        }
        catch (const std::exception& e)
        {
            Log(Debug::Error) << "Launcher: setting [" << category << "] " << name << ": " << e.what();
            return false;
        }
    }

    // HrtfMode is stored in settings.cfg as -1 (auto), 0 (off) or 1 (on).
    int fromHrtfMode(Settings::HrtfMode mode)
    {
        switch (mode)
        {
            case Settings::HrtfMode::Disable:
                return 0;
            case Settings::HrtfMode::Enable:
                return 1;
            case Settings::HrtfMode::Auto:
                break;
        }
        return -1;
    }

    Settings::HrtfMode toHrtfMode(int value)
    {
        switch (value)
        {
            case 0:
                return Settings::HrtfMode::Disable;
            case 1:
                return Settings::HrtfMode::Enable;
            default:
                return Settings::HrtfMode::Auto;
        }
    }

    // Initializes SDL's video subsystem for the duration of a display query.
    struct SdlVideo
    {
        bool mInitialized = false;

        SdlVideo()
        {
            SDL_SetHint(SDL_HINT_RENDER_DRIVER, "software");
            SDL_SetMainReady();
            // Required for determining screen resolution and such on the Launcher
            mInitialized = SDL_Init(SDL_INIT_VIDEO) == 0;
            // SDL redirects SIGINT to an SDL_Quit event, which nothing here handles.
            signal(SIGINT, SIG_DFL);
        }

        ~SdlVideo()
        {
            if (mInitialized)
                SDL_Quit();
        }
    };
}

extern "C"
{
    void lc_free(void* value)
    {
        std::free(value);
    }

    int lc_run(int argc, char** argv, int (*application)(int argc, char** argv))
    {
        return Debug::wrapApplication(application, argc, argv, "Launcher");
    }

    namespace
    {
        bool initialize(bool setupLogging, char** error)
        {
            try
            {
                Platform::init();

                boost::program_options::variables_map variables;
                boost::program_options::options_description description;
                auto configurationManager = std::make_unique<Files::ConfigurationManager>();
                configurationManager->addCommonOptions(description);
                configurationManager->readConfiguration(variables, description, true);

                if (setupLogging)
                    Debug::setupLogging(configurationManager->getLogPath(), "Launcher");
                sConfigurationManager = std::move(configurationManager);
                return true;
            }
            catch (const std::exception& e)
            {
                setError(error, e.what());
                return false;
            }
        }
    }

    bool lc_init(char** error)
    {
        return initialize(true, error);
    }

    bool lc_init_embedded(char** error)
    {
        return initialize(false, error);
    }

    void lc_release(void)
    {
        Settings::Manager::clear();
        sConfigurationManager.reset();
    }

    char* lc_version(void)
    {
        return copyString(Version::getVersion());
    }

    char* lc_commit_hash(void)
    {
        return copyString(Version::getCommitHash());
    }

    char* lc_tag_hash(void)
    {
        return copyString(Version::getTagHash());
    }

    char* lc_documentation_url(void)
    {
        return copyString(Version::getDocumentationUrl());
    }

    char* lc_user_config_path(void)
    {
        return copyPath(configuration().getUserConfigPath());
    }

    char* lc_user_data_path(void)
    {
        return copyPath(configuration().getUserDataPath());
    }

    char* lc_local_path(void)
    {
        return copyPath(configuration().getLocalPath());
    }

    char* lc_global_path(void)
    {
        return copyPath(configuration().getGlobalPath());
    }

    void lc_active_config_paths(void* context, LCStringCallback callback)
    {
        for (const std::filesystem::path& path : configuration().getActiveConfigPaths())
            callback(context, Files::pathToUnicodeString(path).c_str());
    }

    char* lc_process_path(const char* path, const char* basePath)
    {
        std::filesystem::path result = Files::pathFromUnicodeString(path);
        configuration().processPath(result, Files::pathFromUnicodeString(basePath));
        return copyPath(result);
    }

    bool lc_settings_load(char** error)
    {
        try
        {
            Settings::Manager::clear();
            Settings::Manager::load(configuration());
            return true;
        }
        catch (const std::exception& e)
        {
            setError(error, e.what());
            return false;
        }
    }

    bool lc_settings_save(char** error)
    {
        try
        {
            Settings::Manager::saveUser(configuration().getUserConfigPath() / "settings.cfg");
            return true;
        }
        catch (const std::exception& e)
        {
            setError(error, e.what());
            return false;
        }
    }

    bool lc_setting_get_bool(const char* category, const char* name, bool* value)
    {
        return trySetting(category, name, [&] { *value = Settings::get<bool>(category, name).get(); });
    }

    bool lc_setting_get_int(const char* category, const char* name, int* value)
    {
        return trySetting(category, name, [&] { *value = Settings::get<int>(category, name).get(); });
    }

    bool lc_setting_get_float(const char* category, const char* name, float* value)
    {
        return trySetting(category, name, [&] { *value = Settings::get<float>(category, name).get(); });
    }

    bool lc_setting_get_uint64(const char* category, const char* name, uint64_t* value)
    {
        return trySetting(category, name, [&] { *value = Settings::get<std::uint64_t>(category, name).get(); });
    }

    char* lc_setting_get_string(const char* category, const char* name)
    {
        char* result = nullptr;
        trySetting(
            category, name, [&] { result = copyString(Settings::get<std::string>(category, name).get()); });
        return result;
    }

    bool lc_setting_get_enum(const char* category, const char* name, LCSettingEnum kind, int* value)
    {
        return trySetting(category, name, [&] {
            switch (kind)
            {
                case LCSettingEnumHrtfMode:
                    *value = fromHrtfMode(Settings::get<Settings::HrtfMode>(category, name).get());
                    return;
                case LCSettingEnumWindowMode:
                    *value = static_cast<int>(Settings::get<Settings::WindowMode>(category, name).get());
                    return;
                case LCSettingEnumVSyncMode:
                    *value = static_cast<int>(Settings::get<SDLUtil::VSyncMode>(category, name).get());
                    return;
                case LCSettingEnumCollisionShapeType:
                    *value = static_cast<int>(
                        Settings::get<DetourNavigator::CollisionShapeType>(category, name).get());
                    return;
            }
            throw std::invalid_argument("unknown enumeration");
        });
    }

    bool lc_setting_set_bool(const char* category, const char* name, bool value)
    {
        return trySetting(category, name, [&] { Settings::get<bool>(category, name).set(value); });
    }

    bool lc_setting_set_int(const char* category, const char* name, int value)
    {
        return trySetting(category, name, [&] { Settings::get<int>(category, name).set(value); });
    }

    bool lc_setting_set_float(const char* category, const char* name, float value)
    {
        return trySetting(category, name, [&] { Settings::get<float>(category, name).set(value); });
    }

    bool lc_setting_set_uint64(const char* category, const char* name, uint64_t value)
    {
        return trySetting(category, name, [&] { Settings::get<std::uint64_t>(category, name).set(value); });
    }

    bool lc_setting_set_string(const char* category, const char* name, const char* value)
    {
        return trySetting(category, name, [&] { Settings::get<std::string>(category, name).set(value); });
    }

    bool lc_setting_set_enum(const char* category, const char* name, LCSettingEnum kind, int value)
    {
        return trySetting(category, name, [&] {
            switch (kind)
            {
                case LCSettingEnumHrtfMode:
                    Settings::get<Settings::HrtfMode>(category, name).set(toHrtfMode(value));
                    return;
                case LCSettingEnumWindowMode:
                    Settings::get<Settings::WindowMode>(category, name).set(static_cast<Settings::WindowMode>(value));
                    return;
                case LCSettingEnumVSyncMode:
                    Settings::get<SDLUtil::VSyncMode>(category, name).set(static_cast<SDLUtil::VSyncMode>(value));
                    return;
                case LCSettingEnumCollisionShapeType:
                    Settings::get<DetourNavigator::CollisionShapeType>(category, name)
                        .set(static_cast<DetourNavigator::CollisionShapeType>(value));
                    return;
            }
            throw std::invalid_argument("unknown enumeration");
        });
    }

    bool lc_read_content_header(const char* path, const char* encoding, LCContentHeader* header, void* context,
        LCStringCallback masterCallback, char** error)
    {
        *header = LCContentHeader{};
        try
        {
            const std::filesystem::path filePath = Files::pathFromUnicodeString(path);
            auto stream = Files::openBinaryInputFileStream(filePath);
            if (!stream->is_open())
                throw std::runtime_error(std::generic_category().message(errno));

            const ESM::Format format = ESM::readFormat(*stream);
            stream->seekg(0);
            switch (format)
            {
                case ESM::Format::Tes3:
                {
                    ToUTF8::Utf8Encoder encoder(ToUTF8::calculateEncoding(encoding));
                    ESM::ESMReader reader;
                    reader.setEncoder(&encoder);
                    reader.open(std::move(stream), filePath);
                    header->author = copyString(reader.getAuthor());
                    header->description = copyString(reader.getDesc());
                    header->format = copyString(formatVersion(reader.esmVersionF()));
                    for (const auto& master : reader.getGameFiles())
                        masterCallback(context, master.name.c_str());
                    break;
                }
                case ESM::Format::Tes4:
                {
                    ToUTF8::StatelessUtf8Encoder encoder(ToUTF8::calculateEncoding(encoding));
                    ESM4::Reader reader(std::move(stream), filePath, nullptr, &encoder, true);
                    header->author = copyString(reader.getAuthor());
                    header->description = copyString(reader.getDesc());
                    header->format = copyString(formatVersion(reader.esmVersionF()));
                    for (const auto& master : reader.getGameFiles())
                        masterCallback(context, master.name.c_str());
                    break;
                }
                default:
                    throw std::runtime_error("unsupported ESM format " + ESM::NAME(format).toString());
            }
            return true;
        }
        catch (const std::exception& e)
        {
            lc_free_content_header(header);
            setError(error, e.what());
            return false;
        }
    }

    void lc_free_content_header(LCContentHeader* header)
    {
        std::free(header->author);
        std::free(header->description);
        std::free(header->format);
        *header = LCContentHeader{};
    }

    void lc_cell_names(const char* const* paths, size_t count, void* context, LCStringCallback callback)
    {
        std::set<std::string> names;
        ESM::ESMReader reader;
        for (size_t i = 0; i < count; ++i)
        {
            const std::filesystem::path filePath = Files::pathFromUnicodeString(paths[i]);
            try
            {
                auto stream = Files::openBinaryInputFileStream(filePath);
                if (!stream->is_open() || ESM::readFormat(*stream) != ESM::Format::Tes3)
                    continue;
                stream->seekg(0);
                reader.open(std::move(stream), filePath);
                while (reader.hasMoreRecs())
                {
                    const ESM::NAME recordName = reader.getRecName();
                    reader.getRecHeader();
                    if (recordName.toInt() == ESM::REC_CELL)
                    {
                        ESM::Cell cell;
                        bool isDeleted = false;
                        cell.loadNameAndData(reader, isDeleted);
                        if (!cell.mName.empty())
                            names.insert(cell.mName);
                    }
                    reader.skipRecord();
                }
            }
            catch (const std::exception& e)
            {
                Log(Debug::Error) << "Failed to get cell names from " << paths[i] << ": " << e.what();
            }
        }
        for (const std::string& name : names)
            callback(context, name.c_str());
    }

    bool lc_is_archive(const char* path)
    {
        try
        {
            return Bsa::BSAFile::detectVersion(Files::pathFromUnicodeString(path)) != Bsa::BsaVersion::Unknown;
        }
        catch (const std::exception&)
        {
            return false;
        }
    }

    int lc_display_count(char** error)
    {
        SdlVideo video;
        if (!video.mInitialized)
        {
            setError(error, SDL_GetError());
            return -1;
        }
        const int displays = SDL_GetNumVideoDisplays();
        if (displays < 0)
            setError(error, SDL_GetError());
        return displays;
    }

    bool lc_display_modes(int display, void* context, LCStringCallback callback, char** error)
    {
        SdlVideo video;
        if (!video.mInitialized)
        {
            setError(error, SDL_GetError());
            return false;
        }
        const int modes = SDL_GetNumDisplayModes(display);
        if (modes < 0)
        {
            setError(error, SDL_GetError());
            return false;
        }
        std::set<std::string> seen;
        for (int i = 0; i < modes; ++i)
        {
            SDL_DisplayMode mode;
            if (SDL_GetDisplayMode(display, i, &mode) < 0)
            {
                setError(error, SDL_GetError());
                return false;
            }
            const std::string text = Misc::getResolutionText(mode.w, mode.h);
            if (seen.insert(text).second)
                callback(context, text.c_str());
        }
        return true;
    }

    void lc_audio_devices(void* context, LCStringCallback callback)
    {
        const ALCchar* names = alcIsExtensionPresent(nullptr, "ALC_ENUMERATE_ALL_EXT")
            ? alcGetString(nullptr, ALC_ALL_DEVICES_SPECIFIER)
            : alcGetString(nullptr, ALC_DEVICE_SPECIFIER);
        while (names != nullptr && *names != '\0')
        {
            callback(context, names);
            names += std::strlen(names) + 1;
        }
    }

    void lc_hrtf_profiles(void* context, LCStringCallback callback)
    {
        ALCdevice* device = alcOpenDevice(nullptr);
        if (device == nullptr)
            return;
        if (alcIsExtensionPresent(device, "ALC_SOFT_HRTF"))
        {
            LPALCGETSTRINGISOFT alcGetStringiSOFT = nullptr;
            void* function = alcGetProcAddress(device, "alcGetStringiSOFT");
            std::memcpy(&alcGetStringiSOFT, &function, sizeof(function));
            ALCint count = 0;
            alcGetIntegerv(device, ALC_NUM_HRTF_SPECIFIERS_SOFT, 1, &count);
            for (ALCint i = 0; i < count; ++i)
            {
                const ALCchar* entry = alcGetStringiSOFT(device, ALC_HRTF_SPECIFIER_SOFT, i);
                if (entry == nullptr || *entry == '\0')
                    break;
                callback(context, entry);
            }
        }
        alcCloseDevice(device);
    }

    long lc_navmesh_parse(const uint8_t* data, size_t size, void* context, LCNavMeshCallback callback, char** error)
    {
        const auto* const begin = reinterpret_cast<const std::byte*>(data);
        const std::byte* const end = begin + size;
        const std::byte* position = begin;
        try
        {
            while (true)
            {
                NavMeshTool::Message message;
                const std::byte* const next = NavMeshTool::deserialize(position, end, message);
                if (next == position)
                    break;
                position = next;
                std::visit(
                    [&](const auto& typed) {
                        using T = std::decay_t<decltype(typed)>;
                        LCNavMeshMessage type = LCNavMeshExpectedCells;
                        if constexpr (std::is_same_v<T, NavMeshTool::ProcessedCells>)
                            type = LCNavMeshProcessedCells;
                        else if constexpr (std::is_same_v<T, NavMeshTool::ExpectedTiles>)
                            type = LCNavMeshExpectedTiles;
                        else if constexpr (std::is_same_v<T, NavMeshTool::GeneratedTiles>)
                            type = LCNavMeshGeneratedTiles;
                        callback(context, type, typed.mCount);
                    },
                    NavMeshTool::decode(message));
            }
        }
        catch (const std::exception& e)
        {
            setError(error, e.what());
            return -1;
        }
        return static_cast<long>(position - begin);
    }
}
