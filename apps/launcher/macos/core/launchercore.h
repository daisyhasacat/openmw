#ifndef OPENMW_APPS_LAUNCHER_MACOS_LAUNCHERCORE_H
#define OPENMW_APPS_LAUNCHER_MACOS_LAUNCHERCORE_H

// The C interface between the SwiftUI launcher and OpenMW's C++ components: the configuration paths, settings.cfg,
// content file headers, archives, display modes, audio devices and the navmesh tool's progress protocol.
//
// Strings are UTF-8. Functions returning char* hand over a malloc'd string that the caller releases with lc_free.
// Lists are reported through a callback, once per item, in order.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C"
{
#endif

    typedef void (*LCStringCallback)(void* context, const char* value);

    void lc_free(void* value);

    /// Runs application inside OpenMW's application wrapper, which buffers log output until lc_init opens
    /// launcher.log and installs the crash catcher.
    int lc_run(int argc, char** argv, int (*application)(int argc, char** argv));

    /// Reads the configuration as the engine does and starts logging to launcher.log. Returns false and sets *error
    /// on failure.
    bool lc_init(char** error);

    /// As lc_init, for a launcher embedded in the game's process (iOS): logging is left to the engine, whose
    /// application wrapper is not running yet.
    bool lc_init_embedded(char** error);

    /// Releases the configuration and settings state, so that the engine can load its own in the same process.
    void lc_release(void);

    // Version information
    char* lc_version(void);
    char* lc_commit_hash(void);
    char* lc_tag_hash(void);
    char* lc_documentation_url(void);

    // Configuration paths
    char* lc_user_config_path(void);
    char* lc_user_data_path(void);
    char* lc_local_path(void);
    char* lc_global_path(void);
    /// The directories whose openmw.cfg and settings.cfg are in effect, the user one last.
    void lc_active_config_paths(void* context, LCStringCallback callback);
    /// Expands ?local?, ?userdata? and the like in a path from openmw.cfg, and makes a relative path absolute
    /// against basePath, as the engine does.
    char* lc_process_path(const char* path, const char* basePath);

    // settings.cfg, through the engine's settings manager, so that values are validated and written as the game
    // writes them: only changed values are saved, keeping the file's comments.
    bool lc_settings_load(char** error);
    bool lc_settings_save(char** error);

    typedef enum LCSettingEnum
    {
        LCSettingEnumHrtfMode = 0,
        LCSettingEnumWindowMode = 1,
        LCSettingEnumVSyncMode = 2,
        LCSettingEnumCollisionShapeType = 3,
    } LCSettingEnum;

    // Getters return false if the setting does not exist or has another type, and log why.
    bool lc_setting_get_bool(const char* category, const char* name, bool* value);
    bool lc_setting_get_int(const char* category, const char* name, int* value);
    bool lc_setting_get_float(const char* category, const char* name, float* value);
    bool lc_setting_get_uint64(const char* category, const char* name, uint64_t* value);
    char* lc_setting_get_string(const char* category, const char* name);
    /// Enumerations as their integer values: HrtfMode -1 (auto), 0 (off), 1 (on); the others count from 0.
    bool lc_setting_get_enum(const char* category, const char* name, LCSettingEnum kind, int* value);

    bool lc_setting_set_bool(const char* category, const char* name, bool value);
    bool lc_setting_set_int(const char* category, const char* name, int value);
    bool lc_setting_set_float(const char* category, const char* name, float value);
    bool lc_setting_set_uint64(const char* category, const char* name, uint64_t value);
    bool lc_setting_set_string(const char* category, const char* name, const char* value);
    bool lc_setting_set_enum(const char* category, const char* name, LCSettingEnum kind, int value);

    // Content files

    typedef struct LCContentHeader
    {
        char* author;
        char* description;
        char* format;
    } LCContentHeader;

    /// Reads the header of a TES3 or TES4 content file with the given legacy encoding (such as win1252). Masters are
    /// reported through the callback. Returns false and sets *error if the file cannot be read.
    bool lc_read_content_header(const char* path, const char* encoding, LCContentHeader* header, void* context,
        LCStringCallback masterCallback, char** error);
    void lc_free_content_header(LCContentHeader* header);

    /// Reports the names of the cells defined in the given TES3 content files. paths holds count paths.
    void lc_cell_names(const char* const* paths, size_t count, void* context, LCStringCallback callback);

    /// Whether the file is a BSA or BA2 archive the engine can read.
    bool lc_is_archive(const char* path);

    // Displays, as SDL enumerates them for the game's [Video] screen setting
    int lc_display_count(char** error);
    /// Reports each display mode of a display as text such as "1920 × 1080 (16:9)", without duplicates.
    bool lc_display_modes(int display, void* context, LCStringCallback callback, char** error);

    // Audio
    void lc_audio_devices(void* context, LCStringCallback callback);
    void lc_hrtf_profiles(void* context, LCStringCallback callback);

    // The navmesh tool's binary progress messages on its standard error

    typedef enum LCNavMeshMessage
    {
        LCNavMeshExpectedCells = 0,
        LCNavMeshProcessedCells = 1,
        LCNavMeshExpectedTiles = 2,
        LCNavMeshGeneratedTiles = 3,
    } LCNavMeshMessage;

    typedef void (*LCNavMeshCallback)(void* context, LCNavMeshMessage type, uint64_t count);

    /// Decodes the complete messages at the start of data and returns how many bytes they took. Returns -1 and sets
    /// *error if the data is malformed.
    long lc_navmesh_parse(const uint8_t* data, size_t size, void* context, LCNavMeshCallback callback, char** error);

#ifdef __cplusplus
}
#endif

#endif
