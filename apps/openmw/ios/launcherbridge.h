#ifndef OPENMW_APPS_OPENMW_IOS_LAUNCHERBRIDGE_H
#define OPENMW_APPS_OPENMW_IOS_LAUNCHERBRIDGE_H

// What the SwiftUI launcher, embedded in the iOS app, imports: the launcher core's C interface, and the content
// setup screen (contentsetup.mm) that the launcher's Downloads page shows.

#include "../../launcher/macos/core/launchercore.h"

#ifdef OPENMW_USE_SAVESPACE
// Cloud saves: the launcher's Cloud Saves page logs in to a SaveSpace server.
#include <savespace.h>
#endif

#ifdef __cplusplus
extern "C"
{
#endif

    /// Creates the LAN content download screen as a retained UIViewController. changed is called on the main thread
    /// after a download installs or removes the active profile's openmw.cfg.
    void* omw_ios_content_setup_create(void (*changed)(void));

    /// Creates the launcher as a retained UIViewController (implemented in Swift). play is called on the main thread
    /// once the launcher has written the settings and the game should start.
    void* omw_ios_launcher_create(void (*play)(void));

    typedef struct LCNavMeshJob LCNavMeshJob;
    LCNavMeshJob* omw_ios_navmesh_create(void);
    void omw_ios_navmesh_cancel(LCNavMeshJob* job);
    void omw_ios_navmesh_destroy(LCNavMeshJob* job);
    /// Runs on a worker thread and returns 0 on success, 2 when storage is full, or 1 on cancellation or error.
    int omw_ios_navmesh_run(LCNavMeshJob* job, bool removeUnused, void* context, LCNavMeshCallback callback);
    /// The job owns the returned message. Read it after the worker returns and before destroying the job.
    const char* omw_ios_navmesh_error(const LCNavMeshJob* job);

#ifdef __cplusplus
}
#endif

#endif
