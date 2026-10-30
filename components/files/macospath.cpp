#include "macospath.hpp"

#if defined(macintosh) || defined(Macintosh) || defined(__APPLE__) || defined(__MACH__)

#include <TargetConditionals.h>

#include <cstdlib>
#include <filesystem>
#include <mach-o/dyld.h>
#include <pwd.h>
#include <unistd.h>
#include <vector>

#include <components/debug/debuglog.hpp>

#include "wineutils.hpp"

namespace
{
    std::filesystem::path getBinaryPath()
    {
        uint32_t bufsize = 0;
        _NSGetExecutablePath(nullptr, &bufsize);

        std::vector<char> buf(bufsize);

        if (_NSGetExecutablePath(buf.data(), &bufsize) == 0)
        {
            std::filesystem::path path = std::filesystem::path(buf.begin(), buf.end());

            if (std::filesystem::is_symlink(path))
            {
                return std::filesystem::read_symlink(path);
            }

            return path;
        }
        else
        {
            Log(Debug::Warning) << "Not enough buffer size to get executable path: " << bufsize;
            throw std::runtime_error("Failed to get executable path");
        }
    }

    std::filesystem::path getUserHome()
    {
        const char* dir = getenv("HOME");
        if (dir == nullptr)
        {
            struct passwd* pwd = getpwuid(getuid());
            if (pwd != nullptr)
            {
                dir = pwd->pw_dir;
            }
        }
        if (dir == nullptr)
            return std::filesystem::path();
        else
            return std::filesystem::path(dir);
    }
}

namespace Files
{

    MacOsPath::MacOsPath(const std::string& application_name)
        : mName(application_name)
    {
    }

    std::filesystem::path MacOsPath::getUserConfigPath() const
    {
        std::filesystem::path userPath(getUserHome());
#if TARGET_OS_IPHONE
        userPath /= "Documents/config";
#else
        userPath /= "Library/Preferences/";
#endif

        return userPath / mName;
    }

    std::filesystem::path MacOsPath::getUserDataPath() const
    {
        std::filesystem::path userPath(getUserHome());
        userPath /= "Library/Application Support/";

        return userPath / mName;
    }

    std::filesystem::path MacOsPath::getGlobalConfigPath() const
    {
        std::filesystem::path globalPath("/Library/Preferences/");
#if TARGET_OS_IPHONE
        return getLocalPath();
#else
        return globalPath / mName;
#endif
    }

    std::filesystem::path MacOsPath::getCachePath() const
    {
        std::filesystem::path userPath(getUserHome());
        userPath /= "Library/Caches";
        return userPath / mName;
    }

    std::filesystem::path MacOsPath::getLocalPath() const
    {
#if TARGET_OS_IPHONE
        return getBinaryPath().parent_path();
#else
        return getBinaryPath().parent_path().parent_path() / "Resources";
#endif
    }

    std::filesystem::path MacOsPath::getGlobalDataPath() const
    {
        std::filesystem::path globalDataPath("/Library/Application Support/");
#if TARGET_OS_IPHONE
        return getUserDataPath();
#else
        return globalDataPath / mName;
#endif
    }

    std::vector<std::filesystem::path> MacOsPath::getInstallPaths() const
    {
#if TARGET_OS_IPHONE
        // Expose game data through Files/Finder sharing without probing desktop Wine installations.
        return { getUserHome() / "Documents" };
#else
        std::filesystem::path homePath = getUserHome();
        if (homePath.empty())
            return {};

        std::vector<std::filesystem::path> paths(Wine::getInstallPaths(homePath));
        std::ranges::sort(paths);
        const auto [first, last] = std::ranges::unique(paths);
        paths.erase(first, last);
        return paths;
#endif
    }

} /* namespace Files */

#endif /* defined(macintosh) || defined(Macintosh) || defined(__APPLE__) || defined(__MACH__) */
